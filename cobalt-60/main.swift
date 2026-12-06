import AppKit
import CoreGraphics

// cobalt-60 — keeps the mouse cursor from entering the top 5px of the
// screen (the menu bar area). event-tap based, zero polling. runs as a
// launchd agent; install/uninstall lives in install.sh.
//
// override: hold ⇧ and the wall opens — the cursor can travel up into the
// menu bar. once up there, movement stays free (no mid-menu slam back down)
// until the cursor descends below the wall line again.
//
//   cobalt-60          daemon mode (what launchd runs)
//   cobalt-60 on       start the wall (bootstrap + kickstart the agent)
//   cobalt-60 off      stop the wall (agent unloaded; restarts at next login)
//   cobalt-60 status   installed / loaded / running

let TOP_MARGIN: CGFloat = 5

// feature switches — persisted via `defaults` (domain dev.cobalt.cobalt-60),
// read by the daemon at startup. the CLI flips them and kickstarts the
// agent, so a toggle takes effect immediately and survives logins.
let defaultsSuite = "dev.cobalt.cobalt-60"
var wallOn = true
var cornersOn = true
var stripOn = true
let STRIP_DEFAULT_COLOR = "000000"
let STRIP_DEFAULT_OPACITY = 0.35
var stripColorHex = STRIP_DEFAULT_COLOR
var stripOpacity = STRIP_DEFAULT_OPACITY
let STRIP_DEFAULT_RADIUS = 16.0
var stripRadius = STRIP_DEFAULT_RADIUS
var tintOn = false
let TINT_DEFAULT_COLOR = "ff6a00"
var tintColorHex = TINT_DEFAULT_COLOR

func loadFeatures() {
    let d = UserDefaults(suiteName: defaultsSuite) ?? .standard
    wallOn = d.object(forKey: "wallEnabled") as? Bool ?? true
    cornersOn = d.object(forKey: "cornersEnabled") as? Bool ?? true
    stripOn = d.object(forKey: "stripEnabled") as? Bool ?? true
    stripColorHex = d.string(forKey: "stripColor") ?? STRIP_DEFAULT_COLOR
    stripOpacity = d.object(forKey: "stripOpacity") as? Double ?? STRIP_DEFAULT_OPACITY
    stripRadius = d.object(forKey: "stripRadius") as? Double ?? STRIP_DEFAULT_RADIUS
    tintOn = d.object(forKey: "tintEnabled") as? Bool ?? false
    tintColorHex = d.string(forKey: "tintColor") ?? TINT_DEFAULT_COLOR
}
let label = "dev.cobalt.cobalt-60"
let name = "cobalt-60"
let errLog = "/tmp/cobalt-60.err"
let plistPath = FileManager.default.homeDirectoryForCurrentUser.path
    + "/Library/LaunchAgents/\(label).plist"

// MARK: - tap state (file scope — CGEventTapCallBack is a C function pointer
// and cannot capture local context)

var minYFromTop: CGFloat = 0
// hysteresis for the ⇧ override: true while the cursor is above the wall
// line (it got there under ⇧, and stays free until it comes back down)
var aboveWall = false
// the wall only arms itself while exactly one display is connected. the
// y-only test lives in global display space, and a second monitor above or
// beside the main one shares (or undercuts) that y range — the wall would
// rewrite every event on it. so: multi-monitor = wall down, single = wall up.
var wallActive = true

func recomputeMinY() {
    wallActive = wallOn && NSScreen.screens.count <= 1
    FileHandle.standardError.write("recompute: screens=\(NSScreen.screens.count) wallActive=\(wallActive)\n".data(using: .utf8)!)
    guard let mainScreen = NSScreen.screens.first(where: { $0.frame.origin.y == 0 }) ?? NSScreen.main else { return }
    let screenHeight = mainScreen.frame.height
    // bottom edge of the menu bar, as distance from the top of the screen
    minYFromTop = screenHeight - mainScreen.visibleFrame.maxY + TOP_MARGIN
}

let tapCallback: CGEventTapCallBack = { _, type, event, _ in
    switch type {
    case .mouseMoved, .leftMouseDragged, .otherMouseDragged:
        if wallActive {
            let loc = event.location
            if loc.y >= minYFromTop {
                // below the line — wall doesn't apply; arm it again
                aboveWall = false
            } else {
                // ⇧ held = the wall is open. read from the HID source, not the
                // event: rewritten/cloned events don't always carry fresh flags
                let shift = CGEventSource.flagsState(.hidSystemState).contains(.maskShift)
                if shift || aboveWall {
                    aboveWall = true
                } else {
                    event.location = CGPoint(x: loc.x, y: minYFromTop)
                }
            }
        }
    default:
        break
    }
    return Unmanaged.passRetained(event)
}

// MARK: - corner filler (minimal)

// the window server rounds fullscreen windows; wallpaper shows through the
// cutouts. tiny black squares pinned at each screen corner, faded in while a
// fullscreen window is onscreen. nothing else.

// shaped black patches layered ABOVE the fullscreen window (a transparent
// app would see straight through anything behind it, so above is the only
// option). each patch is a square minus a disc — the black hugs the window
// server's rounding arc exactly. if a wallpaper sliver ever shows, bump
// CORNER_OVERLAP to 1 or 2.
let CORNER_RADIUS: CGFloat = 14
let CORNER_OVERLAP: CGFloat = 0

