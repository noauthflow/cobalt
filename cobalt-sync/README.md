# cobalt

Co-Al-Ni — the classic cobalt magnet alloy. sync is magnetic alignment: one plain text config, one field, every browser snapped into line.

`cobalt` drives the bookmarks-bar structure, omnibox keyword engines and keyboard shortcuts of any chromium-family or firefox-family browser. no extension, no daemon, no sync service. the config file is the source of truth; `push` writes the browser's native databases directly.

## install

    ./install.sh            symlink the cli to ~/.local/bin/cobalt
    ./install.sh uninstall  remove the symlink

needs python 3.8+ (stdlib only, nothing to build). no special macOS permissions — it reads and writes browser profile files directly, so quit browsers before pushing.

## commands

    cobalt ls                       list browsers and profiles
    cobalt push [browser]           write cobalt.conf (and cobalt.keys) into a browser
    cobalt pull [browser]           write a browser's bar and engines into cobalt.conf, shortcuts into cobalt.keys
    cobalt seed [browser] [color]   set the theme accent color
    cobalt avatar <png> [browser]   replace the profile avatar
    cobalt policy <action>          extension allowlist and network lock

browser defaults to chrome. `cobalt <command> -h` lists options.

`--root /path/to/user-data-dir` targets any chromium fork not auto-detected.

colors: two accent slots live in the profile's `Preferences` under
`browser.theme` — `user_color` (address-bar focus ring/highlight) and
`user_color2` (some default icon colors). browsers must be fully quit first;
`seed` backs the file up to `Preferences.cobalt-bak` and writes both keys
(plus mirrors `user_color` into `account_values` when present). a custom theme
resets them, so re-run `seed` after applying/changing a theme extension.

## config format (~/.config/cobalt.conf)

    Name | url                  bookmark. file order = bar order, strictly.
    keyword = url               omnibox engine named after its keyword.
    Name | keyword | url        engine with a custom display name.
    [Folder]                    folder. nesting via indentation, arbitrary depth.

blank lines and `#` comments are ignored. top level = directly on the bookmarks bar. a url containing `%s` (or `{query}`) gets the typed query substituted; a plain url just navigates (`yt = youtube.com` opens youtube.com). bookmarklets survive: a second field starting with a url scheme (`javascript:`, `https:`, ...) is treated as a url, never a keyword.

nesting: a line belongs to the nearest `[Folder]` above it whose indentation is strictly smaller. any width works (spaces or tabs, consistent width recommended); `pull` emits 2 spaces per level.

see `cobalt.conf.example` for a working starting point.

## keys (~/.config/cobalt.keys)

keyboard shortcuts. `push` makes them exactly the file when it exists; `pull`
(chromium browsers) rewrites it. see `cobalt.keys.example`.

    command = key[, key...]     browser command, before any [header]. Helium only
    command = -key              remove one of Helium's default bindings
    [Extension]                 extension shortcuts below it: command = key [global]

- **browser commands** go to `helium.browser.custom_accelerators` in
  `Preferences`, keyed by Chromium's `IDC_` id (`close-tab` = 34015; an unknown
  id round-trips as its number). Helium stores only changes from its defaults,
  as `added`/`removed` lists. Chrome has no equivalent, so they're skipped there.
- **extension shortcuts** go to `extensions.commands`
  (`"linux:Ctrl+Shift+P": {command_name, extension, global}`), in any chromium
  browser. that pref carries no MAC, unlike `extensions.settings`, so nothing
  else is touched. a `[header]` matches the extension's name, an unpacked
  extension's folder, or its ID, so one section works across browsers even
  where IDs differ. extensions a browser doesn't have are skipped on push and
  their sections kept on pull; when pulling from anything but Helium, the browser
  commands in the file are kept.
- keys: `Ctrl`, `Alt`, `Shift` (and `Meta` in Helium) + a letter, digit, one of ``[ ] , . / ; ' \ ` - =``, or a name like `F5`, `Home`, `Up`. extension
  shortcuts only take `,` and `.` as punctuation.
- Preferences is rewritten on browser exit, so shortcuts are skipped while the
  browser runs (`--force` writes anyway). backup in `Preferences.cobalt-bak`.

## policy (~/.config/cobalt.policy)

managed browser policy: a root-owned file (Linux) or a configuration profile
(macOS) that the browser reads at startup and that overrides the profile. a
process running as you can't change it. everything in it comes from
`~/.config/cobalt.policy` (see `cobalt.policy.example`):

- **extension allowlist:** `WEBSTORE_<NAME>=<id>` lines, `WEBSTORE_MODE`
  (`allowed`/`force_installed`), colon-separated unpacked folders in
  `UNPACKED_<OS>` (every browser) and `UNPACKED_<OS>_<BROWSER>` (that browser
  only), e.g. `UNPACKED_MACOS_CHROME`, `UNPACKED_LINUX_HELIUM`; an unknown
  `UNPACKED_` key is an error. anything not listed is blocked, so malware editing
  a profile can't add a working extension. unpacked IDs are hashed from the
  folder's real path (or the manifest `key`), so re-apply after moving one.
