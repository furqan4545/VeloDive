// Whole-screen scope (Settings.screenScope == .wholeScreen, the default): the AI's picture is the
// ENTIRE display the work is on (menu bar, Dock, desktop, every app's windows), minus only VeloDive's
// own windows (HUD, AI cursor, panels), and it can click anywhere it sees.
//
// Picture: the display that holds the target app's main window (no window: the pointer's display).
//   Screenshot.globalFrame = that display's frame in global points, so a 0-1000 grid point maps
//   anywhere on it. WindowCapture's plan becomes a "display plan" (WindowPlan.wholeDisplay): the
//   one-shot capture is CGWindowListCreateImageFromArray of every on-screen window except VeloDive's
//   (desktop picture included) over the display, ScreenCaptureKit's
//   SCContentFilter(display:excludingApplications:[VeloDive]) when that call is missing; the live
//   stream uses the same filter (LiveStream.swift); the visual settle compares whole-display frames
//   with the usual tolerance (a menu-bar clock or a caret is a few cells of 128 columns) and runs
//   the blank-page rule on the target app's window only.
// Clicks (Executor.wholeScreenClick): what is at the point SYSTEM-WIDE gets the click: the
//   front-to-back window list (owner pid and window) plus accessibility's system-wide hit test
//   (ScreenHit). Background: AXPress on a pressable element (the pointer never moves), else the
//   click posted to the owning app's window, else one real click with the pointer put back.
//   Foreground: a real click. An app window that is not active comes forward first.
//   The Dock is read from its own accessibility tree (DockHit.swift): a point on its edge maps to
//   the icon there, a point on it that is not an icon (or the bare desktop in its edge strip) is
//   refused, so there is never a blind real click on the Dock.
// Keys: a plain key goes to an open menu or system panel when one is up (OpenPanel.swift).
// Change detection after any action, anywhere on the display: ScreenChange.swift.
// Apps that are opened come to the front (they must be visible in the picture), whatever ActMode.
// .appWindow keeps the old behaviour: the target app's window (+ pop-ups) even behind others.

import AppKit
import ApplicationServices
import CoreGraphics
import VeloDiveShared

enum WholeScreen {
    /// Settings.screenScope is .wholeScreen (read on every call: a settings change applies at once).
    static var on: Bool { return Settings.shared.screenScope == .wholeScreen }

    /// Long edge (px) of the pictures the AI gets: Settings.visionImageSize, but at least 1280 on
    /// the whole screen (the Brain's WholeScreen.imageSize asks for the same), so the live stream's
    /// frames can serve every whole-screen picture instead of a one-shot capture each turn.
    static var pictureEdge: Int {
        let size = Settings.shared.visionImageSize
        return on ? max(size, 1280) : size
    }

    /// Window-server levels of the system's own bars.
    static let dockLevel = 20               // kCGDockWindowLevel
    static let menuBarLevels: Set<Int> = [24, 25]   // kCGMainMenuWindowLevel, kCGStatusWindowLevel

    /// Every on-screen window except VeloDive's, front to back, desktop picture and icons included,
    /// that touches `rect`: what the whole-display picture composites.
    static func pictureWindowIDs(in rect: CGRect) -> [CGWindowID] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return [] }
        var out: [CGWindowID] = []
        out.reserveCapacity(info.count)
        for w in info {
            guard (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value != RunningApps.ownPID,
                  let n = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value, n != 0 else { continue }
            if let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b),
               !r.isEmpty, !r.intersects(rect) { continue }       // on another display
            out.append(CGWindowID(n))
        }
        return out
    }
}

// MARK: - The display plan

extension ScreenCapture {
    /// The window that decides which display the picture shows: the run's remembered main window
    /// while it is on screen, else the app's front-most full-size normal window, else any window
    /// of the app. `useAX`: when the app's windows are on more than one display, accessibility
    /// says which is main (pickWindows); without it (cheap checks) the front-most one counts.
    static func displayAnchor(pid: pid_t, list: [WindowInfo], useAX: Bool) -> WindowInfo? {
        if let r = ControlRun.mainWindow(pid), let w = list.first(where: { $0.id == r && $0.pid == pid && $0.alpha > 0 }) { return w }
        let normal = list.filter { $0.pid == pid && $0.layer == 0 && $0.alpha > 0 && $0.bounds.width >= 200 && $0.bounds.height >= 120 }
        guard let front = normal.first else {
            return list.first { $0.pid == pid && $0.alpha > 0 && $0.layer >= 0 && $0.layer <= 8
                && $0.bounds.width >= 40 && $0.bounds.height >= 30 && !WindowList.isOverlay($0) }
        }
        guard useAX else { return front }
        let displays = Set(normal.map { Displays.displayID(containing: CGPoint(x: $0.bounds.midX, y: $0.bounds.midY)) })
        guard displays.count > 1, let (main, _) = pickWindows(pid: pid, list: list, ax: axWindows(pid)) else { return front }
        ControlRun.setMainWindow(pid, main.id)
        return main
    }

