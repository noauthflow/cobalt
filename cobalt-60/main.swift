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
// also: the menu bar strip + tint and the fullscreen corner filler. all
// settings live in ~/.config/cobalt-60.conf; `cobalt-60 help` for the CLI.


// MARK: - config (~/.config/cobalt-60.conf)

// the file is the whole truth: every feature and every knob it has is a key
// there, the daemon follows it live, and the CLI is only a client that reads
// and edits it. one schema below drives parsing, validation, defaults, the
// generated file and `cobalt-60 keys`. the format is a TOML subset (tables,
// bare keys, "strings", numbers, true/false), so editors highlight it.

// a plain file directly in ~/.config, like cobalt.conf and the other tools'
let configDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config")
let configURL = configDir.appendingPathComponent("cobalt-60.conf")
let configDisplayPath = "~/.config/cobalt-60.conf"

enum Kind {
    case bool, number(ClosedRange<Double>), hex, hexOrNone, choice([String]), theme
    var describe: String {
        switch self {
        case .bool: return "true|false"
        case .number(let r): return "\(fmtNum(r.lowerBound))-\(fmtNum(r.upperBound))"
        case .hex: return "hex colour"
        case .hexOrNone: return "hex colour|none"
        case .choice(let c): return c.joined(separator: "|")
        case .theme: return "theme name"
        }
    }
    var quoted: Bool {
        switch self { case .bool, .number: return false; default: return true }
    }
}

struct Setting { let key: String; let kind: Kind; let def: String; let doc: String }

let settings: [Setting] = [
    Setting(key: "theme", kind: .theme, def: "noir", doc: "active theme: the name of a [theme.<name>] table"),
    Setting(key: "wall.enabled", kind: .bool, def: "false", doc: "cursor barrier: the cursor can't move up into the menu bar"),
    Setting(key: "wall.margin", kind: .number(0...50), def: "5", doc: "how far below the menu bar the cursor is held, px"),
    Setting(key: "wall.override", kind: .choice(["shift", "option", "control", "command", "none"]), def: "shift", doc: "hold this key to let the cursor through"),
    Setting(key: "corners.enabled", kind: .bool, def: "true", doc: "patches over the rounded corners of fullscreen windows"),
    Setting(key: "corners.radius", kind: .number(0...40), def: "14", doc: "corner rounding the patches follow, px"),
    Setting(key: "corners.color", kind: .hex, def: "000000", doc: "patch colour"),
    Setting(key: "strip.enabled", kind: .bool, def: "true", doc: "band behind the menu bar while app windows are open"),
    Setting(key: "strip.radius", kind: .number(0...40), def: "16", doc: "window corner radius the strip's corner wedges follow, px"),
    Setting(key: "strip.max_gap", kind: .number(0...40), def: "12", doc: "how far below the menu bar a window's top may sit and still be joined, px"),
    Setting(key: "tint.enabled", kind: .bool, def: "false", doc: "recolour menu bar items with the theme's tint (experimental, private API)"),
]
// fields of every [theme.<name>] table
let themeFields: [Setting] = [
    Setting(key: "strip", kind: .hex, def: "000000", doc: "strip colour"),
    Setting(key: "opacity", kind: .number(0...1), def: "1", doc: "strip opacity"),
    Setting(key: "tint", kind: .hexOrNone, def: "none", doc: "menu bar item colour, or none"),
]
// (name, strip, opacity, tint)
let builtinThemes: [(String, String, String, String)] = [
    ("noir",     "000000", "1",    "none"),
    ("lavender", "17131f", "1",    "c7b8e8"),
    ("ember",    "1a120c", "1",    "ffb27a"),
    ("ocean",    "0e141d", "1",    "9fcfff"),
    ("mint",     "0d1714", "1",    "a6e3c4"),
    ("rose",     "1b1217", "1",    "f2b8cb"),
    ("glass",    "000000", "0.35", "none"),
]

func fmtNum(_ d: Double) -> String {
    d == d.rounded() && abs(d) < 1e9 ? String(Int(d)) : String(d)
}

// schema entry for a dotted key, including theme.<name>.<field>
func lookup(_ key: String) -> Setting? {
    if let s = settings.first(where: { $0.key == key }) { return s }
    let parts = key.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
    if parts.count == 3, parts[0] == "theme", !parts[1].isEmpty,
       let f = themeFields.first(where: { $0.key == parts[2] }) {
        return Setting(key: key, kind: f.kind, def: f.def, doc: f.doc)
    }
    return nil
}