var cornerWindows: [(window: NSWindow, display: CGDirectDisplayID, corner: Int)] = []
// per-display corner mask — which patches are currently up. bits: 1 TL,
// 2 TR, 4 BL, 8 BR. all four = true fullscreen; bottom two only = fullscreen
// apart from the menu bar (the window falls short of the display by the
// menu bar's height, so only its bottom corners are rounded cutouts — the
// top corners sit under the menu bar, which already covers them)
var cornerMasks: [CGDirectDisplayID: Int] = [:]
// per-window desired visibility, parallel to cornerWindows. the heartbeat
// reconciles the windows' ACTUAL state (ordered in? alpha?) against this,
// so a missed notification or a racing orderOut can never wedge the filler
var cornerWantsShown: [Bool] = []

final class CornerView: NSView {
    let corner: Int // which screen corner this patch is: 0 TL, 1 TR, 2 BL, 3 BR

    init(corner: Int, frame rect: NSRect) {
        self.corner = corner
        super.init(frame: rect)
    }

    required init?(coder: NSCoder) { fatalError("unsupported") }

    override func draw(_ dirtyRect: NSRect) {
        let r = CORNER_RADIUS
        let d = r - CORNER_OVERLAP
        let w = bounds.width, h = bounds.height
        guard let ctx = NSGraphicsContext.current else { return }

        // 1. black over the whole patch…
        NSColor.black.setFill()
        bounds.fill()

        // 2. …then erase a disc inset from the screen corner, so the black
        //    only fills the rounded cutout and follows the arc
        let c: NSPoint
        switch corner {
        case 0:  c = NSPoint(x: r,     y: h - r) // TL — screen corner at patch top-left
        case 1:  c = NSPoint(x: w - r, y: h - r) // TR
        case 2:  c = NSPoint(x: r,     y: r)     // BL
        default: c = NSPoint(x: w - r, y: r)     // BR
        }
        ctx.compositingOperation = .clear
        NSColor.clear.setFill()
        NSBezierPath(ovalIn: NSRect(x: c.x - d, y: c.y - d, width: 2 * d, height: 2 * d)).fill()
        ctx.compositingOperation = .sourceOver
    }
}

func makeCornerFillers() {
    for (w, _, _) in cornerWindows { w.orderOut(nil) }
    cornerWindows.removeAll()
    cornerWantsShown.removeAll()
    cornerMasks = [:]
    let s = CORNER_RADIUS + CORNER_OVERLAP
    for screen in NSScreen.screens {
        var corner = 0 // 0 TL, 1 TR, 2 BL, 3 BR — reset per screen
        let f = screen.frame
        for rect in [
            NSRect(x: f.minX,     y: f.maxY - s, width: s, height: s),  // top-left
            NSRect(x: f.maxX - s, y: f.maxY - s, width: s, height: s),  // top-right
            NSRect(x: f.minX,     y: f.minY,     width: s, height: s),  // bottom-left
            NSRect(x: f.maxX - s, y: f.minY,     width: s, height: s),  // bottom-right
        ] {
            let w = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
            w.backgroundColor = .clear
            w.isOpaque = false
            w.hasShadow = false
            w.ignoresMouseEvents = true
            // level 21: above fullscreen windows (0) and the dock (20), below
            // the menu bar (24) and elgiloy's overlay (25). MUST be ≥ 20 —
            // elgiloy's begin() guard ignores the topmost window only when it's
            // system chrome (layer ≥ 20); a floating-level patch up here used to
            // make elgiloy think a launcher overlay was open and swallow ctrl+tab
            w.level = NSWindow.Level(rawValue: 21)
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
            w.alphaValue = 0
            w.contentView = CornerView(corner: corner, frame: NSRect(origin: .zero, size: rect.size))
            let display = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0
            cornerWindows.append((w, display, corner))
            corner += 1
            cornerWantsShown.append(false)
        }
    }
}

// show patches only on the displays that actually have a fullscreen window;
// other monitors keep their wallpaper corners. the mask decides per corner —
// menu-bar fullscreen lights up just the bottom two.
func setCorners(_ masks: [CGDirectDisplayID: Int], force: Bool = false) {
    guard force || masks != cornerMasks else { return }
    cornerMasks = masks
    for (i, entry) in cornerWindows.enumerated() {
        let shown = (masks[entry.display] ?? 0) & (1 << entry.corner) != 0
        cornerWantsShown[i] = shown
        let w = entry.window
        if shown { w.orderFrontRegardless() }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.25
            w.animator().alphaValue = shown ? 1 : 0
        }
        if !shown {
            // delayed orderOut — checks LIVE state (fullscreenDisplays), never
            // a captured set. the old version froze the set from this call:
            // hide → show within the 0.3s grace window let the stale closure
            // order out a patch a newer transition had just re-shown, and the
            // dedup guard above then kept it hidden forever (the soft-lock).
            // all of this runs on the main queue, so reading the global here
            // is atomic with respect to every other setCorners call.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak w] in
                if let w, (cornerMasks[entry.display] ?? 0) & (1 << entry.corner) == 0 { w.orderOut(nil) }
            }
        }
    }
}