    /// The display the whole-screen picture shows for `pid` (no window: the pointer's display).
    static func pictureDisplay(pid: pid_t, list: [WindowInfo], useAX: Bool) -> (CGDirectDisplayID, WindowInfo?) {
        let anchor = displayAnchor(pid: pid, list: list, useAX: useAX)
        let p = anchor.map { CGPoint(x: $0.bounds.midX, y: $0.bounds.midY) } ?? Displays.pointerLocation()
        return (Displays.displayID(containing: p), anchor)
    }

    /// Whole screen: the entire display that holds the app's main window. `target` is that window
    /// (or a stand-in with id 0 when the app has none there), so titles and the blank-page rule
    /// still look at the app itself.
    static func displayPlan(pid: pid_t, maxLongEdge: Int, list: [WindowInfo]) -> WindowPlan {
        let (id, anchor) = pictureDisplay(pid: pid, list: list, useAX: true)
        let rect = CGDisplayBounds(id).integral
        let scale = Displays.scale(of: id)
        let (w, h) = outputSize(rect, scale: scale, maxLongEdge: maxLongEdge)
        let target = anchor.flatMap { a -> WindowInfo? in
            Displays.displayID(containing: CGPoint(x: a.bounds.midX, y: a.bounds.midY)) == id ? a : nil
        } ?? WindowInfo(id: 0, pid: pid, layer: 0, bounds: rect, alpha: 1)
        return WindowPlan(target: target, windows: [target], rect: rect, width: w, height: h, display: id,
                          nominal: CGFloat(w) <= rect.width + 0.5, wholeDisplay: true)
    }

    /// The page rule's "blank content area", on the app's own window when the picture is the whole display.
    static func looksBlank(_ grid: LumaGrid, _ plan: WindowPlan) -> Bool {
        guard plan.wholeDisplay else { return grid.looksBlank }
        guard let u = plan.focusUnit, let sub = grid.cropped(to: u) else { return false }
        return sub.looksBlank
    }
}

extension ScreenCapture.WindowPlan {
    /// Whole display: the app's main window as a unit rect of the picture (origin top-left).
    var focusUnit: CGRect? {
        guard wholeDisplay, target.id != 0, rect.width > 0, rect.height > 0 else { return nil }
        let r = target.bounds.intersection(rect)
        guard !r.isNull, r.width >= 40, r.height >= 30 else { return nil }
        return CGRect(x: (r.minX - rect.minX) / rect.width, y: (r.minY - rect.minY) / rect.height,
                      width: r.width / rect.width, height: r.height / rect.height)
    }

    /// The app's own window title can be read (not a stand-in).
    var hasTargetWindow: Bool { return target.id != 0 }
}

extension LumaGrid {
    init(cols: Int, rows: Int, px: [UInt8]) {
        self.cols = cols; self.rows = rows; self.px = px
    }

    /// The cells inside a unit rect (origin top-left); nil when that is under 8x4 cells.
    func cropped(to u: CGRect) -> LumaGrid? {
        let x0 = max(0, Int((u.minX * CGFloat(cols)).rounded(.down))), x1 = min(cols, Int((u.maxX * CGFloat(cols)).rounded(.up)))
        let y0 = max(0, Int((u.minY * CGFloat(rows)).rounded(.down))), y1 = min(rows, Int((u.maxY * CGFloat(rows)).rounded(.up)))
        guard x1 - x0 >= 8, y1 - y0 >= 4 else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity((x1 - x0) * (y1 - y0))
        for y in y0..<y1 { out.append(contentsOf: px[(y * cols + x0)..<(y * cols + x1)]) }
        return LumaGrid(cols: x1 - x0, rows: y1 - y0, px: out)
    }
}

// MARK: - What is at a point, system-wide

