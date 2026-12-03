/*
 * keymapd - a small evdev key remapper with per-app keymaps.
 *
 * It grabs the keyboards named on the command line, so their events
 * reach only this program. It rewrites keys using the rules in config.h
 * and sends everything back out through one uinput virtual keyboard.
 *
 * A watcher in your session sends the focused app's id over a Unix socket.
 * Anyone may connect, but the kernel reports each peer's UID (SO_PEERCRED),
 * and only the UID given with -u (or root) is listened to.
 *
 * Key events are never logged.
 *
 * Emergency exit: hold Left Ctrl + Right Ctrl and press Esc.
 * The keyboards are released and the program exits.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <linux/input.h>
#include <linux/uinput.h>

#undef CTRL            /* <sys/ioctl.h> defines an unrelated CTRL(x) */
#define CTRL  1u
#define ALT   2u
#define SHIFT 4u
#define META  8u

struct rule   { unsigned mods; int key; unsigned out_mods; int out_key; };
struct keymap { const char *name; const char *const *apps; const struct rule *rules; };

#ifndef CONFIG_H
#define CONFIG_H "config.h"
#endif
#include CONFIG_H

#define MAXDEV   16
#define NKEYS    (KEY_MAX + 1)
#define NKEYMAPS (sizeof keymaps / sizeof keymaps[0])

/* Left variant first in each pair: it is the one pressed for out_mods. */
static const struct { int key; unsigned cls; } mods[] = {
	{ KEY_LEFTCTRL,  CTRL  }, { KEY_RIGHTCTRL,  CTRL  },
	{ KEY_LEFTALT,   ALT   }, { KEY_RIGHTALT,   ALT   },
	{ KEY_LEFTSHIFT, SHIFT }, { KEY_RIGHTSHIFT, SHIFT },
	{ KEY_LEFTMETA,  META  }, { KEY_RIGHTMETA,  META  },
};
#define NMODS (sizeof mods / sizeof mods[0])

struct dev {
	const char *path;
	int fd, warned, dropping;
	unsigned char down[NKEYS];      /* keys physically held on this device */
};

static struct dev devs[MAXDEV];
static int ndevs;
static int ufd = -1, sfd = -1, dirty;
static unsigned char virt[NKEYS];             /* keys held on the virtual keyboard */
static const struct rule *active[NKEYS];      /* rule a held key fired, if any */
static size_t cur;                            /* current keymap index */
static volatile sig_atomic_t quit;

static void die(const char *what) { perror(what); exit(1); }

static int phys(int k)
{
	for (int i = 0; i < ndevs; i++)
		if (devs[i].down[k])
			return 1;
	return 0;
}

static int is_mod(int k)
{
	for (size_t i = 0; i < NMODS; i++)
		if (mods[i].key == k)
			return 1;
	return 0;
}

static unsigned held_mods(void)
{
	unsigned m = 0;
	for (size_t i = 0; i < NMODS; i++)
		if (phys(mods[i].key))
			m |= mods[i].cls;
	return m;
}

static void put(int type, int code, int value)
{
	struct input_event ev = { .type = type, .code = code, .value = value };
	if (write(ufd, &ev, sizeof ev) != sizeof ev)
		die("write /dev/uinput");
}

static void emit(int code, int value)
{
	if (value != 2) {
		if (virt[code] == value)
			return;
		virt[code] = value;
	}
	put(EV_KEY, code, value);
	dirty = 1;
}

static void syn(void)
{
	if (dirty)
		put(EV_SYN, SYN_REPORT, 0);
	dirty = 0;
}

/*
 * Bring the virtual modifiers in line with what should be held: the
 * physical ones, minus any an active rule consumed, plus any an active
 * rule's output needs.
 */