// reconcile actual window state against what we want. the event-driven path
// (workspace notifications + debounced evals) can miss transitions or sample
// CGWindowList mid-animation; this catches anything it got wrong.
func reconcileCorners() {
    for (i, entry) in cornerWindows.enumerated() {
        let shown = cornerWantsShown[i]
        let w = entry.window
        if shown {
            // the soft-lock signature: state says shown, window is ordered out
            // (or still translucent from a fade that never completed)
            if !w.isVisible || w.alphaValue < 0.99 {
                w.orderFrontRegardless()
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.25
                    w.animator().alphaValue = 1
                }
            }
        } else if w.isVisible && w.alphaValue > 0.01 {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                w.animator().alphaValue = 0
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak w] in
                if let w, !cornerWantsShown[i] { w.orderOut(nil) }
            }
        }
    }
}

// safety net: every 2s recompute the truth from the window list and reconcile.
// nothing event-driven is load-bearing for correctness anymore — a missed
// notification degrades to a 2s-late update instead of a stuck state.
// covers both the corner filler and the menu bar strip.
func startOverlayHeartbeat() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
        if cornersOn {
            let truth = fullscreenCornerMasks()
            if truth != cornerMasks {
                setCorners(truth)
            } else {
                reconcileCorners()
            }
        }
        if stripOn {
            let truth = stripDisplaysWanted()
            if truth != stripDisplays {
                setStrips(truth)
            } else {
                reconcileStrips()
            }
        }
        startOverlayHeartbeat()
    }
}

// per-display corner mask for onscreen layer-0 windows (fullscreen apps).
// bits: 1 TL, 2 TR, 4 BL, 8 BR. a window covering the whole display gets all
// four; one covering everything EXCEPT the menu bar strip gets just the
// bottom two — fullscreen-with-visible-menu-bar leaves the window exactly
// menu-bar-height short of the display, and the old full-height check used
// to miss it entirely, leaving the bottom cutouts showing wallpaper.
func fullscreenCornerMasks() -> [CGDirectDisplayID: Int] {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return [:] }
    let layer0 = list.filter { ($0[kCGWindowLayer as String] as? Int) == 0 }
    func bounds(_ d: [String: Any]) -> CGRect {
        guard let b = d[kCGWindowBounds as String] as? [String: NSNumber] else { return .null }
        return CGRect(x: b["X"]?.doubleValue ?? 0, y: b["Y"]?.doubleValue ?? 0,
                      width: b["Width"]?.doubleValue ?? 0, height: b["Height"]?.doubleValue ?? 0)
    }
    var masks: [CGDirectDisplayID: Int] = [:]
    for screen in NSScreen.screens {
        guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { continue }
        let db = CGDisplayBounds(id)
        // menu bar height: what the window may fall short by and still count.
        // (CG bounds use a top-left origin, so "short at the top" = larger minY)
        let menuBarH = screen.frame.maxY - screen.visibleFrame.maxY
        var mask = 0
        for d in layer0 {
            let r = bounds(d)
            guard abs(r.minX - db.minX) <= 2, r.width >= db.width - 2 else { continue }
            let bottomOk = abs(r.maxY - db.maxY) <= 2
            if bottomOk, abs(r.minY - db.minY) <= 2, r.height >= db.height - 2 {
                mask |= 0b1111 // true fullscreen — all four corners
            } else if bottomOk, menuBarH > 0,
                      r.height >= db.height - menuBarH - 2, r.height < db.height - 2 {
                mask |= 0b1100 // fullscreen apart from the menu bar — bottom two only
            }
        }
        if mask != 0 { masks[id] = mask }
    }
    return masks
}

// MARK: - menu bar strip

// a tinted band painted behind the menu bar items while any app window is
// up on that display. sits one level under the menu bar (24), so the glass
// menu bar draws its items on top of the strip and the strip sits on top of
// the wallpaper — the native wallpaper (erythrite aerials included) keeps
// rendering everywhere else. no window ⇒ strip fades out, bare wallpaper.
// hidden on true-fullscreen displays (the menu bar is auto-hidden there) and
// skipped on displays whose menu bar is set to auto-hide.

var stripWindows: [(window: NSWindow, display: CGDirectDisplayID)] = []
// displays whose strip is currently up
var stripDisplays: Set<CGDirectDisplayID> = []
// per-window desired visibility, parallel to stripWindows (heartbeat target)
var stripWantsShown: [Bool] = []

func parseHex(_ s: String) -> (CGFloat, CGFloat, CGFloat)? {
    var h = s.trimmingCharacters(in: .whitespaces)
    if h.hasPrefix("#") { h.removeFirst() }
    guard h.count == 6, let v = UInt32(h, radix: 16) else { return nil }
    return (CGFloat((v >> 16) & 0xff) / 255, CGFloat((v >> 8) & 0xff) / 255, CGFloat(v & 0xff) / 255)
}

func stripColor() -> CGColor {
    let (r, g, b) = parseHex(stripColorHex) ?? (0, 0, 0)
    return CGColor(srgbRed: r, green: g, blue: b, alpha: CGFloat(max(0, min(1, stripOpacity))))
}