func normHex(_ s: String) -> String? {
    let h = (s.hasPrefix("#") ? String(s.dropFirst()) : s).lowercased()
    return parseHex(h) != nil ? h : nil
}

// raw value → normalized string, or nil if it doesn't fit the kind
func validate(_ raw: String, quoted: Bool, _ kind: Kind, themes: [String]) -> String? {
    switch kind {
    case .bool:
        guard !quoted else { return nil }
        return raw == "true" || raw == "false" ? raw : nil
    case .number(let r):
        guard !quoted, let d = Double(raw), r.contains(d) else { return nil }
        return fmtNum(d)
    case .hex:
        return normHex(raw)
    case .hexOrNone:
        return raw.lowercased() == "none" ? "none" : normHex(raw)
    case .choice(let c):
        return c.contains(raw.lowercased()) ? raw.lowercased() : nil
    case .theme:
        return themes.contains(raw.lowercased()) ? raw.lowercased() : nil
    }
}

func formatValue(_ v: String, _ kind: Kind) -> String { kind.quoted ? "\"\(v)\"" : v }

// MARK: toml subset

struct TomlValue { let raw: String; let quoted: Bool; let line: Int }
struct Parsed { var values: [String: TomlValue] = [:]; var themes: [String] = []; var errors: [String] = [] }

func stripComment(_ s: String) -> String {
    var inQuote = false
    for i in s.indices {
        if s[i] == "\"" { inQuote.toggle() }
        if s[i] == "#", !inQuote { return String(s[..<i]) }
    }
    return s
}

func tableName(_ line: String) -> String? {
    let t = stripComment(line).trimmingCharacters(in: .whitespaces)
    guard t.hasPrefix("["), t.hasSuffix("]"), !t.hasPrefix("[[") else { return nil }
    return t.dropFirst().dropLast().trimmingCharacters(in: .whitespaces).lowercased()
}

func parseToml(_ text: String) -> Parsed {
    var p = Parsed()
    var table = ""
    for (n, rawLine) in text.components(separatedBy: "\n").enumerated() {
        let line = stripComment(rawLine).trimmingCharacters(in: .whitespaces)
        if line.isEmpty { continue }
        if line.hasPrefix("[") {
            guard let t = tableName(line) else { p.errors.append("line \(n + 1): bad table header \(line)"); continue }
            table = t
            if t.hasPrefix("theme.") {
                let name = String(t.dropFirst(6))
                if !p.themes.contains(name) { p.themes.append(name) }
            }
            continue
        }
        guard let eq = line.firstIndex(of: "=") else { p.errors.append("line \(n + 1): expected key = value"); continue }
        let key = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
        var val = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        var quoted = false
        if val.count >= 2, val.hasPrefix("\""), val.hasSuffix("\"") { val = String(val.dropFirst().dropLast()); quoted = true }
        p.values[table.isEmpty ? key : "\(table).\(key)"] = TomlValue(raw: val, quoted: quoted, line: n + 1)
    }
    return p
}

// MARK: effective settings

var wallOn = false
var wallMargin: CGFloat = 5
var wallOverride = "shift"
var wallOverrideFlag: CGEventFlags? = .maskShift
var cornersOn = true
var cornerRadius: CGFloat = 14
var cornerColorHex = "000000"
var stripOn = true
var stripRadius = 16.0
var stripMaxGap: CGFloat = 12
var tintOn = false
var themeName = "noir"
var stripColorHex = "000000"
var stripOpacity = 1.0
var tintColorHex: String? = nil // nil = the active theme has no tint
var tintActive: Bool { tintOn && tintColorHex != nil }

var parsed = Parsed()
var isDaemon = false
var configWarnings: [String] = []
var configThemes: [String] { parsed.themes }

// effective value of a key: the file's if valid, else the default.
// invalid values are collected as warnings, never fatal.
func effective(_ key: String, warn: inout [String]) -> String {
    guard let s = lookup(key) else { return "" }
    guard let v = parsed.values[key] else { return s.def }
    if let ok = validate(v.raw, quoted: v.quoted, s.kind, themes: parsed.themes) { return ok }
    let shown = v.quoted ? "\"\(v.raw)\"" : v.raw
    warn.append("line \(v.line): \(key) = \(shown): expected \(s.kind.describe)\(s.kind.quoted ? " (quoted)" : ""), using \(s.def)")
    return s.def
}

