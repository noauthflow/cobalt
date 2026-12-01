# Chrome extension policy (Linux + macOS, machine-wide)

Allowlist for Chrome extensions. Anything not listed is blocked, so malware
that edits your profile (`Default/Preferences`, `Secure Preferences`, or an
`External Extensions/*.json` drop-in), the usual persistence trick, cannot
add a working extension. The policy files are root-owned, so a process
running as you cannot change them.

## Files

| file | what |
|---|---|
| `extensions.env` | the allowlist: Web Store IDs (shared) + unpacked dirs (per OS) |
| `apply-policy.sh` | generates the policy for the current OS and installs it |

## Usage

```sh
~/cobalt/mp35n/chrome-policy/apply-policy.sh --dry-run   # show, install nothing
~/cobalt/mp35n/chrome-policy/apply-policy.sh             # install (sudo)
~/cobalt/mp35n/chrome-policy/apply-policy.sh --dev       # open briefly to Load unpacked, then lock
~/cobalt/mp35n/chrome-policy/apply-policy.sh --remove    # uninstall (sudo)
~/cobalt/mp35n/chrome-policy/apply-policy.sh --dry-run --os macos   # preview other OS
```

Re-run after editing `extensions.env`, or after moving or renaming an
unpacked extension folder. Then restart Chrome or open `chrome://policy` →
**Reload policies** and check that `ExtensionSettings` and
`ExtensionInstallBlocklist` show **OK**. The "managed by your organization"
banner is expected.

The dry run also lists the extensions Chrome has installed on this machine
and marks each `ALLOWED` or `WILL BE BLOCKED`, so you can see what breaks
before installing.

## Unpacked extensions load from root-owned copies (Linux)

An unpacked extension's ID is a hash of its folder path, not of its code. If
an allowlisted folder is one you can write (`~/dev/...`), anything running as
you can rewrite that extension, add the `cookies` permission, and read every
cookie through Chrome, with no key needed. So on Linux the script copies each
`UNPACKED_LINUX` folder to `/usr/local/share/mp35n/extensions/<name>`
(`root:root`, not writable by you, `.git` left out, symlinks resolved) and
allowlists the ID of **that** path. Load the extensions from there.

- Edit the source in your own folder as before, then re-run the script
  (`--dev` if Chrome has to reload it) to refresh the copy.
- A folder listed in `extensions.env` that does not exist is an error: an
  allowlisted path that does not exist is one anything running as you can
  create.
- `35 status` marks an allowed unpacked extension loaded from a folder you
  can write, and `35 run` refuses to start Chrome while one exists.
- A `key` in manifest.json makes the ID independent of the path, so any
  folder carrying the same (public) key gets the allowlisted ID. `35 run`
  still refuses one loaded from a writable folder, but on Linux leave `key`
  out.
- macOS still allowlists the folders in place.

## Loading unpacked extensions (`--dev`)

While everything is blocked by default (the `*` rule), Chrome disables
**Load unpacked** completely: *"Loading of unpacked extensions is disabled by
the administrator"*, even for allowlisted IDs. Chrome only checks whether
everything is blocked by default; it never consults the allowlist for this.
The same goes for the **Reload** button on an unpacked extension.

`--dev` refreshes the root-owned copies, installs the policy without the
`*` rule (listed IDs allowed, nothing blocked by default), waits while you
load or reload the folders under `/usr/local/share/mp35n/extensions` in
`chrome://extensions`, then installs the locked policy again, even if you
press Ctrl-C. The allowlist only *permits* extensions; it never installs
them. Chrome cannot auto-install unpacked folders, and Web Store ones only
with `WEBSTORE_MODE=force_installed`.

## extensions.env

```sh
WEBSTORE_1PASSWORD=aeblfdkhhhdcdjpifhhbdiojplfjncoa
UNPACKED_LINUX=~/dev/cobalt/stellite:~/dev/cobalt/stellite/template-theme:~/dev/uBOLite
UNPACKED_MACOS=~/dev/uBlock:~/dev/cobalt/stellite:~/dev/cobalt/stellite/template-theme
```