// AppKit shoves windows out from under the menu bar when they're ordered in;
// the strip has to sit exactly there, so opt out of that constraint
final class StripWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

// how far below the menu bar a window's top edge may sit and still get the
// strip extended down to meet it (the gap is filled, corners filleted)
let STRIP_MAX_GAP: CGFloat = 12

// the band itself, plus "ears": for every app window whose top edge sits
// flush under the menu bar, the strip fills any gap down to it and the two
// wedges between the bar and the window's rounded top corners — so the
// strip flows into the window instead of leaving wallpaper in the corners.
// flipped, so coordinates match CG (y down from the top of the display).
final class StripView: NSView {
    let barH: CGFloat
    var shapes: [CGRect] = []          // gap fills, view coords
    var wedges: [(CGPoint, Bool)] = [] // window top corner, isLeft
    init(barH: CGFloat, frame rect: NSRect) {
        self.barH = barH
        super.init(frame: rect)
    }
    required init?(coder: NSCoder) { fatalError("unsupported") }
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let r = CGFloat(stripRadius)
        // one path, one fill — pieces never double up the tint where they meet
        let path = CGMutablePath()
        path.addRect(CGRect(x: 0, y: 0, width: bounds.width, height: barH))
        for g in shapes { path.addRect(g) }
        for (p, left) in wedges {
            // corner → along the top edge by r → the window's rounding arc
            // (centre r in from the corner) → down the side → corner
            let along = CGPoint(x: left ? p.x + r : p.x - r, y: p.y)
            let down = CGPoint(x: p.x, y: p.y + r)
            path.move(to: p)
            path.addLine(to: along)
            path.addArc(tangent1End: p, tangent2End: down, radius: r)
            path.closeSubpath()
        }
        ctx.addPath(path)
        ctx.setFillColor(stripColor())
        ctx.fillPath(using: .winding)
    }
}

// MARK: - menu bar tint (experimental)

// recolours the menu bar's own items. a window just ABOVE the menu bar holds
// a CABackdropLayer — the private QuartzCore layer macOS uses for its own
// behind-window vibrancy — which samples whatever the window server draws
// beneath it and runs a filter over it. the filter is a plain colour
// multiply: white icons/text become the tint, the black strip stays black,
// anti-aliased edges scale smoothly. click-through, and below pop-up menus
// (level 101), so open menus keep their normal colours.
//
// private API: CABackdropLayer and CAFilter are looked up by name at
// runtime. if a macOS update removes or renames them, the tint quietly
// disables itself (logged) rather than crashing. only shown while the strip
// is up — over bare wallpaper the multiply would tint the wallpaper too.

var tintWindows: [CGDirectDisplayID: NSWindow] = [:]

func tintCGColor() -> CGColor {
    let (r, g, b) = parseHex(tintColorHex) ?? (1, 0.42, 0)
    return CGColor(srgbRed: r, green: g, blue: b, alpha: 1)
}

func makeTintLayer() -> CALayer? {
    guard let backdropClass = NSClassFromString("CABackdropLayer") as? CALayer.Type,
          let filterClass = NSClassFromString("CAFilter") as? NSObject.Type else {
        FileHandle.standardError.write("tint: CABackdropLayer/CAFilter not available on this macOS — tint disabled\n".data(using: .utf8)!)
        return nil
    }
    let layer = backdropClass.init()
    // sample other processes' windows, not just our own — without this the
    // backdrop only sees content inside this window (nothing)
    guard layer.responds(to: NSSelectorFromString("setWindowServerAware:")) else {
        FileHandle.standardError.write("tint: backdrop layer has no windowServerAware — tint disabled\n".data(using: .utf8)!)
        return nil
    }
    layer.setValue(true, forKey: "windowServerAware")
    if layer.responds(to: NSSelectorFromString("setScale:")) { layer.setValue(1.0, forKey: "scale") }
    let make = NSSelectorFromString("filterWithType:")
    guard filterClass.responds(to: make),
          let filter = filterClass.perform(make, with: "multiplyColor")?.takeUnretainedValue() as? NSObject else {
        FileHandle.standardError.write("tint: CAFilter multiplyColor unavailable — tint disabled\n".data(using: .utf8)!)
        return nil
    }
    filter.setValue(tintCGColor(), forKey: "inputColor")
    layer.filters = [filter]
    return layer
}