func applyConfigText(_ text: String) {
    parsed = parseToml(text)
    var warn = parsed.errors
    for (k, v) in parsed.values.sorted(by: { $0.value.line < $1.value.line }) where lookup(k) == nil {
        warn.append("line \(v.line): unknown key \(k)")
    }
    func get(_ k: String) -> String { effective(k, warn: &warn) }

    wallOn = get("wall.enabled") == "true"
    wallMargin = CGFloat(Double(get("wall.margin")) ?? 5)
    wallOverride = get("wall.override")
    wallOverrideFlag = ["shift": .maskShift, "option": .maskAlternate, "control": .maskControl, "command": .maskCommand][wallOverride]
    cornersOn = get("corners.enabled") == "true"
    cornerRadius = CGFloat(Double(get("corners.radius")) ?? 14)
    cornerColorHex = get("corners.color")
    stripOn = get("strip.enabled") == "true"
    stripRadius = Double(get("strip.radius")) ?? 16
    stripMaxGap = CGFloat(Double(get("strip.max_gap")) ?? 12)
    tintOn = get("tint.enabled") == "true"

    themeName = get("theme")
    if !parsed.themes.contains(themeName), let first = parsed.themes.first {
        if parsed.values["theme"] == nil { warn.append("no theme set and no [theme.\(themeName)] table, using \(first)") }
        themeName = first
    }
    stripColorHex = get("theme.\(themeName).strip")
    stripOpacity = Double(get("theme.\(themeName).opacity")) ?? 1
    let tint = get("theme.\(themeName).tint")
    tintColorHex = tint == "none" ? nil : tint
    configWarnings = warn
}

// MARK: file generation + migration

func generateConfig(_ v: [String: String], themes: [(String, String, String, String)]) -> String {
    func line(_ key: String) -> String {
        let s = lookup(key)!
        return "\(key.split(separator: ".").last!) = \(formatValue(v[key] ?? s.def, s.kind))"
    }
    var out = "theme = \"\(v["theme"] ?? "noir")\"\n"
    var table = ""
    for s in settings where s.key != "theme" {
        let t = String(s.key.split(separator: ".").first!)
        if t != table { out += "\n[\(t)]\n"; table = t }
        out += line(s.key) + "\n"
    }
    for (n, strip, opacity, tint) in themes {
        out += "\n[theme.\(n)]\nstrip = \"\(strip)\"\nopacity = \(opacity)\ntint = \"\(tint)\"\n"
    }
    return out
}

// the previous (ini-style) format had a [features] table of on/off switches;
// rewrite such a file in the current format, keeping every value and theme
func migrateIfNeeded(_ text: String) -> String? {
    let old = parseToml(text)
    guard old.values.keys.contains(where: { $0.hasPrefix("features.") }) else { return nil }
    func b(_ k: String, _ def: String) -> String {
        switch old.values[k]?.raw.lowercased() { case "on", "true", "yes", "1": return "true"
        case "off", "false", "no", "0": return "false"; default: return def }
    }
    var v: [String: String] = [
        "wall.enabled": b("features.wall", "false"),
        "corners.enabled": b("features.corners", "true"),
        "strip.enabled": b("features.strip", "true"),
        "tint.enabled": b("features.tint", "false"),
        "theme": old.values["theme"]?.raw.lowercased() ?? "custom",
    ]
    if let r = old.values["strip.radius"]?.raw, let d = Double(r) { v["strip.radius"] = fmtNum(d) }
    let themes = old.themes.map { n -> (String, String, String, String) in
        let t = { (f: String) in old.values["theme.\(n).\(f)"]?.raw ?? "" }
        let o = Double(t("opacity")).map(fmtNum) ?? "1"
        return (n, normHex(t("strip")) ?? "000000", o, t("tint").lowercased() == "none" ? "none" : (normHex(t("tint")) ?? "none"))
    }
    return generateConfig(v, themes: themes)
}

func readConfigText() -> String? {
    if !FileManager.default.fileExists(atPath: configURL.path) {
        try? FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        try? generateConfig([:], themes: builtinThemes).write(to: configURL, atomically: true, encoding: .utf8)
    }
    guard let text = try? String(contentsOf: configURL, encoding: .utf8) else { return nil }
    if let migrated = migrateIfNeeded(text) {
        try? FileManager.default.copyItem(at: configURL, to: configURL.appendingPathExtension("bak"))
        try? migrated.write(to: configURL, atomically: true, encoding: .utf8)
        return migrated
    }
    return text
}