static void sync_mods(void)
{
	unsigned eaten = 0, extra = 0;
	for (int k = 0; k < NKEYS; k++)
		if (active[k]) {
			eaten |= active[k]->mods;
			extra |= active[k]->out_mods;
		}
	for (size_t i = 0; i < NMODS; i++) {
		int k = mods[i].key;
		unsigned c = mods[i].cls;
		int want = (phys(k) && !(eaten & c)) || ((extra & c) && i % 2 == 0);
		emit(k, want);
	}
}

/* First match wins: the current app's keymap first, then the base keymap. */
static const struct rule *lookup(int code, unsigned held)
{
	size_t maps[2] = { cur, 0 };
	for (int i = 0; i < (cur ? 2 : 1); i++)
		for (const struct rule *r = keymaps[maps[i]].rules; r && r->key; r++)
			if (r->key == code && (held & r->mods) == r->mods)
				return r;
	return NULL;
}

static void key(struct dev *d, int code, int value)
{
	if (code <= 0 || code >= NKEYS)
		return;
	if (value == 1)
		d->down[code] = 1;
	else if (value == 0)
		d->down[code] = 0;

	if (value == 1 && code == KEY_ESC && phys(KEY_LEFTCTRL) && phys(KEY_RIGHTCTRL)) {
		fprintf(stderr, "keymapd: emergency exit combo pressed\n");
		quit = 1;
		return;
	}

	/* Modifiers are never forwarded directly, only through sync_mods(). */
	if (is_mod(code)) {
		sync_mods();
		return;
	}

	if (value == 1) {
		if (active[code] || virt[code])
			return;                 /* already held via another device */
		const struct rule *r = lookup(code, held_mods());
		if (r && r->out_key) {
			active[code] = r;
			sync_mods();
			emit(r->out_key, 1);
		} else {
			sync_mods();
			emit(code, 1);
		}
	} else if (value == 2) {
		if (active[code])
			emit(active[code]->out_key, 2);
		else if (virt[code])
			emit(code, 2);
	} else {
		if (phys(code))
			return;                 /* still held on another device */
		if (active[code]) {
			/* Release what was pressed, even if the keymap changed since. */
			emit(active[code]->out_key, 0);
			active[code] = NULL;
			sync_mods();
		} else {
			emit(code, 0);
		}
	}
}

static void get_keys(int fd, unsigned char *bits, size_t len)
{
	memset(bits, 0, len);
	ioctl(fd, EVIOCGKEY(len), bits);
}

static int any_key_down(int fd)
{
	unsigned char bits[KEY_MAX / 8 + 1];
	get_keys(fd, bits, sizeof bits);
	for (size_t i = 0; i < sizeof bits; i++)
		if (bits[i])
			return 1;
	return 0;
}

static void dev_open(struct dev *d)
{
	int fd = open(d->path, O_RDWR | O_NONBLOCK | O_CLOEXEC);
	if (fd < 0) {
		if (!d->warned++)
			fprintf(stderr, "keymapd: %s: %s (will retry)\n", d->path, strerror(errno));
		return;
	}
	/* Grabbing while a key is held would leave that key stuck down in the session. */
	for (int i = 0; i < 300 && any_key_down(fd); i++)
		usleep(10000);
	if (ioctl(fd, EVIOCGRAB, 1) < 0) {
		if (!d->warned++)
			fprintf(stderr, "keymapd: grab %s: %s (will retry)\n", d->path, strerror(errno));
		close(fd);
		return;
	}
	memset(d->down, 0, sizeof d->down);
	d->fd = fd;
	d->warned = d->dropping = 0;
	fprintf(stderr, "keymapd: grabbed %s\n", d->path);
}

static void dev_lost(struct dev *d)
{
	fprintf(stderr, "keymapd: lost %s\n", d->path);
	close(d->fd);
	d->fd = -1;
	for (int k = 1; k < NKEYS; k++)
		if (d->down[k])
			key(d, k, 0);
	syn();
}

