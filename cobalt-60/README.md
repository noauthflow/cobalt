# cobalt-60

the radioactive isotope of cobalt

three independent features in one agent:

- **the wall** — keeps the mouse cursor from entering the top 5px of the screen (the menu bar area)
- **the corner filler** — tiny black squares in the screen corners while a fullscreen app is up, hiding the wallpaper slivers the window server's rounding leaves behind. driven by workspace notifications, with a 2s reconciliation heartbeat as a safety net, so corner state can't wedge (a rapid hide/show used to be able to permanently suppress the patches until a daemon reset)
- **the strip** — a tinted band painted *behind* the menu bar items (but over the wallpaper) while any app window is open on that display. the native wallpaper, erythrite aerials included, keeps rendering everywhere else; close every window and the strip fades out to bare wallpaper

each can be toggled independently and the switches persist (see commands).

## how it works

an event tap (`CGEventTapCreate` on the HID tap) intercepts `mouseMoved`, `leftMouseDragged` and `otherMouseDragged` events **mid-flight** — before the window server delivers them. out-of-bounds events are rewritten in place: the y coordinate is clamped to 5px below the menu bar, so the cursor never crosses the line and never flickers. there is no polling, no correction loop, no lag; when the mouse is still the process sits in its run loop at 0% cpu.

the boundary is computed from the screen's `visibleFrame` (which excludes the menu bar), and recomputed on display changes — resolution switches, monitor plug/unplug.

**⇧ override:** hold ⇧ and the wall opens — the cursor can travel up into the menu bar. once you're up there, movement stays free even after you release ⇧ (no mid-menu snap back down); the wall re-arms the moment the cursor descends below the line again.

### the strip

one borderless, click-through window per display, sized to the menu bar (height read from `frame` minus `visibleFrame`, so notched displays get the taller bar) at window level 23, directly under the menu bar's 24. the glass menu bar draws its items on top; the strip draws on top of the wallpaper.

it's up on a display when `CGWindowListCopyWindowInfo` shows a visible layer-0 window overlapping it by at least 50×50 (skips invisible helper windows and slivers). it's hidden on true-fullscreen displays (the menu bar auto-hides there) and not created at all on displays whose menu bar is set to auto-hide. same update path as the corners: workspace notifications plus the 2s heartbeat. closing the last window inside an app fires no workspace notification, so that case fades out up to 2s late.

**corner wedges:** any app window whose top edge sits flush under the menu bar (up to `strip.max_gap`, default 12px, below it) gets the strip extended down to meet it: the gap is filled and the two wedges between the bar and the window's rounded top corners are filleted along a `strip.radius` arc (default 16; `cobalt-60 set strip.radius <n>` to match your windows). wedges never paint over a window that's in front. the strip window is bar height + max gap + radius tall (transparent below the bar except for the wedges), and the wedges re-sync from the window list every 0.5s while the strip is up.

with system settings → accessibility → display → reduce transparency on, the menu bar is opaque and covers the strip.

### the tint (experimental)

recolours the menu bar items themselves. a click-through window at level 26, just above the menu bar (24) and its status items (25) and far below pop-up menus (101), holds a `CABackdropLayer`: the QuartzCore layer macOS uses for its own behind-window vibrancy. it samples what the window server draws beneath it and runs a `multiplyColor` filter over it, so white items become the tint colour while the black strip stays black. no screen capture, no extra permission, no dependencies.

both classes are private (undocumented) and looked up by name at runtime; if a macOS update drops them the tint logs why and disables itself. it's only up while the strip is, and fades with it: over bare wallpaper the multiply would tint the wallpaper too. it tints everything in the bar (clock, app menus, hover highlight), one colour for the lot, and expects a dark strip underneath.

## config

the file is the whole truth: `~/.config/cobalt-60.conf`. every feature and every knob it has is a key there, the daemon follows it live (within a second of a save, no restart; colour changes restyle in place), and the CLI is only a client that reads and edits it. it's a TOML subset, so editors highlight it:

    theme = "mint"

    [wall]
    enabled = false
    margin = 5
    override = "shift"

    [corners]
    enabled = true
    radius = 14
    color = "000000"

    [strip]
    enabled = true
    radius = 16
    max_gap = 12

    [tint]
    enabled = true

    [theme.mint]
    strip = "0d1714"
    opacity = 1
    tint = "a6e3c4"

a missing key means its default; `cobalt-60 keys` lists every key with its type, default and meaning, and `cobalt-60 get` shows the effective value of each. bad values never break anything: they fall back to the default and are reported with their line number by `cobalt-60 check`, `status` and the daemon log.

themes are `[theme.<name>]` tables: `strip` (colour), `opacity` (0-1), `tint` (colour or `"none"`). first run writes `noir`, `lavender`, `ember`, `ocean`, `mint`, `rose` and `glass`; add your own by copying a table or with `cobalt-60 theme save <name>`. the tint multiplies everything in the bar, strip included, so a dark strip leaning the same hue as the tint looks cleanest.

files from the earlier ini-style format (with a `[features]` table) are converted automatically, the original kept as `cobalt-60.conf.bak`.

## commands

    cobalt-60 get [key]            effective settings (or one), defaults marked
    cobalt-60 set <key> <value>    write a key, e.g. set strip.radius 18
    cobalt-60 unset <key>          remove a key (back to its default) or a theme table
    cobalt-60 keys                 every key: type, default, meaning
    cobalt-60 check                validate the file
    cobalt-60 edit                 open it in $VISUAL / $EDITOR
    cobalt-60 path                 print its path

    cobalt-60 theme                list themes with colour swatches (* = active)
    cobalt-60 theme <name>         same as: set theme <name>
    cobalt-60 theme save <name>    copy the active theme to a new one and switch to it

    cobalt-60 status               agent + what each feature is doing right now
    cobalt-60 on | off             start / stop the agent (starts again at next login)
    cobalt-60 reset                restart the agent

every write prints the exact line it changed. `install.sh` and `install.sh uninstall` install or remove the binary and launchd agent; uninstalling leaves the config file.

## install

    ./install.sh            build, sign, install, register launchd agent, start
    ./install.sh uninstall  stop agent, remove plist + installed binary

what it does: builds with swiftc, signs with the `cobalt-dev` codesign identity if present, copies the binary to `~/.local/bin/cobalt-60`, writes `~/Library/LaunchAgents/dev.cobalt.cobalt-60.plist`, and bootstraps the agent. the daemon starts at login and restarts on crash (`RunAtLoad` + `KeepAlive`).

## permissions

**Accessibility** (system settings → privacy & security → accessibility; os 27 renamed this pane "device control and data access" — same permission underneath). the event tap is the entire mechanism — without the grant, tap creation fails and the daemon writes the reason to its log and exits (launchd restarts it, it tries again, forever, politely).

the binary is installed to `~/.local/bin/cobalt-60` — that exact path is what you add to the accessibility list. signing with `cobalt-dev` matters here: ad-hoc (unsigned) builds change hash every rebuild and invalidate the grant; a signed build keeps it.

## notes

- logs: `/tmp/cobalt-60.err`
- wall margin, corner radius/colour, strip radius and max gap: all keys in the config (`cobalt-60 keys`)
- shows up in system settings → general → login items → "allow in the background"