func loadFeatures() {
    guard let text = readConfigText() else {
        configWarnings = ["can't read \(configDisplayPath), using defaults"]
        return
    }
    applyConfigText(text)
}

// MARK: file editing (the CLI's only way to change anything)

func splitKey(_ key: String) -> (table: String, key: String) {
    guard let dot = key.lastIndex(of: ".") else { return ("", key) }
    return (String(key[..<dot]), String(key[key.index(after: dot)...]))
}

// set one key in place: indentation and any trailing comment survive; a
// missing key joins its table, a missing table is appended
func setConfigValue(_ table: String, _ key: String, _ value: String) {
    var lines = (readConfigText() ?? "").components(separatedBy: "\n")
    var cur = ""
    var lastInTable: Int? = nil
    for (i, raw) in lines.enumerated() {
        if let t = tableName(raw) { cur = t; if t == table { lastInTable = i }; continue }
        guard cur == table else { continue }
        let body = stripComment(raw)
        if !body.trimmingCharacters(in: .whitespaces).isEmpty { lastInTable = i }
        guard let eq = body.firstIndex(of: "="),
              body[..<eq].trimmingCharacters(in: .whitespaces).lowercased() == key else { continue }
        let comment = String(raw.dropFirst(body.count))
        lines[i] = String(raw[...eq]) + " " + value + (comment.isEmpty ? "" : "  " + comment.trimmingCharacters(in: .whitespaces))
        return writeConfig(lines)
    }
    let entry = "\(key) = \(value)"
    if table.isEmpty {
        let firstHeader = lines.firstIndex { tableName($0) != nil } ?? lines.count
        lines.insert(contentsOf: [entry, ""], at: firstHeader)
    } else if let last = lastInTable {
        lines.insert(entry, at: last + 1)
    } else {
        while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
        lines += ["", "[\(table)]", entry]
    }
    writeConfig(lines)
}

// remove one key, or a whole table when key is nil. returns whether it existed
@discardableResult
func removeConfigValue(_ table: String, _ key: String?) -> Bool {
    var lines = (readConfigText() ?? "").components(separatedBy: "\n")
    var cur = ""
    var drop: [Int] = []
    for (i, raw) in lines.enumerated() {
        if let t = tableName(raw) {
            cur = t
            if key == nil, t == table { drop.append(i) }
            continue
        }
        guard cur == table else { continue }
        if key == nil { drop.append(i); continue }
        let body = stripComment(raw)
        if let eq = body.firstIndex(of: "="), body[..<eq].trimmingCharacters(in: .whitespaces).lowercased() == key { drop.append(i) }
    }
    guard !drop.isEmpty else { return false }
    for i in drop.reversed() { lines.remove(at: i) }
    var cleaned: [String] = []
    for l in lines where !(l.trimmingCharacters(in: .whitespaces).isEmpty && cleaned.last?.trimmingCharacters(in: .whitespaces).isEmpty == true) {
        cleaned.append(l)
    }
    writeConfig(cleaned)
    return true
}