/// What a real click at a point would hit, whichever app owns it: the top-most window there
/// (front to back, skipping VeloDive's own windows and click-through overlays) and the accessibility
/// element there (system-wide hit test; when that answers with one of VeloDive's own windows, the
/// window owner's app is asked instead). A few ms; AX calls are capped at 0.25 s each.
struct ScreenHit {
    let point: CGPoint
    let window: WindowInfo?
    let element: AXUIElement?
    let elementPID: pid_t?
    let role: String
    let subrole: String
    let label: String
    /// The element or a near ancestor takes AXPress (or AXShowMenu for a right-click).
    let pressable: Bool
    let pressName: String
    /// Where a click should go when that is not the point itself: the middle of the Dock icon a
    /// point on the Dock's edge (or the strip below it) maps to (DockHit.swift).
    var clickPoint: CGPoint? = nil
    /// Nothing may be clicked there, in plain words: a point on the Dock that is not on an icon,
    /// or the empty desktop in the Dock's strip along the screen edge (aimed at the Dock, missed).
    var refusal: String? = nil

    /// The app that owns what is there (accessibility's answer first: in the menu bar the window
    /// list only knows the window server's bar, accessibility knows the item's app).
    var pid: pid_t? { return elementPID ?? window?.pid }

    /// What is there is a Dock icon (AXPress opens it, for a double-click too).
    var isDockItem: Bool { return role == "AXDockItem" && elementPID != nil && elementPID == Dock.pid }

    /// " (685,1131 is on the Dock's edge by that icon)" when the point was mapped to a Dock icon.
    var mappedNote: String {
        guard clickPoint != nil else { return "" }
        return " (\(Int(point.x)),\(Int(point.y)) is on the Dock's edge by that icon)"
    }

    /// A normal window of a regular app: a click can be posted to it, and it may come forward.
    var appWindow: WindowInfo? {
        guard let w = window, w.layer == 0, RunningApps.app(w.pid)?.activationPolicy == .regular else { return nil }
        return w
    }

    /// Where it is, in plain words: "the Dock", "the menu bar", "Safari's window", "the desktop".
    var area: String {
        let bundle = pid.flatMap { RunningApps.app($0)?.bundleIdentifier }
        if bundle == "com.apple.dock" || window?.layer == WholeScreen.dockLevel { return "the Dock" }
        if let w = window {
            if WholeScreen.menuBarLevels.contains(w.layer) { return "the menu bar" }
            let owner = RunningApps.name(of: w.pid)
            return w.layer == 0 ? "\(owner)'s window" : "a \(owner) panel"
        }
        guard let p = pid, bundle != "com.apple.finder" else { return "the desktop" }
        return RunningApps.name(of: p)
    }

    /// "dockitem “Safari” in the Dock", "menubaritem “Clock” in the menu bar (Control Center)".
    var place: String {
        let what = pressable ? pressName : (label.isEmpty ? AXRoles.short(role: role, subrole: subrole)
                                            : "\(AXRoles.short(role: role, subrole: subrole)) \(Executor.quoted(label))")
        let owner = pid.map { RunningApps.name(of: $0) } ?? ""
        let base = role.isEmpty ? area : "\(what) in \(area)"
        return (area == "the menu bar" || area == "the Dock") && !owner.isEmpty && !base.contains(owner) ? "\(base) (\(owner))" : base
    }