- **network lock**, each `yes`/`no` (missing = no):
  `BLOCK_EXTERNAL_EXTENSIONS` (`External Extensions/*.json` drop-ins),
  `BLOCK_PROXIES` (`ProxyMode=direct`), `BLOCK_USER_CAS`
  (`CAPlatformIntegrationEnabled=false`), `BLOCK_CUSTOM_DNS`
  (`DnsOverHttpsMode=off`), `BLOCK_REMOTE_DEBUGGING`
  (`RemoteDebuggingAllowed=false`: refuses `--remote-debugging-port/-pipe`).
- `BROWSERS=` which browsers `apply` / `dev` / `remove` target by default.

commands:

    cobalt policy status                  every browser: what policy it has right now, in plain
                                          words, which installed extensions it blocks, and
                                          whether it matches the config
    cobalt policy apply [browsers] [--dry] [--os linux|macos]
                                          install the config's policy (--dry: just show it)
    cobalt policy dev [browsers]          open briefly so Load unpacked / Reload work, then lock
    cobalt policy remove [browsers]       uninstall

| browser | macOS payload (preference domain) | Linux dir |
|---|---|---|
| chrome | `com.google.Chrome` | `/etc/opt/chrome/policies/managed` |
| chromium | `org.chromium.Chromium` | `/etc/chromium/policies/managed` |
| helium | `net.imput.helium` | `/etc/chromium/policies/managed` (shared with chromium: same policy or apply one) |
| brave | `com.brave.Browser` | `/etc/brave/policies/managed` |
| edge | `com.microsoft.Edge` | `/etc/opt/edge/policies/managed` |

**Linux:** writes `cobalt-policy.json` (root 0644) into each browser's dir via
sudo, and removes the old `mp35n-extensions.json` and `/usr/local/share/mp35n`. `remove` deletes the
extension copies (below) once no browser has a policy left.

**unpacked extensions (both OSes):** copied via sudo to
`/Library/Application Support/cobalt/extensions/<name>` on macOS or
`/usr/local/share/cobalt/extensions/<name>` on Linux (owned by root, group 0, no `.git`,
symlinks resolved) and the allowlist holds the IDs of those copies, so load
them from there. an unpacked ID is a hash of the folder path, not the code: an
allowlisted folder you can write would let anything running as you swap in an
extension that reads every cookie. `apply` and `dev` refresh the copies; a
missing folder or two folders with the same name is an error. leave `key` out
of manifest.json, since it makes the ID independent of the path. extensions the browser has to write into are the exception to "not
writable": their top folder is sticky and world-writable (1777, like /tmp).
that's themes (the browser saves `Cached Theme.pak` there; without it the theme
is rebuilt on every launch, which wipes the `cobalt seed` color) and
declarative_net_request blockers like uBlock Origin Lite (static rulesets are
compiled into `_metadata/` there and don't load otherwise). the root-owned
manifest, code and images still can't be replaced, and `Cached Theme.pak` or
`_metadata/` in the source are never copied. on macOS,
`remove` prints the `sudo rm` for the copies, since the profile is removed by
hand.

**macOS:** writes one configuration profile, *cobalt browser policy*
(system scope, one payload per domain), to
`~/Library/Caches/cobalt/policy.mobileconfig` and opens it. approve it in
System Settings → General → Device Management. macOS 27 has no
`profiles install`, so every change is one approval. re-applying replaces the
profile in place. don't hand-place plists in `/Library/Managed Preferences`:
a plist with no profile behind it gets pruned.

**why `dev` exists:** while `*` is blocked, Chromium greys out *Load unpacked*
and *Reload* entirely, allowlist or not. allowlisted Web Store extensions
install fine while locked. `dev` installs the open variant (your IDs allowed,
nothing blocked by default), waits for Enter, then installs the locked one
again, even after Ctrl-C. on macOS that's two approvals, and the open policy
stays active until you approve the locked one (`cobalt policy status` shows
which is live).

built-in (component) extensions like Helium's bundled uBlock Origin aren't
affected. Firefox-family browsers use `policies.json` and aren't handled.

## supported browsers

chromium family (Bookmarks JSON + "Web Data" sqlite): chrome, chrome-beta, chrome-dev, chrome-canary, chromium, helium, brave, edge, edge-beta, edge-dev, edge-canary, vivaldi, opera, thorium, arc

firefox family (places.sqlite): firefox, zen, librewolf, waterfox, floorp

anything else: `--root`.

## chrome-internals.md

field notes on undocumented chrome behavior discovered while building this — seed color storage, avatar sources, pak formats, branded-chrome tamper resistance, launch flags. maintainer documentation; not needed to use the tool.