func writeConfig(_ lines: [String]) {
    var out = lines.joined(separator: "\n")
    while out.hasPrefix("\n") { out.removeFirst() }
    if !out.hasSuffix("\n") { out += "\n" }
    do { try out.write(to: configURL, atomically: true, encoding: .utf8) }
    catch { print("couldn't write \(configDisplayPath): \(error.localizedDescription)"); exit(1) }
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
    if isDaemon { FileHandle.standardError.write("recompute: screens=\(NSScreen.screens.count) wallActive=\(wallActive)\n".data(using: .utf8)!) }
    guard let mainScreen = NSScreen.screens.first(where: { $0.frame.origin.y == 0 }) ?? NSScreen.main else { return }
    let screenHeight = mainScreen.frame.height
    // bottom edge of the menu bar, as distance from the top of the screen
    minYFromTop = screenHeight - mainScreen.visibleFrame.maxY + wallMargin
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
                let held = wallOverrideFlag.map { CGEventSource.flagsState(.hidSystemState).contains($0) } ?? false
                if held || aboveWall {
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
// CORNER_OVERLAP to 1 or 2. (radius + colour: [corners] in the config)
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
        let r = cornerRadius
        let d = r - CORNER_OVERLAP
        let w = bounds.width, h = bounds.height
        guard let ctx = NSGraphicsContext.current else { return }

        // 1. black over the whole patch…
        let (cr, cg, cb) = parseHex(cornerColorHex) ?? (0, 0, 0)
        NSColor(srgbRed: cr, green: cg, blue: cb, alpha: 1).setFill()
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
    let s = cornerRadius + CORNER_OVERLAP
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
            w.collectionBehavior = [.canJoinAllSpaces, .transient, .fullScreenAuxiliary]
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
    let (r, g, b) = parseHex(tintColorHex ?? "ffffff") ?? (1, 1, 1)
    return CGColor(srgbRed: r, green: g, blue: b, alpha: 1)
}

func makeTintLayer() -> CALayer? {
    guard let backdropClass = NSClassFromString("CABackdropLayer") as? CALayer.Type,
          NSClassFromString("CAFilter") is NSObject.Type else {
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
    guard let filter = makeTintFilter() else { return nil }
    layer.filters = [filter]
    return layer
}

// the colour-multiply filter, current tint colour baked in
func makeTintFilter() -> NSObject? {
    let make = NSSelectorFromString("filterWithType:")
    guard let filterClass = NSClassFromString("CAFilter") as? NSObject.Type,
          filterClass.responds(to: make),
          let filter = filterClass.perform(make, with: "multiplyColor")?.takeUnretainedValue() as? NSObject else {
        FileHandle.standardError.write("tint: CAFilter multiplyColor unavailable — tint disabled\n".data(using: .utf8)!)
        return nil
    }
    filter.setValue(tintCGColor(), forKey: "inputColor")
    return filter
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
        let fullH = h + stripMaxGap + CGFloat(stripRadius)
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
        // .transient, not .stationary: macOS hides it during Mission Control /
        // Exposé (swipe up) and brings it back after. same for the tint + corners
        w.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenAuxiliary]
        w.alphaValue = 0
        w.contentView = StripView(barH: h, frame: NSRect(origin: .zero, size: rect.size))
        let display = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0
        stripWindows.append((w, display))

        if tintActive, let backdrop = makeTintLayer() {
            let bar = NSRect(x: f.minX, y: f.maxY - h, width: f.width, height: h)
            let t = StripWindow(contentRect: bar, styleMask: [.borderless], backing: .buffered, defer: false)
            t.backgroundColor = .clear
            t.isOpaque = false
            t.hasShadow = false
            t.ignoresMouseEvents = true
            // level 26: above the menu bar (24) and its status items (25),
            // far below pop-up menus (101)
            t.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
            t.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenAuxiliary]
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
            guard gap >= -2, gap <= stripMaxGap,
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

// MARK: - live config reload

var configWatch: DispatchSourceFileSystemObject?
var configReload: DispatchWorkItem?
var lastConfigText = ""

func logConfig(_ what: String) {
    var msg = "config: \(what) (theme \(themeName))\n"
    for w in configWarnings { msg += "config warning: \(w)\n" }
    FileHandle.standardError.write(msg.data(using: .utf8)!)
}

// watch the directory, not the file: editors (and the CLI) save by writing
// a temp file and renaming it over, which swaps the file's inode. other
// files changing in ~/.config also fire this; the reload is a no-op unless
// cobalt-60.conf's text actually changed
func watchConfig() {
    let fd = open(configDir.path, O_EVTONLY)
    guard fd >= 0 else { return }
    let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete, .extend, .attrib], queue: .main)
    src.setEventHandler { scheduleConfigReload() }
    src.setCancelHandler { close(fd) }
    src.resume()
    configWatch = src
}

func scheduleConfigReload() {
    configReload?.cancel()
    let item = DispatchWorkItem { reloadConfigIfChanged() }
    configReload = item
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: item)
}

// in-place saves (no rename) don't touch the directory, so also poll
func startConfigPoll() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
        reloadConfigIfChanged()
        startConfigPoll()
    }
}

// bring every overlay in line with the file. geometry changes rebuild the
// affected windows; colour changes restyle them in place, no flicker
func reloadConfigIfChanged() {
    guard let text = readConfigText(), text != lastConfigText else { return }
    lastConfigText = text
    let before = (tint: tintActive, sRadius: stripRadius, sGap: stripMaxGap, cRadius: cornerRadius, cColor: cornerColorHex)
    applyConfigText(text)
    logConfig("reloaded")
    recomputeMinY() // wall.enabled + wall.margin; wall.override is read live by the tap

    if cornersOn {
        if cornerWindows.isEmpty || before.cRadius != cornerRadius {
            makeCornerFillers()
        } else if before.cColor != cornerColorHex {
            for (w, _, _) in cornerWindows { w.contentView?.needsDisplay = true }
        }
    } else if !cornerWindows.isEmpty {
        setCorners([:], force: true)
    }

    if stripOn {
        if stripWindows.isEmpty || before.tint != tintActive || before.sRadius != stripRadius || before.sGap != stripMaxGap {
            makeStrips()
        } else {
            restyleStrips()
        }
    } else if !stripWindows.isEmpty {
        setStrips([], force: true)
    }
    scheduleOverlayUpdate()
}

