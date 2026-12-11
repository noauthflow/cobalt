/*
 * End-to-end test for keymapd. No real keyboard is involved.
 *
 * It creates a fake source keyboard with uinput and starts keymapd on it.
 * It grabs keymapd's virtual keyboard exclusively, so none of the test's
 * key events ever reach the desktop. Then it checks what keymapd sends out.
 *
 * Needs read/write access to /dev/uinput and /dev/input/event*.
 * Refuses to run if kanata is running, because kanata could grab the test
 * devices and type into the session.
 *
 * usage: build/test-harness build/keymapd tests/test.conf SOCKET_PATH
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <linux/input.h>
#include <linux/uinput.h>

struct kv { int code, val; };
#define D(k) { KEY_##k, 1 }
#define U(k) { KEY_##k, 0 }
#define R(k) { KEY_##k, 2 }
#define CHECK(name, in, want) check(name, in, sizeof in / sizeof *in, want, sizeof want / sizeof *want)

static int src = -1, out = -1, fails;
static pid_t kpid;
static const char *sockpath, *confpath;

static void die(const char *m)
{
	perror(m);
	if (kpid > 0)
		kill(kpid, SIGTERM);
	exit(1);
}

static void sleep_ms(int ms) { usleep(ms * 1000); }

static int kanata_running(void)
{
	DIR *d = opendir("/proc");
	struct dirent *e;
	int found = 0;
	while (d && (e = readdir(d))) {
		char p[300], comm[64] = "";
		snprintf(p, sizeof p, "/proc/%s/comm", e->d_name);
		FILE *f = fopen(p, "r");
		if (!f)
			continue;
		if (fgets(comm, sizeof comm, f) && !strncmp(comm, "kanata", 6))
			found = 1;
		fclose(f);
	}
	if (d)
		closedir(d);
	return found;
}

static int open_wait(const char *path, int flags)
{
	for (int i = 0; i < 300; i++) {
		int fd = open(path, flags);
		if (fd >= 0)
			return fd;
		sleep_ms(10);           /* udev may still be fixing up permissions */
	}
	die(path);
	return -1;
}

/* Find the /dev/input/eventN node of the input device whose name is `name`. */
static int find_by_name(const char *name, char *path, size_t len)
{
	DIR *d = opendir("/sys/class/input");
	struct dirent *e;
	int ok = 0;
	while (d && (e = readdir(d)) && !ok) {
		if (strncmp(e->d_name, "event", 5))
			continue;
		char p[300], buf[256] = "";
		snprintf(p, sizeof p, "/sys/class/input/%s/device/name", e->d_name);
		FILE *f = fopen(p, "r");
		if (!f)
			continue;
		if (fgets(buf, sizeof buf, f)) {
			buf[strcspn(buf, "\n")] = 0;
			if (!strcmp(buf, name)) {
				snprintf(path, len, "/dev/input/%s", e->d_name);
				ok = 1;
			}
		}
		fclose(f);
	}
	if (d)
		closedir(d);
	return ok;
}

static void make_src(void)
{
	static const int keys[] = {
		KEY_LEFTCTRL, KEY_RIGHTCTRL, KEY_LEFTALT, KEY_LEFTSHIFT,
		KEY_H, KEY_J, KEY_K, KEY_L, KEY_X, KEY_ESC,
	};
	src = open("/dev/uinput", O_RDWR | O_CLOEXEC);
	if (src < 0)
		die("/dev/uinput");
	ioctl(src, UI_SET_EVBIT, EV_KEY);
	for (size_t i = 0; i < sizeof keys / sizeof *keys; i++)
		ioctl(src, UI_SET_KEYBIT, keys[i]);
	struct uinput_setup us = { .id = { .bustype = BUS_VIRTUAL, .vendor = 1, .product = 1 } };
	strcpy(us.name, "keymapd-test-src");
	if (ioctl(src, UI_DEV_SETUP, &us) < 0 || ioctl(src, UI_DEV_CREATE) < 0)
		die("create test source");
}

static void send_key(int code, int val)
{
	struct input_event ev[2] = {
		{ .type = EV_KEY, .code = code, .value = val },
		{ .type = EV_SYN, .code = SYN_REPORT },
	};
	if (write(src, ev, sizeof ev) != sizeof ev)
		die("write source");
}

