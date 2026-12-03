CFLAGS ?= -O2 -g -Wall -Wextra -D_FORTIFY_SOURCE=2 -fstack-protector-strong -fPIE
LDFLAGS ?= -pie -Wl,-z,relro,-z,now

all: keymapd

keymapd: keymapd.c config.h
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ keymapd.c

keymapd-test: keymapd.c test_config.h
	$(CC) $(CFLAGS) $(LDFLAGS) -DCONFIG_H='"test_config.h"' -o $@ keymapd.c

test-harness: test.c
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ test.c

# Needs access to /dev/uinput and /dev/input, and kanata must be stopped.
test: keymapd-test test-harness
	./test-harness ./keymapd-test $${XDG_RUNTIME_DIR:-/tmp}/keymapd-test.sock

# System part (run with sudo).
install: keymapd
	install -Dm755 keymapd /usr/local/bin/keymapd
	install -Dm644 keymapd.service /etc/systemd/system/keymapd.service

# Session part (run as yourself).
install-user:
	install -Dm755 keymapd-watch $(HOME)/.local/bin/keymapd-watch
	install -Dm644 keymapd-watch.service $(HOME)/.config/systemd/user/keymapd-watch.service

clean:
	rm -f keymapd keymapd-test test-harness

.PHONY: all test install install-user clean