func restyleStrips() {
    for (w, _) in stripWindows { w.contentView?.needsDisplay = true }
    for t in tintWindows.values {
        if let layer = t.contentView?.layer, let f = makeTintFilter() { layer.filters = [f] }
    }
}

// MARK: - daemon

func runDaemon() -> Never {
    isDaemon = true
    loadFeatures()
    lastConfigText = (try? String(contentsOf: configURL, encoding: .utf8)) ?? ""
    logConfig("loaded \(configDisplayPath)")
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
    // always running (each gates itself on its switch) so features can be
    // turned on from the config file without a restart
    startOverlayHeartbeat()
    startEarTimer()
    watchConfig()
    startConfigPoll()

    // overlay updates are driven by workspace events (space change, app
    // activate/launch/quit/hide — entering/exiting fullscreen always fires one
    // of these). a window closed inside the active app fires none; the
    // strip's 0.5s timer and the 2s heartbeat pick that up.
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

// MARK: - CLI: a client of the config file
//
// nothing here holds state. every command reads the file, and the only
// commands that change anything (set / unset / theme / edit) write it; the
// daemon notices the save. on / off / reset only control the launchd agent.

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

let useColour = isatty(STDOUT_FILENO) != 0
func dim(_ s: String) -> String { useColour ? "\u{1B}[2m\(s)\u{1B}[0m" : s }
func swatch(_ hex: String?) -> String {
    guard useColour else { return "" }
    guard let hex, let (r, g, b) = parseHex(hex) else { return "  " }
    return "\u{1B}[38;2;\(Int(r * 255));\(Int(g * 255));\(Int(b * 255))m██\u{1B}[0m"
}

func fail(_ msg: String) -> Never { print(msg); exit(1) }

// after a write: re-read, echo the warnings it produced, say if it's live
func afterWrite() {
    loadFeatures()
    for w in configWarnings { print("  warning: \(w)") }
    if !daemonRunning() { print(dim("  daemon not running: applies at next start (cobalt-60 on)")) }
}

func shownLine(_ table: String, _ key: String, _ value: String) -> String {
    "\(configDisplayPath): \(table.isEmpty ? "" : "[\(table)] ")\(key) = \(value)"
}

func cmdSet(_ key: String, _ input: String) {
    let key = key.lowercased()
    guard let s = lookup(key) else {
        fail(key.hasPrefix("theme.") && key.split(separator: ".").count == 3
            ? "themes have \(themeFields.map(\.key).joined(separator: ", ")). (cobalt-60 keys)"
            : "unknown key \(key). `cobalt-60 keys` lists them")
    }
    // the CLI is lenient about quoting: the kind decides how it's written
    guard let v = validate(input, quoted: false, s.kind, themes: configThemes) else {
        if case .theme = s.kind { fail("no theme \(input). themes: \(configThemes.joined(separator: ", "))") }
        fail("\(key) takes \(s.kind.describe), not \(input)")
    }
    let (t, k) = splitKey(key)
    let formatted = formatValue(v, s.kind)
    setConfigValue(t, k, formatted)
    print(shownLine(t, k, formatted))
    afterWrite()
}

func cmdUnset(_ key: String) {
    let key = key.lowercased()
    let parts = key.split(separator: ".")
    if parts.count == 2, parts[0] == "theme" {
        guard String(parts[1]) != themeName else { fail("\(parts[1]) is the active theme; switch first (cobalt-60 theme <name>)") }
        guard removeConfigValue(key, nil) else { fail("no [\(key)] table") }
        print("\(configDisplayPath): removed [\(key)]")
    } else {
        guard let s = lookup(key) else { fail("unknown key \(key). `cobalt-60 keys` lists them") }
        let (t, k) = splitKey(key)
        guard removeConfigValue(t, k) else { fail("\(key) isn't set in the file (already the default, \(s.def))") }
        print("\(configDisplayPath): removed \(t.isEmpty ? "" : "[\(t)] ")\(k) (default: \(s.def))")
    }
    afterWrite()
}

// every effective setting, marking which come from defaults
func cmdGet(_ key: String?) {
    var w: [String] = []
    if let key = key?.lowercased() {
        guard lookup(key) != nil else { fail("unknown key \(key). `cobalt-60 keys` lists them") }
        print(effective(key, warn: &w))
        return
    }
    let keys = settings.map(\.key) + themeFields.map { "theme.\(themeName).\($0.key)" }
    let width = keys.map(\.count).max() ?? 0
    for k in keys {
        let v = effective(k, warn: &w)
        let isHex: Bool = { if case .hex = lookup(k)!.kind { return true }; return k.hasSuffix(".tint") }()
        print("\(k.padding(toLength: width, withPad: " ", startingAt: 0))  \(isHex && useColour ? swatch(v == "none" ? nil : v) + " " : "")\(v)\(parsed.values[k] == nil ? dim("  (default)") : "")")
    }
}

func cmdKeys() {
    let rows = settings.map { ($0.key, $0.kind.describe, $0.def, $0.doc) }
        + themeFields.map { ("theme.<name>.\($0.key)", $0.kind.describe, $0.def, $0.doc) }
    let w0 = rows.map(\.0.count).max()!, w1 = rows.map(\.1.count).max()!, w2 = max(7, rows.map(\.2.count).max()!)
    print(dim("\("key".padding(toLength: w0, withPad: " ", startingAt: 0))  \("type".padding(toLength: w1, withPad: " ", startingAt: 0))  \("default".padding(toLength: w2, withPad: " ", startingAt: 0))  meaning"))
    for (k, t, d, doc) in rows {
        print("\(k.padding(toLength: w0, withPad: " ", startingAt: 0))  \(t.padding(toLength: w1, withPad: " ", startingAt: 0))  \(d.padding(toLength: w2, withPad: " ", startingAt: 0))  \(doc)")
    }
    print(dim("\nin the file: `key = value` under its [table], e.g. [strip] radius = 18. colours and names are quoted."))
}

func cmdCheck() -> Never {
    if configWarnings.isEmpty { print("\(configDisplayPath): ok"); exit(0) }
    print("\(configDisplayPath): \(configWarnings.count) problem\(configWarnings.count == 1 ? "" : "s")")
    for w in configWarnings { print("  \(w)") }
    exit(1)
}

func cmdEdit() -> Never {
    // hand the terminal to $EDITOR (may carry args, e.g. "code -w")
    let argv = ["sh", "-c", "${VISUAL:-${EDITOR:-vi}} \"$0\"", configURL.path]
    var cargs = argv.map { strdup($0) } + [nil]
    execv("/bin/sh", &cargs)
    fail("couldn't start an editor; the file is \(configURL.path)")
}

func themeLine(_ n: String) -> String {
    var w: [String] = []
    let strip = effective("theme.\(n).strip", warn: &w)
    let tint = effective("theme.\(n).tint", warn: &w)
    let opacity = effective("theme.\(n).opacity", warn: &w)
    let mark = n == themeName ? "*" : " "
    return "\(mark) \(n.padding(toLength: max(10, n.count), withPad: " ", startingAt: 0))  \(swatch(strip)) strip \(strip)  \(swatch(tint == "none" ? nil : tint)) tint \(tint.padding(toLength: 6, withPad: " ", startingAt: 0))  opacity \(opacity)"
}

func cmdThemes() {
    for n in configThemes { print(themeLine(n)) }
    if !tintOn { print(dim("\ntint.enabled is false, so theme tints aren't applied")) }
}

func cmdThemeSave(_ raw: String) {
    let n = raw.lowercased()
    guard !n.isEmpty, n.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { fail("theme names: letters, digits, - and _") }
    let table = "theme.\(n)"
    setConfigValue(table, "strip", "\"\(stripColorHex)\"")
    setConfigValue(table, "opacity", fmtNum(stripOpacity))
    setConfigValue(table, "tint", "\"\(tintColorHex ?? "none")\"")
    setConfigValue("", "theme", "\"\(n)\"")
    print("\(configDisplayPath): [\(table)] copied from \(themeName), theme = \"\(n)\"")
    afterWrite()
}

func cmdOn() {
    guard FileManager.default.fileExists(atPath: plistPath) else { fail("not installed — run install.sh first") }
    if !agentLoaded() { sh("launchctl bootstrap \(gui) '\(plistPath)'") }
    sh("launchctl kickstart -k \(gui)/\(label)")
    print(daemonRunning() ? "agent is up, following \(configDisplayPath)"
        : "starting… if it won't stay up, check \(errLog) (usually a missing accessibility grant)")
}

func cmdOff() {
    guard agentLoaded() || daemonRunning() else { print("already off"); exit(0) }
    sh("launchctl bootout \(gui)/\(label)")
    sh("pkill -x \(name) 2>/dev/null")
    print("agent is down (starts again at next login)")
}

func cmdReset() {
    guard agentLoaded() || daemonRunning() else { fail("not running — run cobalt-60 on") }
    sh("launchctl kickstart -k \(gui)/\(label)")
    print(daemonRunning() ? "restarted — every overlay rebuilt from \(configDisplayPath)"
        : "restarting… (check \(errLog) if it doesn't come back)")
}

func cmdStatus() {
    let installed = FileManager.default.fileExists(atPath: plistPath)
    let loaded = agentLoaded(), running = daemonRunning()
    print("agent    \(running ? "running" : loaded ? "down, launchd retrying (see \(errLog))" : installed ? "off (starts at next login)" : "not installed, run install.sh")")
    print("config   \(configDisplayPath)\(configWarnings.isEmpty ? "" : ", \(configWarnings.count) problem\(configWarnings.count == 1 ? "" : "s") (cobalt-60 check)")")
    print("theme    \(themeLine(themeName).dropFirst(2))")
    recomputeMinY()
    let screens = NSScreen.screens.count
    print("wall     \(!wallOn ? "off" : screens > 1 ? "on, standing down with \(screens) displays" : "on, cursor held \(fmtNum(Double(wallMargin)))px below the menu bar\(wallOverride == "none" ? "" : ", hold \(wallOverride) to pass")")")
    print("corners  \(cornersOn ? "on, \(running ? "\(fullscreenCornerMasks().count) fullscreen display(s) patched" : "idle")" : "off")")
    print("strip    \(stripOn ? "on, \(running ? "up on \(stripDisplaysWanted().count) of \(screens) display(s)" : "idle")" : "off")")
    print("tint     \(!tintOn ? "off" : tintColorHex == nil ? "on, but theme \(themeName) has tint \"none\"" : stripOn ? "on" : "on, inactive while the strip is off")")
}

let helpText = """
cobalt-60: menu bar strip + tint, fullscreen corner patches, cursor wall

everything is set in \(configDisplayPath). the daemon follows the file
live; these commands only read or edit it.

  get [key]             effective settings (or one), defaults marked
  set <key> <value>     write a key, e.g. set strip.radius 18
  unset <key>           remove a key (back to its default) or a theme table
  keys                  every key: type, default, meaning
  check                 validate the file
  edit                  open it in $EDITOR
  path                  print its path

  theme                 list themes (* = active)
  theme <name>          same as: set theme <name>
  theme save <name>     copy the active theme to a new one and switch to it

  status                agent + what each feature is doing right now
  on | off              start / stop the agent (it starts again at next login)
  reset                 restart the agent
"""

// MARK: - entry

let args = CommandLine.arguments
let cmd = args.count > 1 ? args[1] : "run"
func arg(_ i: Int, _ usage: String) -> String {
    guard args.count > i else { fail("usage: cobalt-60 \(usage)") }
    return args[i]
}
if cmd != "run" { loadFeatures() }
switch cmd {
case "run":                 runDaemon()
case "get":                 cmdGet(args.count > 2 ? args[2] : nil)
case "set":                 cmdSet(arg(2, "set <key> <value>"), arg(3, "set <key> <value>"))
case "unset":               cmdUnset(arg(2, "unset <key>"))
case "keys":                cmdKeys()
case "check":               cmdCheck()
case "edit":                cmdEdit()
case "path", "config":      print(configURL.path)
case "theme", "themes":
    if args.count <= 2 { cmdThemes() }
    else if args[2] == "save" { cmdThemeSave(arg(3, "theme save <name>")) }
    else { cmdSet("theme", args[2]) }
case "status":              cmdStatus()
case "on", "enable":        cmdOn()
case "off", "disable":      cmdOff()
case "reset":               cmdReset()
case "help", "-h", "--help": print(helpText)
default:
    print("unknown command \(cmd)\n\n\(helpText)")
    exit(1)
}