func makeStrips() {
    for (w, _) in stripWindows { w.orderOut(nil) }
    for w in tintWindows.values { w.orderOut(nil) }
    tintWindows = [:]
    stripWindows.removeAll()
    stripWantsShown.removeAll()
    stripDisplays = []
    for screen in NSScreen.screens {
        let f = screen.frame
        // menu bar height straight from the screen — taller on notched displays,
        // 0 when the menu bar auto-hides (nothing to paint behind then)
        let h = f.maxY - screen.visibleFrame.maxY
        guard h > 0 else { continue }
        // taller than the bar: room below for the gap fill + corner wedges
        let fullH = h + STRIP_MAX_GAP + CGFloat(stripRadius)
        let rect = NSRect(x: f.minX, y: f.maxY - fullH, width: f.width, height: fullH)
        let w = StripWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        w.backgroundColor = .clear
        w.isOpaque = false
        w.hasShadow = false
        w.ignoresMouseEvents = true
        // level 23: directly under the menu bar (24) so its items render on
        // top; above the corner patches (21) and the dock (20). ≥ 20 keeps
        // elgiloy treating it as system chrome (see the corner filler note)
        w.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue - 1)
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        w.alphaValue = 0
        w.contentView = StripView(barH: h, frame: NSRect(origin: .zero, size: rect.size))
        let display = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0
        stripWindows.append((w, display))

        if tintOn, let backdrop = makeTintLayer() {
            let bar = NSRect(x: f.minX, y: f.maxY - h, width: f.width, height: h)
            let t = StripWindow(contentRect: bar, styleMask: [.borderless], backing: .buffered, defer: false)
            t.backgroundColor = .clear
            t.isOpaque = false
            t.hasShadow = false
            t.ignoresMouseEvents = true
            // level 26: above the menu bar (24) and its status items (25),
            // far below pop-up menus (101)
            t.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
            t.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
            t.alphaValue = 0
            let tv = NSView(frame: NSRect(origin: .zero, size: bar.size))
            backdrop.frame = tv.bounds
            tv.layer = backdrop // layer-hosting: set the layer before wantsLayer
            tv.wantsLayer = true
            t.contentView = tv
            tintWindows[display] = t
        }
        stripWantsShown.append(false)
    }
}

// displays that should show the strip: any real app window (layer 0, visible,
// not a sliver) on them, and not in true fullscreen
func stripDisplaysWanted() -> Set<CGDirectDisplayID> {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
    let me = Int(getpid())
    let rects: [CGRect] = list.compactMap { d in
        guard (d[kCGWindowLayer as String] as? Int) == 0,
              (d[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
              (d[kCGWindowOwnerPID as String] as? Int) != me,
              let b = d[kCGWindowBounds as String] as? [String: NSNumber] else { return nil }
        return CGRect(x: b["X"]?.doubleValue ?? 0, y: b["Y"]?.doubleValue ?? 0,
                      width: b["Width"]?.doubleValue ?? 0, height: b["Height"]?.doubleValue ?? 0)
    }
    let fullscreen = fullscreenCornerMasks()
    var out: Set<CGDirectDisplayID> = []
    for screen in NSScreen.screens {
        guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { continue }
        if fullscreen[id] == 0b1111 { continue }
        let db = CGDisplayBounds(id)
        // ignore invisible helper windows and slivers: needs a real 50×50 overlap
        if rects.contains(where: { let i = $0.intersection(db); return !i.isNull && i.width >= 50 && i.height >= 50 }) {
            out.insert(id)
        }
    }
    return out
}

// recompute each strip's ears from the live window list. cheap (one
// CGWindowList call), run every 0.5s while the strip is on so the ears keep
// up with windows being moved or resized.
func refreshStripEars() {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return }
    let me = Int(getpid())
    // front-to-back, as CGWindowList returns them
    let rects: [CGRect] = list.compactMap { d in
        guard (d[kCGWindowLayer as String] as? Int) == 0,
              (d[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
              (d[kCGWindowOwnerPID as String] as? Int) != me,
              let b = d[kCGWindowBounds as String] as? [String: NSNumber] else { return nil }
        let r = CGRect(x: b["X"]?.doubleValue ?? 0, y: b["Y"]?.doubleValue ?? 0,
                       width: b["Width"]?.doubleValue ?? 0, height: b["Height"]?.doubleValue ?? 0)
        return r.width >= 50 && r.height >= 50 ? r : nil
    }
    let rad = CGFloat(stripRadius)
    for (w, display) in stripWindows {
        // a strip that's hidden or fading out keeps its last shape, so the
        // wedges fade together with the bar instead of vanishing first
        guard stripDisplays.contains(display), let v = w.contentView as? StripView else { continue }
        let db = CGDisplayBounds(display)
        var shapes: [CGRect] = []
        var wedges: [(CGPoint, Bool)] = []
        for (i, g) in rects.enumerated() {
            // window rect in the strip's coordinates (y down from display top)
            let r = g.offsetBy(dx: -db.minX, dy: -db.minY)
            let gap = r.minY - v.barH
            guard gap >= -2, gap <= STRIP_MAX_GAP,
                  r.maxX > 0, r.minX < db.width else { continue }
            let front = rects[..<i].map { $0.offsetBy(dx: -db.minX, dy: -db.minY) }
            // never paint over a window that's in front of this one
            func covered(_ x: CGRect) -> Bool { front.contains { $0.intersects(x) } }
            if gap > 0 {
                let fill = CGRect(x: r.minX, y: v.barH, width: r.width, height: gap)
                if !covered(fill.insetBy(dx: rad, dy: 0)) { shapes.append(fill) }
            }
            for left in [true, false] {
                let p = CGPoint(x: left ? r.minX : r.maxX, y: r.minY)
                let probe = CGRect(x: left ? p.x + 1 : p.x - 2, y: p.y + 1, width: 1, height: 1)
                if !front.contains(where: { $0.contains(probe.origin) && $0 != r }) {
                    wedges.append((p, left))
                }
            }
        }
        let changed = shapes != v.shapes
            || wedges.count != v.wedges.count
            || zip(wedges, v.wedges).contains { $0.0 != $1.0 || $0.1 != $1.1 }
        if changed {
            v.shapes = shapes
            v.wedges = wedges
            v.needsDisplay = true
        }
    }
}

func startEarTimer() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
        // visibility is checked here too, not just on the 2s heartbeat: a
        // window closing must hide the strip in the same tick its wedges
        // would change, or the bar lingers while the wedges are already gone
        if stripOn {
            let wanted = stripDisplaysWanted()
            if wanted != stripDisplays { setStrips(wanted) } else if !wanted.isEmpty { refreshStripEars() }
        }
        startEarTimer()
    }
}

func setStrips(_ wanted: Set<CGDirectDisplayID>, force: Bool = false) {
    guard force || wanted != stripDisplays else { return }
    stripDisplays = wanted
    refreshStripEars()
    for (i, entry) in stripWindows.enumerated() {
        let shown = wanted.contains(entry.display)
        stripWantsShown[i] = shown
        // strip and its tint fade as one
        for w in stripGroup(entry) {
            if shown { w.orderFrontRegardless() }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                w.animator().alphaValue = shown ? 1 : 0
            }
            if !shown {
                // same live-state check as the corner filler — never a captured set
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak w] in
                    if let w, !stripDisplays.contains(entry.display) { w.orderOut(nil) }
                }
            }
        }
    }
}

