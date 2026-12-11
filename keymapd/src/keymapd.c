/*
 * keymapd - a small evdev key remapper with per-app keymaps.
 *
 * It grabs the keyboards named in its config file (and on the command
 * line), so their events reach only this program. It rewrites keys using
 * the rules in that file and sends everything back out through one uinput
 * virtual keyboard. See keymapd.conf for the format.
 *
 * Config file: -c PATH, else $XDG_CONFIG_HOME/keymapd/keymapd.conf
 * (~/.config/keymapd/keymapd.conf), else keymapd/keymapd.conf in each of
 * $XDG_CONFIG_DIRS (/etc/xdg). `keymapd -t` checks the config and exits.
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
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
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

#define MAXDEV   16
#define MAXMAPS  32             /* keymaps, base included */
#define MAXRULES 128            /* rules per keymap */
#define MAXAPPS  16             /* app ids per keymap */
#define NKEYS    (KEY_MAX + 1)

/* out_key 0 means "pass the key through unchanged". */
struct rule   { unsigned mods; int key; unsigned out_mods; int out_key; };
/* rules[] ends at the first rule with key 0; apps[] ends at NULL. */
struct keymap { char *name; char *apps[MAXAPPS + 1]; struct rule rules[MAXRULES + 1]; int napps, nrules; };

static struct keymap keymaps[MAXMAPS] = { { .name = "base" } };
static size_t nkeymaps = 1;     /* keymaps[0] is base, used for every app */

/* Generated from <linux/input-event-codes.h> by the Makefile: { "LEFT", KEY_LEFT }, ... */
static const struct { const char *name; int code; } keynames[] = {
#include "keynames.h"
};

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
		for (const struct rule *r = keymaps[maps[i]].rules; r->key; r++)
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

/* ---- Config file ---- */

static const char *cfg_path;
static int cfg_line;

static void cfg_err(const char *fmt, ...)
{
	va_list ap;
	fprintf(stderr, "keymapd: %s:%d: ", cfg_path, cfg_line);
	va_start(ap, fmt);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fputc('\n', stderr);
	exit(2);                /* the service won't restart on 2: fix the file first */
}

static char *xstrdup(const char *s)
{
	char *d = strdup(s);
	if (!d)
		die("strdup");
	return d;
}

static char *trim(char *s)
{
	while (isspace((unsigned char)*s))
		s++;
	char *e = s + strlen(s);
	while (e > s && isspace((unsigned char)e[-1]))
		*--e = 0;
	return s;
}

static unsigned mod_bit(const char *s)
{
	if (!strcasecmp(s, "ctrl") || !strcasecmp(s, "control"))
		return CTRL;
	if (!strcasecmp(s, "alt"))
		return ALT;
	if (!strcasecmp(s, "shift"))
		return SHIFT;
	if (!strcasecmp(s, "meta") || !strcasecmp(s, "super") || !strcasecmp(s, "win"))
		return META;
	return 0;
}

static int key_code(const char *s)
{
	if (!strncasecmp(s, "KEY_", 4))
		s += 4;
	for (size_t i = 0; i < sizeof keynames / sizeof *keynames; i++)
		if (!strcasecmp(keynames[i].name, s))
			return keynames[i].code;
	return 0;
}

/* "ctrl+alt+h": modifiers first, then exactly one key. */
static void parse_combo(char *s, unsigned *mods, int *key)
{
	char *save, *tok;
	*mods = 0;
	*key = 0;
	for (tok = strtok_r(s, "+", &save); tok; tok = strtok_r(NULL, "+", &save)) {
		tok = trim(tok);
		if (*key)
			cfg_err("\"%s\" comes after the key; the key must be last", tok);
		unsigned m = mod_bit(tok);
		if (m) {
			*mods |= m;
			continue;
		}
		*key = key_code(tok);
		if (!*key)
			cfg_err("unknown key \"%s\" (names are from linux/input-event-codes.h, without KEY_)", tok);
		if (is_mod(*key) || *key >= NKEYS)
			cfg_err("\"%s\" can't be used as a key here; write modifiers as ctrl, alt, shift or meta", tok);
	}
	if (!*key)
		cfg_err("missing key (a combo is like ctrl+alt+h)");
}

static void add_device(const char *path)
{
	if (ndevs == MAXDEV) {
		fprintf(stderr, "keymapd: too many devices (max %d)\n", MAXDEV);
		exit(2);
	}
	devs[ndevs++] = (struct dev){ .path = xstrdup(path), .fd = -1 };
}