    static func at(_ p: CGPoint, list: [WindowInfo]? = nil) -> ScreenHit {
        let windows = list ?? WindowList.read()
        var top = WindowList.topWindow(at: p, in: windows)
        var el: AXUIElement? = nil
        var elPID: pid_t? = nil
        if AXIsProcessTrusted() {
            el = AX.element(atGlobal: p)
            elPID = el.map { AX.pid($0) }
            if el == nil || elPID == RunningApps.ownPID || elPID == 0, let w = top {
                el = AX.element(atGlobal: p, inApp: AX.app(w.pid))
                elPID = el.map { AX.pid($0) }
            }
            if elPID == RunningApps.ownPID { el = nil; elPID = nil }
        }
        var d = describe(el)
        // The Dock: not in the window list, and accessibility answers nothing below its icons,
        // yet a real click there opens an icon (DockHit.swift). A menu or panel above the Dock's
        // level gets the click instead.
        var clickPoint: CGPoint? = nil
        var refusal: String? = nil
        if top.map({ $0.layer <= WholeScreen.dockLevel }) ?? true, ScreenHit.nearDockEdge(p), let layout = Dock.layout() {
            let at = "\(Int(p.x)),\(Int(p.y))"
            let owner = elPID.flatMap { RunningApps.app($0)?.bundleIdentifier }
            // Nothing there but the desktop picture (Finder's desktop background, or no element).
            let blank = top == nil && (el == nil || (owner == "com.apple.finder" && (d.role == "AXGroup" || d.role == "AXScrollArea"))
                                       || (owner == "com.apple.dock" && d.role == "AXList"))
            if layout.area.contains(p) || (blank && layout.area.insetBy(dx: -Dock.slop, dy: -Dock.slop).contains(p)) {
                switch Dock.hit(at: p, layout: layout) {
                case let .item(e, _, _, frame, exact, _):
                    el = e
                    elPID = Dock.pid
                    d = describe(e)
                    top = nil       // the Dock is above normal windows: a window behind it never gets this click
                    if !exact { clickPoint = CGPoint(x: frame.midX, y: frame.midY) }
                case .gap(let what):
                    refusal = "\(at) is \(what), so nothing was clicked. Click the middle of the icon you want."
                    top = nil
                case .none:
                    break
                }
            } else if blank && layout.band.contains(p) {
                // Just past either end of the shelf (within one tile): the end icon (the Trash, Finder)
                // was meant. Farther out it is the empty desktop and nothing is clicked.
                let tile = layout.edge == .bottom ? layout.list.height : layout.list.width
                if case let .item(e, _, _, frame, _, _) = Dock.nearest(to: p, layout: layout, reach: tile) {
                    el = e
                    elPID = Dock.pid
                    d = describe(e)
                    top = nil
                    clickPoint = CGPoint(x: frame.midX, y: frame.midY)
                } else {
                    refusal = "\(at) is the empty desktop at the \(layout.edgeName) edge of the screen, beside the Dock, so nothing "
                        + "was clicked. To use the Dock, click the middle of one of its icons."
                }
            }
        }
        return ScreenHit(point: p, window: top, element: el, elementPID: elPID, role: d.role, subrole: d.sub, label: d.label,
                         pressable: d.pressable, pressName: d.pressName, clickPoint: clickPoint, refusal: refusal)
    }

    /// Role, subrole, label and press target of an element (one batched read plus the ancestor walk).
    private static func describe(_ el: AXUIElement?) -> (role: String, sub: String, label: String, pressable: Bool, pressName: String) {
        guard let e = el, let v = AX.batch(e, [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute]).values
        else { return ("", "", "", false, "") }
        let label = [AX.stringValue(v[2]), AX.stringValue(v[3])].compactMap { $0 }.first { !$0.isEmpty } ?? ""
        let press = pressTarget(e)
        return (AX.stringValue(v[0]) ?? "", AX.stringValue(v[1]) ?? "", label, press != nil, press?.1 ?? "")
    }

    /// Within 220 pt of a display's bottom, left or right edge: where a Dock can be (the largest
    /// tile is 128 pt plus the shelf), so other points never pay for the Dock's accessibility reads.
    static func nearDockEdge(_ p: CGPoint) -> Bool {
        let b = Displays.bounds(containing: p)
        return b.maxY - p.y <= 220 || p.x - b.minX <= 220 || b.maxX - p.x <= 220
    }

    /// The element or a near ancestor (4 levels, not past a window, web area or scroll area) that
    /// presses like a button, with its short name.
    static func pressTarget(_ e: AXUIElement) -> (AXUIElement, String)? {
        var node: AXUIElement? = e
        for _ in 0..<4 {
            guard let n = node, let v = AX.batch(n, [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute,
                                                       kAXDescriptionAttribute, kAXParentAttribute]).values else { return nil }
            let role = AX.stringValue(v[0]) ?? "", sub = AX.stringValue(v[1]) ?? ""
            if role == "AXWindow" || role == "AXApplication" || role == "AXWebArea" || role == "AXScrollArea" { return nil }
            if AXRoles.pressRoles.contains(role) || sub == "AXTabButton", AX.actions(n).contains(kAXPressAction) {
                let label = [AX.stringValue(v[2]), AX.stringValue(v[3])].compactMap { $0 }.first { !$0.isEmpty }
                let short = AXRoles.short(role: role, subrole: sub)
                return (n, label.map { "\(short) \(Executor.quoted($0))" } ?? short)
            }
            node = AX.asElement(v[4])
        }
        return nil
    }