static size_t collect(struct kv *got, size_t max)
{
	size_t n = 0;
	struct pollfd p = { .fd = out, .events = POLLIN };
	while (poll(&p, 1, 150) > 0) {
		struct input_event ev[32];
		ssize_t r = read(out, ev, sizeof ev);
		if (r <= 0)
			break;
		for (size_t i = 0; i < (size_t)r / sizeof *ev; i++)
			if (ev[i].type == EV_KEY && n < max)
				got[n++] = (struct kv){ ev[i].code, ev[i].value };
	}
	return n;
}

static void print_seq(const char *label, const struct kv *s, size_t n)
{
	printf("      %s:", label);
	for (size_t i = 0; i < n; i++)
		printf(" %d%s", s[i].code, s[i].val == 1 ? "↓" : s[i].val == 0 ? "↑" : "⟳");
	printf("\n");
}

static void check(const char *name, const struct kv *in, size_t nin, const struct kv *want, size_t nwant)
{
	for (size_t i = 0; i < nin; i++)
		send_key(in[i].code, in[i].val);
	struct kv got[64];
	size_t ng = collect(got, 64);
	int ok = ng == nwant;
	for (size_t i = 0; ok && i < ng; i++)
		ok = got[i].code == want[i].code && got[i].val == want[i].val;
	printf("%s  %s\n", ok ? "PASS" : "FAIL", name);
	if (!ok) {
		fails++;
		print_seq("want", want, nwant);
		print_seq("got ", got, ng);
	}
}

static void app(const char *id, const char *expect)
{
	int c = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
	struct sockaddr_un a = { .sun_family = AF_UNIX };
	snprintf(a.sun_path, sizeof a.sun_path, "%s", sockpath);
	if (connect(c, (struct sockaddr *)&a, sizeof a) < 0)
		die("connect");
	dprintf(c, "%s\n", id);
	shutdown(c, SHUT_WR);
	char buf[64] = "";
	if (read(c, buf, sizeof buf - 1) < 0)
		buf[0] = 0;
	close(c);
	buf[strcspn(buf, "\n")] = 0;
	int ok = !strcmp(buf, expect);
	if (!ok)
		fails++;
	printf("%s  focus \"%s\" -> keymap \"%s\" (got \"%s\")\n", ok ? "PASS" : "FAIL", id, expect, buf);
}