/* After SYN_DROPPED: ask the kernel what is really down and catch up. */
static void resync(struct dev *d)
{
	unsigned char bits[KEY_MAX / 8 + 1];
	get_keys(d->fd, bits, sizeof bits);
	for (int k = 1; k < NKEYS; k++) {
		int now = !!(bits[k / 8] & (1u << (k % 8)));
		if (d->down[k] != now)
			key(d, k, now);
	}
}

static void dev_read(struct dev *d)
{
	struct input_event ev[64];
	ssize_t n = read(d->fd, ev, sizeof ev);
	if (n < 0 && (errno == EAGAIN || errno == EINTR))
		return;
	if (n <= 0) {
		dev_lost(d);
		return;
	}
	for (size_t i = 0; i < (size_t)n / sizeof *ev && !quit; i++) {
		if (ev[i].type == EV_SYN && ev[i].code == SYN_DROPPED) {
			d->dropping = 1;
		} else if (d->dropping) {
			if (ev[i].type == EV_SYN && ev[i].code == SYN_REPORT) {
				d->dropping = 0;
				resync(d);
			}
		} else if (ev[i].type == EV_KEY) {
			key(d, ev[i].code, ev[i].value);
		}
	}
	syn();
}

/* The compositor sets Caps Lock and other LEDs on the virtual keyboard; pass them on to the real ones. */
static void leds(void)
{
	struct input_event ev[16];
	ssize_t n = read(ufd, ev, sizeof ev);
	for (ssize_t i = 0; i < n / (ssize_t)sizeof *ev; i++) {
		if (ev[i].type != EV_LED)
			continue;
		struct input_event out[2] = { ev[i], { .type = EV_SYN, .code = SYN_REPORT } };
		for (int j = 0; j < ndevs; j++)
			if (devs[j].fd >= 0 && write(devs[j].fd, out, sizeof out) < 0) {
				/* Ignore: a failed LED write is harmless. */
			}
	}
}

static void uinput_setup(const char *name)
{
	ufd = open("/dev/uinput", O_RDWR | O_CLOEXEC);
	if (ufd < 0)
		die("/dev/uinput");
	ioctl(ufd, UI_SET_EVBIT, EV_KEY);
	ioctl(ufd, UI_SET_EVBIT, EV_LED);
	/* Keyboard keys only. Leave out the mouse, joystick and gamepad button ranges
	 * so the device is classified as a plain keyboard. */
	for (int k = 1; k < BTN_MISC; k++)
		ioctl(ufd, UI_SET_KEYBIT, k);
	for (int k = KEY_OK; k < BTN_TRIGGER_HAPPY; k++)
		if (k < BTN_DPAD_UP || k > BTN_DPAD_RIGHT)
			ioctl(ufd, UI_SET_KEYBIT, k);
	for (int l = LED_NUML; l <= LED_KANA; l++)
		ioctl(ufd, UI_SET_LEDBIT, l);

	struct uinput_setup us = {
		.id = { .bustype = BUS_VIRTUAL, .vendor = 0x6b6d, .product = 0x6170, .version = 1 },
	};
	snprintf(us.name, sizeof us.name, "%s", name);
	if (ioctl(ufd, UI_DEV_SETUP, &us) < 0 || ioctl(ufd, UI_DEV_CREATE) < 0)
		die("create uinput device");
}

static void sock_setup(const char *path)
{
	struct sockaddr_un a = { .sun_family = AF_UNIX };
	if (strlen(path) >= sizeof a.sun_path) {
		fprintf(stderr, "keymapd: socket path too long\n");
		exit(2);
	}
	strcpy(a.sun_path, path);
	sfd = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
	if (sfd < 0)
		die("socket");
	unlink(path);
	if (bind(sfd, (struct sockaddr *)&a, sizeof a) < 0)
		die(path);
	chmod(path, 0666);              /* anyone may connect; the peer UID is checked on accept */
	if (listen(sfd, 8) < 0)
		die("listen");
}

static void set_app(const char *app)
{
	cur = 0;
	for (size_t i = 1; i < NKEYMAPS; i++)
		for (const char *const *a = keymaps[i].apps; a && *a; a++)
			if (!strcmp(*a, app)) {
				cur = i;
				return;
			}
}