    /// One line for logs and the test harness.
    var summary: String {
        func who(_ p: pid_t) -> String { let n = RunningApps.name(of: p); return n.hasPrefix("pid ") ? n : "\(n) (pid \(p))" }
        let w = window.map { "window #\($0.id) of \(who($0.pid)) level \($0.layer) "
            + "\(Int($0.bounds.minX)),\(Int($0.bounds.minY)) \(Int($0.bounds.width))x\(Int($0.bounds.height))" }
            ?? (isDockItem || role == "AXDockItem" ? "the Dock's area (its window is not listed)" : "no window (desktop)")
        let e = element == nil ? "no accessibility element"
            : "\(role)\(subrole.isEmpty ? "" : "/\(subrole)") \(label.isEmpty ? "(no label)" : Executor.quoted(label)) of "
              + "\(elementPID.map { who($0) } ?? "?")"
        let how = pressable ? "AXPress \(pressName)" : (appWindow != nil && !RunningApps.isChromiumFamily(appWindow!.pid)
                                                         ? "click posted to \(RunningApps.name(of: appWindow!.pid))'s window #\(appWindow!.id)"
                                                         : "real click (pointer put back)")
        if let why = refusal { return "at \(Int(point.x)),\(Int(point.y)): \(w); \(e); REFUSED: \(why)" }
        let mapped = clickPoint.map { "; mapped to the Dock icon's middle \(Int($0.x)),\(Int($0.y))" } ?? ""
        return "at \(Int(point.x)),\(Int(point.y)): \(w); \(e)\(mapped); place: \(place); background click would use: \(how)"
    }
}

// MARK: - Clicking anywhere on the screen