func stripGroup(_ entry: (window: NSWindow, display: CGDirectDisplayID)) -> [NSWindow] {
    [entry.window] + (tintWindows[entry.display].map { [$0] } ?? [])
}

func reconcileStrips() {
    for (i, entry) in stripWindows.enumerated() {
      for w in stripGroup(entry) {
        if stripWantsShown[i] {
            if !w.isVisible || w.alphaValue < 0.99 {
                w.orderFrontRegardless()
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.25
                    w.animator().alphaValue = 1
                }
            }
        } else if w.isVisible && w.alphaValue > 0.01 {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                w.animator().alphaValue = 0
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak w] in
                if let w, i < stripWantsShown.count, !stripWantsShown[i] { w.orderOut(nil) }
            }
        }
      }
    }
}

var overlayEval: DispatchWorkItem?

func scheduleOverlayUpdate() {
    overlayEval?.cancel()
    let item = DispatchWorkItem {
        if cornersOn { setCorners(fullscreenCornerMasks()) }
        if stripOn { setStrips(stripDisplaysWanted()) }
    }
    overlayEval = item
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: item)
}

func rebuildOverlays() {
    if cornersOn { makeCornerFillers() }
    if stripOn { makeStrips() }
    scheduleOverlayUpdate()
}

// MARK: - daemon

func runDaemon() -> Never {
    loadFeatures()
    // touch the app object first — NSScreen.screens is empty until the
    // process has talked to the window server
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    recomputeMinY()
    // at login the daemon can still beat display enumeration; re-check after
    // the run loop is live so the wall/corners don't stick on stale state
    for delay in [0.5, 3.0] {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            recomputeMinY()
            rebuildOverlays()
        }
    }
    // recompute on display changes (resolution switch, monitor plug/unplug,
    // menu bar auto-hide toggled)
    NotificationCenter.default.addObserver(
        forName: NSApplication.didChangeScreenParametersNotification,
        object: nil, queue: nil
    ) { _ in
        recomputeMinY()
        rebuildOverlays()
    }

    if cornersOn { makeCornerFillers() }
    if stripOn { makeStrips() }
    if cornersOn || stripOn { startOverlayHeartbeat() }
    if stripOn { startEarTimer() }

    // overlay updates are driven by workspace events (space change, app
    // activate/launch/quit/hide — entering/exiting fullscreen always fires one
    // of these). a window closed inside the active app fires none; the 2s
    // heartbeat picks that up. only observed when an overlay is enabled.
    if cornersOn || stripOn {
        let wnc = NSWorkspace.shared.notificationCenter
        let observers = [
            wnc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: nil) { _ in scheduleOverlayUpdate() },
            wnc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil) { _ in scheduleOverlayUpdate() },
            wnc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: nil) { _ in scheduleOverlayUpdate() },
            wnc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: nil) { _ in scheduleOverlayUpdate() },
            // hide/unhide (Cmd+H) used to be covered only indirectly by the
            // activate events; ghostty-style hide/show is exactly this path
            wnc.addObserver(forName: NSWorkspace.didHideApplicationNotification, object: nil, queue: nil) { _ in scheduleOverlayUpdate() },
            wnc.addObserver(forName: NSWorkspace.didUnhideApplicationNotification, object: nil, queue: nil) { _ in scheduleOverlayUpdate() },
        ]
        _ = observers // keep alive for the life of the process
    }

    guard let tap = CGEvent.tapCreate(
        tap: .cghidEventTap,
        place: .headInsertEventTap,
        options: .defaultTap,
        eventsOfInterest: CGEventMask((1 << CGEventType.mouseMoved.rawValue)
            | (1 << CGEventType.leftMouseDragged.rawValue)
            | (1 << CGEventType.otherMouseDragged.rawValue)),
        callback: tapCallback,
        userInfo: nil
    ) else {
        FileHandle.standardError.write("failed to create event tap — grant accessibility to the binary\n".data(using: .utf8)!)
        exit(1)
    }

    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)

    // full app run loop — needed for workspace notifications to fire
    app.run()
    exit(0)
}