/* Protocol: send an app id plus a newline; the reply is the active keymap's name.
 * Sending nothing just asks which keymap is active. */
static void sock_accept(uid_t allowed)
{
	int c = accept4(sfd, NULL, NULL, SOCK_CLOEXEC);
	if (c < 0)
		return;
	struct ucred cr;
	socklen_t len = sizeof cr;
	if (getsockopt(c, SOL_SOCKET, SO_PEERCRED, &cr, &len) < 0 ||
	    (cr.uid != allowed && cr.uid != 0)) {
		close(c);
		return;
	}
	/* Don't let a slow client stall the keyboard for long. */
	struct timeval tv = { 0, 50000 };
	setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
	setsockopt(c, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);

	char buf[256];
	ssize_t n = read(c, buf, sizeof buf - 1);
	if (n > 0) {
		buf[n] = 0;
		buf[strcspn(buf, "\r\n")] = 0;
		if (buf[0])
			set_app(buf);
	}
	dprintf(c, "%s\n", keymaps[cur].name);
	close(c);
}

static void on_signal(int s) { (void)s; quit = 1; }

static double now(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec + ts.tv_nsec / 1e9;
}

int main(int argc, char **argv)
{
	const char *sock = "/run/keymapd/keymapd.sock";
	const char *name = "keymapd virtual keyboard";
	long uid = -1;
	int opt;

	while ((opt = getopt(argc, argv, "s:u:n:")) != -1) {
		switch (opt) {
		case 's': sock = optarg; break;
		case 'u': uid = strtol(optarg, NULL, 10); break;
		case 'n': name = optarg; break;
		default: goto usage;
		}
	}
	if (optind == argc || uid < 0 || argc - optind > MAXDEV) {
usage:
		fprintf(stderr, "usage: keymapd -u UID [-s SOCKET] [-n NAME] DEVICE...\n");
		return 2;
	}
	for (int i = optind; i < argc; i++)
		devs[ndevs++] = (struct dev){ .path = argv[i], .fd = -1 };

	struct sigaction sa = { .sa_handler = on_signal };
	sigaction(SIGINT, &sa, NULL);
	sigaction(SIGTERM, &sa, NULL);
	signal(SIGPIPE, SIG_IGN);

	uinput_setup(name);
	sock_setup(sock);
	for (int i = 0; i < ndevs; i++)
		dev_open(&devs[i]);
	double last_retry = now();

	while (!quit) {
		struct pollfd p[MAXDEV + 2];
		int who[MAXDEV + 2], n = 0, missing = 0;
		p[n] = (struct pollfd){ .fd = ufd, .events = POLLIN }; who[n++] = -1;
		p[n] = (struct pollfd){ .fd = sfd, .events = POLLIN }; who[n++] = -2;
		for (int i = 0; i < ndevs; i++) {
			if (devs[i].fd >= 0) {
				p[n] = (struct pollfd){ .fd = devs[i].fd, .events = POLLIN };
				who[n++] = i;
			} else {
				missing = 1;
			}
		}

		if (poll(p, n, missing ? 1000 : -1) < 0) {
			if (errno == EINTR)
				continue;
			die("poll");
		}
		for (int i = 0; i < n && !quit; i++) {
			if (!p[i].revents)
				continue;
			if (who[i] == -1)
				leds();
			else if (who[i] == -2)
				sock_accept((uid_t)uid);
			else
				dev_read(&devs[who[i]]);
		}
		if (missing && now() - last_retry >= 1.0) {
			for (int i = 0; i < ndevs; i++)
				if (devs[i].fd < 0)
					dev_open(&devs[i]);
			last_retry = now();
		}
	}

	for (int k = 1; k < NKEYS; k++)
		if (virt[k])
			emit(k, 0);
	syn();
	ioctl(ufd, UI_DEV_DESTROY);
	unlink(sock);
	return 0;
}
