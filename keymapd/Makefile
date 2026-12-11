CFLAGS ?= -O2 -g -Wall -Wextra -D_FORTIFY_SOURCE=2 -fstack-protector-strong -fPIE
LDFLAGS ?= -pie -Wl,-z,relro,-z,now
INPUT_CODES ?= /usr/include/linux/input-event-codes.h

# `make` builds build/keymapd. Everything it makes goes in build/.
all: build/keymapd

build/keymapd: src/keymapd.c build/keynames.h
	$(CC) $(CFLAGS) -Ibuild $(LDFLAGS) -o $@ src/keymapd.c

# Key names for the config file: { "LEFT", 105 }, ...
build/keynames.h: $(INPUT_CODES)
	mkdir -p build
	sed -n 's/^#define KEY_\([A-Z0-9_]*\)[[:space:]]\{1,\}\(0x[0-9a-fA-F]\{1,\}\|[0-9]\{1,\}\)\b.*/{ "\1", \2 },/p' $< \
		| grep -v '"MAX"' > $@

build/test-harness: tests/test.c
	mkdir -p build
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ tests/test.c

# Needs access to /dev/uinput and /dev/input: run `make` first, then `sudo make test`
# if you aren't in the input and uinput groups. The keymapd service must be stopped.
test: build/keymapd build/test-harness
	build/keymapd -t -c tests/test.conf
	! printf 'ctrl+alt+nosuchkey = left\n' | build/keymapd -t -c /dev/stdin 2>/dev/null
	build/test-harness build/keymapd tests/test.conf $${XDG_RUNTIME_DIR:-/tmp}/keymapd-test.sock

clean:
	rm -rf build

.PHONY: all test clean