// MARK: - subcommands (thin launchctl wrappers — install/uninstall lives in install.sh)

@discardableResult
func sh(_ command: String) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", command]
    p.standardOutput = Pipe()
    p.standardError = Pipe()
    do { try p.run() } catch { return 1 }
    p.waitUntilExit()
    return p.terminationStatus
}

let gui = "gui/\(getuid())"

func agentLoaded() -> Bool {
    sh("launchctl print \(gui)/\(label) >/dev/null 2>&1") == 0
}

// the daemon registers as "cobalt-60" — but so does this CLI invocation,
// so exclude our own pid from the check
func daemonRunning() -> Bool {
    sh("pgrep -x \(name) | grep -vw \(getpid()) >/dev/null 2>&1") == 0
}

func cmdOn() {
    guard FileManager.default.fileExists(atPath: plistPath) else {
        print("not installed — run install.sh first"); exit(1)
    }
    if !agentLoaded() {
        sh("launchctl bootstrap \(gui) '\(plistPath)'")
    }
    sh("launchctl kickstart -k \(gui)/\(label)")
    print(daemonRunning()
        ? "agent is up — wall: \(wallOn ? "on" : "off"), corners: \(cornersOn ? "on" : "off"), strip: \(stripOn ? "on" : "off")"
        : "starting… if it won't stay up, check \(errLog) (usually a missing accessibility grant)")
}

func cmdOff() {
    guard agentLoaded() || daemonRunning() else {
        print("already off"); exit(0)
    }
    sh("launchctl bootout \(gui)/\(label)")
    sh("pkill -x \(name) 2>/dev/null")
    print("agent is down (starts again at next login — plist kept; wall/corner switches are kept too)")
}

// flip one feature switch and bounce the daemon so it re-reads it
func toggleFeature(key: String, enable: Bool, name: String) {
    guard FileManager.default.fileExists(atPath: plistPath) else {
        print("not installed — run install.sh first"); exit(1)
    }
    let d = UserDefaults(suiteName: defaultsSuite) ?? .standard
    d.set(enable, forKey: key)
    if agentLoaded() {
        sh("launchctl kickstart -k \(gui)/\(label)")
    }
    print("\(name): \(enable ? "on" : "off")")
    print(daemonRunning()
        ? "  daemon reloaded"
        : "  note: daemon not running — switch applies at next start")
}

// bounce the daemon: corner filler windows are rebuilt from scratch and the
// wall re-arms — for when the fullscreen corner patches glitch out
func cmdReset() {
    guard agentLoaded() || daemonRunning() else {
        print("not running — run cobalt-60 on"); exit(1)
    }
    sh("launchctl kickstart -k \(gui)/\(label)")
    print(daemonRunning()
        ? "reset — corner fillers rebuilt, wall re-armed"
        : "restarting… (check \(errLog) if it doesn't come back)")
}

