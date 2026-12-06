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

**corner wedges:** any app window whose top edge sits flush under the menu bar (up to `STRIP_MAX_GAP`, 12px, below it) gets the strip extended down to meet it: the gap is filled and the two wedges between the bar and the window's rounded top corners are filleted along a `stripRadius` arc (default 16, `cobalt-60 strip radius <n>` to match your windows). wedges never paint over a window that's in front. the strip window is bar height + 12 + radius tall (transparent below the bar except for the wedges), and the wedges re-sync from the window list every 0.5s while the strip is up.

with system settings → accessibility → display → reduce transparency on, the menu bar is opaque and covers the strip.

### the tint (experimental)

recolours the menu bar items themselves. a click-through window at level 26, just above the menu bar (24) and its status items (25) and far below pop-up menus (101), holds a `CABackdropLayer`: the QuartzCore layer macOS uses for its own behind-window vibrancy. it samples what the window server draws beneath it and runs a `multiplyColor` filter over it, so white items become the tint colour while the black strip stays black. no screen capture, no extra permission, no dependencies.

both classes are private (undocumented) and looked up by name at runtime; if a macOS update drops them the tint logs why and disables itself. it's only up while the strip is, and fades with it: over bare wallpaper the multiply would tint the wallpaper too. it tints everything in the bar (clock, app menus, hover highlight), one colour for the lot, and expects a dark strip underneath.

## commands

the installed binary is on your PATH, so it controls itself:

    cobalt-60 on            start the agent
    cobalt-60 off           stop the agent (starts again at next login — the launchd plist stays)
    cobalt-60 status        installed / loaded / running + per-feature state
    cobalt-60 wall on|off   toggle the cursor boundary on its own
    cobalt-60 corners on|off
                            toggle the fullscreen corner filler on its own
    cobalt-60 strip on|off  toggle the menu bar strip on its own
    cobalt-60 strip color <hex>
                            strip colour, e.g. 1a1033 (default 000000)
    cobalt-60 strip opacity <0-1>
                            strip opacity (default 0.35)
    cobalt-60 strip radius <0-40>
                            corner radius the wedges follow (default 16)
    cobalt-60 strip reset   back to default colour, opacity + radius
    cobalt-60 tint on|off   recolour the menu bar items (experimental, default off)
    cobalt-60 tint <hex>    tint colour, turns the tint on (default ff6a00)

the feature switches persist in the defaults domain `dev.cobalt.cobalt-60` (they survive logins and daemon restarts — stopping the agent with `off` does not reset them). toggling a switch bounces the daemon so it re-reads the state instantly. all three default to **on**.

`install.sh` and `install.sh uninstall` remain the way to install or remove the whole thing (binary + launchd agent).

## install

    ./install.sh            build, sign, install, register launchd agent, start
    ./install.sh uninstall  stop agent, remove plist + installed binary

what it does: builds with swiftc, signs with the `cobalt-dev` codesign identity if present, copies the binary to `~/.local/bin/cobalt-60`, writes `~/Library/LaunchAgents/dev.cobalt.cobalt-60.plist`, and bootstraps the agent. the daemon starts at login and restarts on crash (`RunAtLoad` + `KeepAlive`).

## permissions

**Accessibility** (system settings → privacy & security → accessibility; os 27 renamed this pane "device control and data access" — same permission underneath). the event tap is the entire mechanism — without the grant, tap creation fails and the daemon writes the reason to its log and exits (launchd restarts it, it tries again, forever, politely).

the binary is installed to `~/.local/bin/cobalt-60` — that exact path is what you add to the accessibility list. signing with `cobalt-dev` matters here: ad-hoc (unsigned) builds change hash every rebuild and invalidate the grant; a signed build keeps it.

## notes

- logs: `/tmp/cobalt-60.err`
- the margin is 5px — constant `TOP_MARGIN` in main.swift if you want to change it; the corner arc is `CORNER_RADIUS` (14px)
- switch storage: `defaults write dev.cobalt.cobalt-60 wallEnabled -bool false`, `cornersEnabled` and `stripEnabled` do the same as the CLI toggles; `stripColor` (hex string), `stripOpacity` and `stripRadius` (floats) hold the strip look
- shows up in system settings → general → login items → "allow in the background"
