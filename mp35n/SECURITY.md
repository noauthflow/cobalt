# mp35n security notes

The key lives in a master-password vault (scrypt N=2^17 + AES-256-GCM) at
`~/.config/35vault.json` (0600). The daemon writes the key once per unlock
into the portal pipe of the Chrome that `35 run` launched. It never crosses
D-Bus.

## open

1. **Password capture.** `35` runs in your session, and everything that
   leads to it is yours to change: `~/.local/bin/35`, the
   `google-chrome.desktop` override, your shell rc, `environment.d`.
   Malware can put a look-alike password pill in front of you (the `KANEKI`
   codeword is fixed and public, so it proves nothing) or preload code into
   the real one. `35` re-executes itself without code-loading variables
   (`LD_*`, `GI_TYPELIB_PATH`, GTK/GIO module paths, `GTK_DEBUG`, ...), but
   a preload has already run by then. Password + `35vault.json` = key.
   Fix: make unlock non-replayable, e.g. a hardware key touch (FIDO2
   hmac-secret) per launch, so a capture gives nothing to reuse.

## closed

- **Pipe read.** Any same-uid process can open `/proc/<chrome>/fd/N` (or
  the portal's or bus's copy of the pipe), in either direction, and read the
  key while it sits there. Every delivery freezes all your other processes
  (cgroup v2 freezer) before the key is written: every cgroup under
  `user@UID.service` directly, your own login session scopes through systemd
  (`FreezeUnit`, allowed by `/etc/polkit-1/rules.d/50-mp35n.rules`, which
  grants only freeze/thaw and only on sessions logind says are yours).
  Only Chrome's two scopes, the portal unit and the session bus keep
  running, and anything of yours can move itself into those (the cgroup
  tree is delegated to you), so each one is pinned:
  - portal cgroup: only the process that owns `org.freedesktop.portal.Desktop`
  - bus cgroup: one `dbus-broker-launch` and one `dbus-broker`, its child
  - Chrome's scopes: Chrome's descendants, plus at most two
    `chrome_crashpad_handler`
  Every kept process must be the root-owned binary, untraced, with no
  code-loading environment, and every executable mapping in
  `/proc/<pid>/maps` must be a file only root could have placed (no files
  you own, no memfd, no anonymous executable memory except Chrome's JIT).
  The maps check matters because the environment check alone proves
  nothing: `/proc/<pid>/environ` is read from the process's own memory, and
  a preloaded library can blank its own `LD_PRELOAD=`. Its code still has to
  be mapped executable.
  The key is written, and only after Chrome has read every byte
  (`FIONREAD` = 0) is everything thawed. While draining, the daemon keeps
  checking who has the pipe open; anyone besides Chrome is reported as a
  stolen key. A frozen process that opened the pipe earlier finds it empty.
  `35 status` shows how long others were frozen and warns if Chrome did not
  read within 5 s or a process appeared mid-delivery. What a delivery froze
  is recorded in `$XDG_RUNTIME_DIR/mp35n-frozen.json`; after a crash the
  restarted daemon thaws exactly that. A watchdog thread thaws after 10 s
  regardless.
  Left: root is out of scope. SELinux `chrome_t` + `staff_u` would close it
  without the freeze.
- **Key substitution.** Chrome asks `org.freedesktop.portal.Desktop`, which
  forwards to whatever backend its config names. Another backend
  (`oo7-portal`'s bus name is free for anyone to take), a fake portal, or a
  portal pointed at its own descriptor directory would hand Chrome a key the
  attacker knows; old cookies stop decrypting and new ones are sealed under
  that key. Before every unlock and authorize, and on every delivery, the
  daemon checks that the portal name is owned by the real portal (binary,
  unit, environment, mappings as above), that the portal runs without
  `XDG_DESKTOP_PORTAL_DIR` or a moved `XDG_CONFIG_HOME`, that the first
  `portals.conf` / `<desktop>-portals.conf` it reads routes Secret to
  `mp35n`, that no such file you can write says otherwise, and that the
  root-owned `mp35n.portal` points at `org.freedesktop.secrets`. If Chrome
  still starts and mp35n never delivers, `35 run` kills it and locks.
- **Allowlisted writable extension.** Unpacked extension IDs hash the folder
  path, not the code. `apply-policy.sh` now allowlists root-owned copies in
  `/usr/local/share/mp35n/extensions/`; `35 run` refuses to start while an
  allowed unpacked extension loads from a folder you can write.
- **ptrace.** At `kernel.yama.ptrace_scope` 0 anything of yours can attach
  to Chrome after delivery (or to the daemon while it starts, before it is
  non-dumpable). The daemon refuses to unlock at 0 or without Yama;
  `35 status` warns below 2. 2 is recommended.
- **Launch-path shortcuts.** `35 run` no longer skips the unlock just
  because `SingletonLock` names a running Chrome: it must be the exact pid
  mp35n delivered to. A missing vault next to existing v12 cookies is
  refused instead of starting Chrome keyless.

## nice to keep in mind

- **Daemon can be killed.** It runs as you; malware can stop it and block
  deliveries, but gets no key. A slow client can hold the daemon's loop for
  at most 2 s per connection.
- **Offline guessing.** `35vault.json` is copyable; scrypt (N=2^17, r=8,
  p=1, 128 MiB per guess) only slows guessing. `35 init` requires 12+
  characters; use a long random master password. Older vaults are resealed
  with the current parameters on the next unlock.
- **Profile tampering.** An extension with `cookies` permission gets cookies
  legitimately. Closed only while the policy has `"*": blocked`
  (`35 status` shows it; `apply-policy.sh --dev` drops it). Flags in
  `Local State` are not covered.
- **Forced v10.** A `lock` during launch, or starting Chrome directly, makes
  Chrome drop v12 cookies (you're logged out) and write unprotected v10.
  `35 run` refuses to start while any v10 cookie exists.
- **Window control.** Under X11 (incl. Xwayland) anything running as you
  can type into Chrome (`xdotool`) and drive it into DevTools. `35 run`
  always passes `--ozone-platform=wayland` (overrides `chrome://flags` in
  `Local State`), drops any other `--ozone-platform*`, and the daemon
  refuses a Chrome started without it. Wayland gives other clients no
  input injection; `/dev/uinput` is root-only. Left: the accessibility bus
  (AT-SPI) can read page text and trigger UI actions, and the
  RemoteDesktop portal can inject input but asks you first.
- **Bus-name squatting.** Whoever holds `org.freedesktop.secrets` answers
  the portal's key request. The daemon then refuses unlocks, alerts, shows
  the holder in `35 status`, and takes the name back when it is freed.
- **Network lock.** Proxy env vars are stripped and refused; the managed
  policy (`apply-policy.sh`) sets `ProxyMode: direct`,
  `CAPlatformIntegrationEnabled: false`, `DnsOverHttpsMode: off`.
  `35 status` shows whether it is in place.
- **Root.** Root can read the key from Chrome's memory.
- **No rekey.** One stolen key decrypts every v12 cookie, past and future,
  until `35 init --force`.