static void load_config(const char *path)
{
	FILE *f = fopen(path, "r");
	if (!f) {
		fprintf(stderr, "keymapd: %s: %s\n", path, strerror(errno));
		exit(2);
	}
	cfg_path = path;
	struct keymap *km = &keymaps[0];
	char buf[1024];

	while (fgets(buf, sizeof buf, f)) {
		cfg_line++;
		if (!strchr(buf, '\n') && !feof(f))
			cfg_err("line too long");
		buf[strcspn(buf, "#\n")] = 0;
		char *s = trim(buf);
		if (!*s)
			continue;

		if (*s == '[') {
			char *e = strchr(s, ']');
			if (!e || *trim(e + 1))
				cfg_err("a section header looks like [name]");
			*e = 0;
			s = trim(s + 1);
			if (!*s)
				cfg_err("empty section name");
			km = NULL;
			for (size_t i = 0; i < nkeymaps; i++)
				if (!strcmp(keymaps[i].name, s))
					km = &keymaps[i];
			if (!km) {
				if (nkeymaps == MAXMAPS)
					cfg_err("too many keymaps (max %d)", MAXMAPS);
				km = &keymaps[nkeymaps++];
				km->name = xstrdup(s);
			}
			continue;
		}

		char *eq = strchr(s, '=');
		if (!eq)
			cfg_err("expected \"name = value\"");
		*eq = 0;
		char *k = trim(s), *v = trim(eq + 1);
		if (!*k || !*v)
			cfg_err("expected \"name = value\"");

		if (!strcmp(k, "device")) {
			add_device(v);
		} else if (!strcmp(k, "apps")) {
			if (km == &keymaps[0])
				cfg_err("[base] is used for every app; put apps = in another section");
			char *save, *a;
			for (a = strtok_r(v, " \t,", &save); a; a = strtok_r(NULL, " \t,", &save)) {
				if (km->napps == MAXAPPS)
					cfg_err("too many apps in [%s] (max %d)", km->name, MAXAPPS);
				km->apps[km->napps++] = xstrdup(a);
			}
		} else {
			struct rule r = { 0 };
			parse_combo(k, &r.mods, &r.key);
			if (strcasecmp(v, "pass"))
				parse_combo(v, &r.out_mods, &r.out_key);
			if (km->nrules == MAXRULES)
				cfg_err("too many rules in [%s] (max %d)", km->name, MAXRULES);
			km->rules[km->nrules++] = r;
		}
	}
	fclose(f);

	for (size_t i = 1; i < nkeymaps; i++)
		if (!keymaps[i].napps)
			fprintf(stderr, "keymapd: %s: warning: [%s] has no apps = line, so it is never used\n",
			        path, keymaps[i].name);
}

/* $XDG_CONFIG_HOME (or ~/.config), then each of $XDG_CONFIG_DIRS (or /etc/xdg). */
static const char *find_config(void)
{
	static char buf[4096];
	const char *x = getenv("XDG_CONFIG_HOME"), *h = getenv("HOME");
	if (x && *x == '/')
		snprintf(buf, sizeof buf, "%s/keymapd/keymapd.conf", x);
	else if (h && *h == '/')
		snprintf(buf, sizeof buf, "%s/.config/keymapd/keymapd.conf", h);
	else
		buf[0] = 0;
	if (buf[0] && !access(buf, R_OK))
		return buf;

	const char *dirs = getenv("XDG_CONFIG_DIRS");
	if (!dirs || !*dirs)
		dirs = "/etc/xdg";
	while (*dirs) {
		size_t n = strcspn(dirs, ":");
		if (n && dirs[0] == '/') {
			snprintf(buf, sizeof buf, "%.*s/keymapd/keymapd.conf", (int)n, dirs);
			if (!access(buf, R_OK))
				return buf;
		}
		dirs += n + (dirs[n] == ':');
	}
	fprintf(stderr, "keymapd: no config found; create ~/.config/keymapd/keymapd.conf or pass -c PATH\n");
	exit(2);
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
	for (size_t i = 1; i < nkeymaps; i++)
		for (char *const *a = keymaps[i].apps; *a; a++)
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
	const char *config = NULL;
	long uid = -1;
	int opt, check = 0;

	while ((opt = getopt(argc, argv, "c:s:u:n:t")) != -1) {
		switch (opt) {
		case 'c': config = optarg; break;
		case 's': sock = optarg; break;
		case 'u': uid = strtol(optarg, NULL, 10); break;
		case 'n': name = optarg; break;
		case 't': check = 1; break;
		default: goto usage;
		}
	}
	if (!check && uid < 0) {
usage:
		fprintf(stderr, "usage: keymapd -u UID [-c CONFIG] [-s SOCKET] [-n NAME] [DEVICE...]\n"
		                "       keymapd -t [-c CONFIG]     check the config and exit\n");
		return 2;
	}
	if (!config)
		config = find_config();
	load_config(config);
	for (int i = optind; i < argc; i++)
		add_device(argv[i]);
	if (check) {
		printf("%s: ok: %d device(s), %zu keymap(s)\n", config, ndevs, nkeymaps);
		return 0;
	}
	if (!ndevs) {
		fprintf(stderr, "keymapd: no devices; add device = /dev/input/by-id/... to %s\n", config);
		return 2;
	}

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