func cmdStatus() {
    let installed = FileManager.default.fileExists(atPath: plistPath)
    let loaded = agentLoaded()
    let running = daemonRunning()

    print("agent:    \(installed ? "installed (\(plistPath))" : "not installed — run install.sh")")
    print("launchd:  \(loaded ? "loaded" : "not loaded")")
    print("process:  \(running ? "running" : "not running")")

    if running {
        // live state — this is a separate process from the daemon, so its own
        // feature vars are defaults; recompute what the daemon computes
        recomputeMinY()
        let wallEffective = wallOn && NSScreen.screens.count <= 1
        if wallEffective {
            print("wall:     up — cursor held \(Int(TOP_MARGIN))px below the menu bar (hold ⇧ to pass through)")
        } else if wallOn {
            print("wall:     standing down — \(NSScreen.screens.count) displays connected (auto-off; arms itself when back to one)")
        } else {
            print("wall:     disabled — cursor boundary inactive")
        }
        if cornersOn {
            let masks = fullscreenCornerMasks()
            let full = masks.values.filter { $0 == 0b1111 }.count
            let partial = masks.count - full
            print("corners:  on — black on fullscreen displays only (\(NSScreen.screens.count) displays watched, \(full) fullscreen\(partial > 0 ? ", \(partial) fullscreen-minus-menu-bar (bottom corners)" : ""))")
        } else {
            print("corners:  disabled — fullscreen cutouts show wallpaper")
        }
        if stripOn {
            let up = stripDisplaysWanted().count
            print("strip:    on — #\(stripColorHex) @ \(stripOpacity) behind the menu bar (\(up) of \(NSScreen.screens.count) displays have app windows)")
        } else {
            print("strip:    disabled — menu bar shows bare wallpaper")
        }
        print(tintOn
            ? "tint:     on — menu bar items #\(tintColorHex) while the strip is up\(stripOn ? "" : " (inactive: strip is off)")"
            : "tint:     off — menu bar items keep their system colour")
    } else if loaded {
        print("state:    down — launchd is retrying; check \(errLog)")
        if let tail = try? String(contentsOfFile: errLog, encoding: .utf8).suffix(200) {
            print("log:      \(tail.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    } else {
        print("state:    off (starts again at next login)")
    }
    print("switches: wall \(wallOn ? "on" : "off") · corners \(cornersOn ? "on" : "off") · strip \(stripOn ? "on" : "off") · tint \(tintOn ? "on" : "off") (persisted)")
}

// MARK: - entry

let args = CommandLine.arguments
switch args.count > 1 ? args[1] : "run" {
case "run":              runDaemon()
case "on", "enable":     loadFeatures(); cmdOn()
case "off", "disable":   loadFeatures(); cmdOff()
case "reset":            loadFeatures(); cmdReset()
case "status":           loadFeatures(); cmdStatus()
case "wall":
    loadFeatures()
    guard args.count > 2, ["on", "off"].contains(args[2]) else {
        print("usage: cobalt-60 wall on|off"); exit(1)
    }
    toggleFeature(key: "wallEnabled", enable: args[2] == "on", name: "wall")
case "corners", "corner":
    loadFeatures()
    guard args.count > 2, ["on", "off"].contains(args[2]) else {
        print("usage: cobalt-60 corners on|off"); exit(1)
    }
    toggleFeature(key: "cornersEnabled", enable: args[2] == "on", name: "corners")
case "strip":
    loadFeatures()
    let usage = "usage: cobalt-60 strip on|off | color <hex> | opacity <0-1> | radius <0-40> | reset"
    guard args.count > 2 else { print(usage); exit(1) }
    let d = UserDefaults(suiteName: defaultsSuite) ?? .standard
    switch args[2] {
    case "on", "off":
        toggleFeature(key: "stripEnabled", enable: args[2] == "on", name: "strip")
    case "color", "colour":
        guard args.count > 3, parseHex(args[3]) != nil else { print("usage: cobalt-60 strip color <hex>  (e.g. 1a1033 or #ff6a00)"); exit(1) }
        let hex = args[3].hasPrefix("#") ? String(args[3].dropFirst()) : args[3]
        d.set(hex.lowercased(), forKey: "stripColor")
        toggleFeature(key: "stripEnabled", enable: true, name: "strip color #\(hex.lowercased())")
    case "opacity":
        guard args.count > 3, let o = Double(args[3]), (0...1).contains(o) else { print("usage: cobalt-60 strip opacity <0-1>"); exit(1) }
        d.set(o, forKey: "stripOpacity")
        toggleFeature(key: "stripEnabled", enable: true, name: "strip opacity \(o)")
    case "radius":
        guard args.count > 3, let r = Double(args[3]), (0...40).contains(r) else { print("usage: cobalt-60 strip radius <0-40>  (window corner radius the wedges follow)"); exit(1) }
        d.set(r, forKey: "stripRadius")
        toggleFeature(key: "stripEnabled", enable: true, name: "strip radius \(r)")
    case "reset":
        d.removeObject(forKey: "stripColor")
        d.removeObject(forKey: "stripOpacity")
        d.removeObject(forKey: "stripRadius")
        toggleFeature(key: "stripEnabled", enable: true, name: "strip #\(STRIP_DEFAULT_COLOR) @ \(STRIP_DEFAULT_OPACITY)")
    default:
        print(usage); exit(1)
    }
case "tint":
    loadFeatures()
    guard args.count > 2 else { print("usage: cobalt-60 tint on|off|<hex>"); exit(1) }
    switch args[2] {
    case "on", "off":
        toggleFeature(key: "tintEnabled", enable: args[2] == "on", name: "tint")
    default:
        guard parseHex(args[2]) != nil else { print("usage: cobalt-60 tint on|off|<hex>  (e.g. ff6a00 or #7aa2f7)"); exit(1) }
        let hex = (args[2].hasPrefix("#") ? String(args[2].dropFirst()) : args[2]).lowercased()
        (UserDefaults(suiteName: defaultsSuite) ?? .standard).set(hex, forKey: "tintColor")
        toggleFeature(key: "tintEnabled", enable: true, name: "tint #\(hex)")
    }
default:
    print("""
    usage: cobalt-60 [command]

      (none)              daemon mode (what launchd runs)
      on, enable          start the agent
      off, disable        stop the agent (starts again at next login)
      reset               restart the agent — rebuilds corner fillers, re-arms
                          the wall (use when the black corners glitch)
      status              installed / loaded / running + per-feature state
      wall on|off         toggle the cursor boundary on its own
      corners on|off      toggle the fullscreen corner filler on its own
      strip on|off        toggle the tint behind the menu bar (shown while
                          app windows are open)
      strip color <hex>   strip colour, e.g. 1a1033 (default \(STRIP_DEFAULT_COLOR))
      strip opacity <0-1> strip opacity (default \(STRIP_DEFAULT_OPACITY))
      strip radius <0-40> window corner radius the corner wedges follow
                          (default \(STRIP_DEFAULT_RADIUS))
      strip reset         back to default colour, opacity + radius
      tint on|off         recolour the menu bar items while the strip is up
                          (experimental, private QuartzCore API)
      tint <hex>          tint colour, turns the tint on (default \(TINT_DEFAULT_COLOR))

    switches persist across logins (defaults domain \(defaultsSuite));
    the daemon re-reads them on start, so toggling restarts it instantly.

    install & uninstall: ./install.sh in the repo folder
    """)
    exit(1)
}