- `WEBSTORE_<NAME>=<id>`: any number of them. Web Store IDs come from the
  extension's signing key, so they are **the same on every OS**. Get one
  from the extension's Web Store URL or `chrome://extensions`.
- `WEBSTORE_MODE`: `allowed` (you may install them) or `force_installed`
  (Chrome installs them itself; you cannot remove or disable them).
- `UNPACKED_LINUX` / `UNPACKED_MACOS`: colon-separated folders. The ID is
  computed per machine (see below), so the same extension has a different
  ID on each machine.

The file is parsed, not executed by a shell; only `~` and `$HOME` expand.

## Where it lands

| OS | what | where |
|---|---|---|
| Linux | managed policy JSON | `/etc/opt/chrome/policies/managed/mp35n-extensions.json` (`root:root 0644`) |
| Linux | unpacked extension copies | `/usr/local/share/mp35n/extensions/<name>/` (`root:root`) |
| macOS | profile you approve | `com.google.Chrome.mobileconfig` (next to this README) |
| macOS | profile store | `/var/db/ConfigurationProfiles/Store` (SIP-protected) |
| macOS | what Chrome reads | `/Library/Managed Preferences/com.google.Chrome.plist`, written by macOS |

On macOS the script writes a configuration profile and opens it; approve it
in **System Settings → General → Device Management → mp35n Chrome policy**.
macOS 27 removed `profiles install`, so there is no CLI path.

Do not hand-place the plist in `/Library/Managed Preferences`. That file is
generated from the profile store; a copy without a record behind it has
nothing keeping it alive, and it does not survive. The profile installs to
the same path, which is why Chrome reads it either way — the difference is
who owns the file.

To undo: `System Settings → General → Device Management → Remove`, or
`./apply-policy.sh --remove` for the reminder text.

## What the policy contains

- `ExtensionSettings["*"].installation_mode = blocked`, plus `allowed` for
  each listed ID
- `ExtensionInstallBlocklist = ["*"]` + `ExtensionInstallAllowlist` (legacy pair)
- `BlockExternalExtensions = true` (kills the `External Extensions/*.json` drop-in)
- `ProxyMode = direct`: Chrome ignores every proxy (env vars, flags,
  extensions, settings)
- `CAPlatformIntegrationEnabled = false`: Chrome only trusts its built-in
  CAs, not ones added under your user (`~/.pki/nssdb`, login keychain)
- `DnsOverHttpsMode = off`: system DNS only, not a server set in the profile

The last three stop malware from reading your traffic and cookies with its
own proxy or DNS plus its own CA. Burp: use its built-in browser (Proxy →
Open browser); it has its own proxy and CA and is not affected.

Chrome's built-in component extensions (e.g. Web Store Payments) are not
affected.

## How unpacked extension IDs are derived

Chrome IDs are 32 characters from `[a-p]`: the first 32 hex digits of a
SHA-256, each nibble `0–f` mapped to `a–p`. The input is:

- **no `key` in manifest.json** → the folder's absolute path after
  `realpath()` (symlinks resolved). Different home directories mean
  different IDs per machine, and moving or renaming the folder silently
  changes the ID. Re-run the script.
- **`key` in manifest.json** (all Web Store extensions, or one you pin
  yourself) → the decoded public key. Same ID everywhere, regardless of path.

The script handles both and accepts Chrome-style manifests with `//`
comments and trailing commas.

To pin a dev extension so its ID stops depending on the path:

```sh
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out ~/.keys/stellite.pem
openssl pkey -in ~/.keys/stellite.pem -pubout -outform DER | base64 | tr -d '\n'
```

Paste the output into manifest.json as `"key": "…"`. The ID then changes
**once** to the key-derived value and is the same on every machine.
`chrome.storage` is keyed by ID and won't carry over. Keep the `.pem`
private; the manifest only holds the public half.

## Limits

- Admin/root can change or remove the policy.
- `--load-extension` on the command line is ignored by branded Chrome
  137+; `mp35n` also refuses to hand the cookie key to a Chrome launched
  with it. `DeveloperToolsAvailability = 2` would close it in policy too, but
  also disables DevTools, so it is not set.
- Chromium (`/etc/chromium/policies/managed/`) is not covered; Google Chrome only.