int main(int argc, char **argv)
{
	if (argc != 4) {
		fprintf(stderr, "usage: %s KEYMAPD CONFIG SOCKET\n", argv[0]);
		return 2;
	}
	confpath = argv[2];
	sockpath = argv[3];
	if (kanata_running()) {
		fprintf(stderr, "kanata is running; stop it first (systemctl --user stop kanata)\n");
		return 2;
	}

	make_src();
	char srcpath[300], outpath[300], uid[16];
	for (int i = 0; i < 300 && !find_by_name("keymapd-test-src", srcpath, sizeof srcpath); i++)
		sleep_ms(10);
	snprintf(uid, sizeof uid, "%d", (int)getuid());

	kpid = fork();
	if (kpid == 0) {
		execl(argv[1], argv[1], "-c", confpath, "-n", "keymapd-test-out", "-s", sockpath, "-u", uid, srcpath, (char *)NULL);
		_exit(127);
	}

	/* Grab keymapd's output before sending anything, so the desktop never sees it. */
	int i;
	for (i = 0; i < 300 && !find_by_name("keymapd-test-out", outpath, sizeof outpath); i++)
		sleep_ms(10);
	if (i == 300)
		die("keymapd output device never appeared");
	out = open_wait(outpath, O_RDONLY | O_CLOEXEC);
	if (ioctl(out, EVIOCGRAB, 1) < 0)
		die("grab keymapd output (is something else grabbing keyboards?)");

	/* Wait until keymapd holds the grab on the source device. */
	int probe = open_wait(srcpath, O_RDONLY | O_CLOEXEC);
	for (i = 0; i < 300; i++) {
		if (ioctl(probe, EVIOCGRAB, 1) < 0 && errno == EBUSY)
			break;
		ioctl(probe, EVIOCGRAB, 0);
		sleep_ms(50);
	}
	close(probe);
	if (i == 300)
		die("keymapd never grabbed the test source");
	collect((struct kv[64]){ 0 }, 64);

	{ struct kv in[] = { D(X), R(X), U(X) }, want[] = { D(X), R(X), U(X) };
	  CHECK("plain key and repeat pass through", in, want); }

	{ struct kv in[] = { D(LEFTCTRL), D(LEFTALT), D(H), U(H), U(LEFTALT), U(LEFTCTRL) },
	  want[] = { D(LEFTCTRL), D(LEFTALT), U(LEFTCTRL), U(LEFTALT), D(LEFT), U(LEFT),
	             D(LEFTCTRL), D(LEFTALT), U(LEFTALT), U(LEFTCTRL) };
	  CHECK("ctrl+alt+h -> bare Left, mods restored after", in, want); }

	{ struct kv in[] = { D(LEFTCTRL), D(LEFTALT), D(LEFTSHIFT), D(J), R(J), U(J), U(LEFTSHIFT), U(LEFTALT), U(LEFTCTRL) },
	  want[] = { D(LEFTCTRL), D(LEFTALT), D(LEFTSHIFT), U(LEFTCTRL), U(LEFTALT), D(DOWN), R(DOWN), U(DOWN),
	             D(LEFTCTRL), D(LEFTALT), U(LEFTSHIFT), U(LEFTALT), U(LEFTCTRL) };
	  CHECK("ctrl+alt+shift+j -> shift+Down (extra mods kept), repeat", in, want); }

	{ struct kv in[] = { D(LEFTCTRL), D(LEFTALT), D(L), U(LEFTCTRL), U(LEFTALT), U(L) },
	  want[] = { D(LEFTCTRL), D(LEFTALT), U(LEFTCTRL), U(LEFTALT), D(RIGHT), U(RIGHT) };
	  CHECK("mods released before key: nothing stuck", in, want); }

	{ struct kv in[] = { D(LEFTCTRL), D(H), U(H), U(LEFTCTRL) },
	  want[] = { D(LEFTCTRL), D(H), U(H), U(LEFTCTRL) };
	  CHECK("ctrl+h alone is not remapped", in, want); }

	app("testapp", "term");

	{ struct kv in[] = { D(LEFTCTRL), D(LEFTALT), D(H), U(H), U(LEFTALT), U(LEFTCTRL) },
	  want[] = { D(LEFTCTRL), D(LEFTALT), U(LEFTALT), D(PAGEUP), U(PAGEUP), D(LEFTALT), U(LEFTALT), U(LEFTCTRL) };
	  CHECK("app keymap: ctrl+alt+h -> ctrl+PageUp", in, want); }

	{ struct kv in[] = { D(LEFTCTRL), D(LEFTALT), D(J), U(J), U(LEFTALT), U(LEFTCTRL) },
	  want[] = { D(LEFTCTRL), D(LEFTALT), D(J), U(J), U(LEFTALT), U(LEFTCTRL) };
	  CHECK("app keymap: pass-through rule disables base ctrl+alt+j", in, want); }

	{ struct kv in[] = { D(LEFTCTRL), D(LEFTALT), D(K), U(K), U(LEFTALT), U(LEFTCTRL) },
	  want[] = { D(LEFTCTRL), D(LEFTALT), U(LEFTCTRL), U(LEFTALT), D(UP), U(UP),
	             D(LEFTCTRL), D(LEFTALT), U(LEFTALT), U(LEFTCTRL) };
	  CHECK("app keymap: falls back to base for ctrl+alt+k", in, want); }

	/* Switch keymaps while a remapped key is held: its release must still match its press. */
	{ struct kv in[] = { D(LEFTCTRL), D(LEFTALT), D(H) },
	  want[] = { D(LEFTCTRL), D(LEFTALT), U(LEFTALT), D(PAGEUP) };
	  CHECK("hold ctrl+alt+h in app keymap", in, want); }
	app("someotherapp", "base");
	{ struct kv in[] = { U(H), U(LEFTALT), U(LEFTCTRL) },
	  want[] = { U(PAGEUP), D(LEFTALT), U(LEFTALT), U(LEFTCTRL) };
	  CHECK("...release after switching: PageUp released, nothing stuck", in, want); }

	app("", "base");        /* empty message = query only */

	{ struct kv in[] = { D(LEFTCTRL), D(RIGHTCTRL), D(ESC) },
	  want[] = { D(LEFTCTRL), D(RIGHTCTRL), U(LEFTCTRL), U(RIGHTCTRL) };
	  CHECK("emergency combo: everything released, Esc not sent", in, want); }

	int status = -1;
	for (i = 0; i < 100 && waitpid(kpid, &status, WNOHANG) == 0; i++)
		sleep_ms(20);
	int ok = i < 100 && WIFEXITED(status) && WEXITSTATUS(status) == 0;
	printf("%s  emergency combo: keymapd exited cleanly\n", ok ? "PASS" : "FAIL");
	if (!ok) {
		fails++;
		kill(kpid, SIGKILL);
	}

	printf("\n%s (%d failed)\n", fails ? "FAILED" : "ALL PASSED", fails);
	return fails != 0;
}