extension Executor {
    /// Whole screen: the point is clicked wherever it is, on whatever is there system-wide (any
    /// app's window, the menu bar and its extras, the Dock, the desktop).
    /// Background: AXPress on a pressable element (no pointer move) -> the click posted to the
    /// owning app's window -> one real click with the pointer put back. Foreground: a real click.
    /// A normal window of an app that is not active comes forward first for a real click (so it
    /// presses instead of only activating) and that app becomes the one worked in.
    /// The Dock (DockHit.swift): a point on its edge or the strip below its icons goes to the icon
    /// there (AXPress, also for a double-click; a real click goes to the icon's middle, never to
    /// the edge); a point on the Dock but not on an icon, or on the empty desktop in the Dock's
    /// strip along the screen edge, is refused: never a blind real click there.
    func wholeScreenClick(_ p: CGPoint, button: MouseButton, count: Int, _ s: Step) -> ActionResult {
        let list = WindowList.read()
        let hit = ScreenHit.at(p, list: list)
        if let why = PowerGuard.refusal(at: p, pid: hit.pid) { return ActionResult(ok: false, message: why) }
        if let why = hit.refusal {
            Log.info("whole-screen click refused: \(hit.summary)", "control")
            return ActionResult(ok: false, message: why)
        }
        // Where the click goes: the point, or the middle of the Dock icon it maps to.
        let aim = hit.clickPoint ?? p
        let at = "\(Int(aim.x)),\(Int(aim.y))"
        let what = count > 1 ? "Double-clicked" : (button == .right ? "Right-clicked" : "Clicked")
        let dockItem = hit.isDockItem
        let place = hit.place + hit.mappedNote
        let appWin = hit.appWindow
        let postable = appWin.map { !RunningApps.isChromiumFamily($0.pid) } ?? false
        // The app the click lands in, when it is a regular app's window: the one worked in next.
        let landed: pid_t? = appWin.flatMap { $0.pid != s.context.targetPID ? $0.pid : nil }
        Log.debug("whole-screen click \(hit.summary)", "control")
        if s.dryRun {
            let how = !s.background ? (dockItem ? "with the real pointer, on the icon's middle" : "with the real pointer")
                : ((count == 1 || dockItem) && hit.pressable) ? "through accessibility, the pointer stays put"
                : (button == .left && count <= 2 && !dockItem && appWin.map { BackgroundClick.usable(pid: $0.pid) } == true)
                    ? "without moving the pointer"
                : "with the real pointer, put back afterwards"
            let kind = count > 1 ? "double-click" : (button == .right ? "right-click" : "click")
            return ActionResult(ok: true, message: "Would \(kind) at \(at) on \(place) (\(how)).")
        }
        if s.background, button == .left, count == 2, !dockItem, let owner = hit.elementPID,
           let r = finderOpen(hit.element, pid: owner, s) { return r }
        indicate(aim, "click", s)

        if s.background {
            // 1. Accessibility on what is there: the pointer never moves. A Dock icon opens with
            //    one press, so a double-click on it is one press too.
            // Web pages get a real click: live, an accessibility press on a YouTube video link
            // did nothing (its JavaScript only reacts to real clicks), and the AI waited forever.
            let inBrowser = hit.elementPID.map { RunningApps.isBrowser($0) } ?? false
            if (count == 1 || dockItem) && !inBrowser, let el = hit.element, let owner = hit.elementPID,
               let r = axPress(el, at: aim, button: button, appName: RunningApps.name(of: owner)) {
                var out = r
                if out.ok {
                    out.message = "\(out.message.hasSuffix(".") ? String(out.message.dropLast()) : out.message) at \(at) "
                        + "(accessibility; the pointer stayed put)\(hit.mappedNote)."
                    if owner == appWin?.pid { out.newTargetPID = landed }
                }
                return out
            }
            // No plain "posted to the app's pid" step: live, Finder (and many AppKit apps) silently
            // ignored those clicks on file icons and list rows. The pointer-free click below
            // (BackgroundClick) is what they take; the real click stays the fallback.
            _ = postable
        }
        // 3. A real click (background: the pointer goes back where it was).
        let saved = Displays.pointerLocation()
        var broughtForward = false
        if let w = appWin, !RunningApps.isActive(w.pid) {
            // Whole screen: what the AI works in is in front. A click on a window of an inactive app
            // would only activate it in Chromium and Electron apps (no "first mouse").
            broughtForward = RunningApps.bringToFront(w.pid, cancelled: { s.cancelled })
            if broughtForward { usleep(60_000) }
            if s.cancelled { return ActionResult(ok: false, message: "Stopped.") }
            // Its window must still be the one at the point (activation can reorder windows).
            if broughtForward, let top = WindowList.topWindow(at: p, in: WindowList.read()), top.pid != w.pid,
               let ax = WindowRaise.axWindow(pid: w.pid, for: w) {
                WindowRaise.raise(ax)
                _ = WindowRaise.waitOnTop(pid: w.pid, at: p, seconds: 0.3, cancelled: { s.cancelled })
            }
        }
        let forwardNote = broughtForward ? " (brought \(RunningApps.name(of: appWin!.pid)) to the front first)" : ""
        // 2b. Background mode: a pointer-free click into that window (BackgroundClick). The app the AI
        //     works in is in front as before; only the pointer stays where the user left it.
        if s.background, button == .left, count <= 2, !dockItem, let w = appWin, BackgroundClick.usable(pid: w.pid),
           let top = WindowList.topWindow(at: aim, in: WindowList.read()), top.id == w.id {
            if BackgroundClick.click(pid: w.pid, window: w.id, at: aim, windowOrigin: w.bounds.origin, count: count, cancelled: { s.cancelled }) {
                return ActionResult(ok: true, message: "\(what) at \(at) on \(place) without moving the pointer\(forwardNote)\(hit.mappedNote).",
                                    newTargetPID: landed, pointerFreePID: w.pid)
            }
            if s.cancelled { return ActionResult(ok: false, message: "Stopped.") }
        }
        let ok = poster.click(at: aim, button: button, count: count, to: .hid, window: nil, cancelled: { s.cancelled })
        if s.background {
            usleep(40_000)
            CGWarpMouseCursorPosition(saved)
            CGAssociateMouseAndMouseCursorPosition(1)
        }
        guard ok else { return ActionResult(ok: false, message: "Stopped.") }
        let forward = broughtForward ? " (brought \(RunningApps.name(of: appWin!.pid)) to the front first)" : ""
        if !s.background {
            return ActionResult(ok: true, message: "\(what) at \(at) on \(place) with the real pointer\(forward).", newTargetPID: landed)
        }
        return ActionResult(ok: true, message: "\(what) at \(at) on \(place) with the real pointer, then put the pointer back\(forward).",
                            fallback: "moved the pointer for one click" + (broughtForward ? " and brought \(RunningApps.name(of: appWin!.pid)) forward" : ""),
                            newTargetPID: landed)
    }
}
