// Is an app ready for the next step right after open/switch? Looked at cheaply every 25 ms
// (at most 1.5 s), so open and switch return the moment the app has a usable window and say
// so in their result ("Opened TextEdit in the background; window ready."): the planner can
// read the screen at once instead of waiting a fixed settle after them.
//
// Ready: the app has finished launching, answers accessibility, and has a window the next
// turn can use: an AXWindow that is not minimized, at least 60×60 pt, not AXElementBusy, and
// on screen in the window server's list with alpha > 0 (matched by window number), so the
// element list and the window picture both find it. An Open panel or a template chooser
// alone is .panel: DocumentApps decides what to do about it (New Document, as before).
//
// Cost of one look, measured on macOS 27 (M5 Pro): the app's windows in one IPC, 0.3-0.9 ms
// warm (the first call into a just-launched app 17-48 ms: accessibility connects to it);
// one IPC per window (0.2-3 ms); the window list (~3 ms) only once a usable window is seen.
// A hung app costs the read timeout (0.15 s) per look and is reported as not answering.

import AppKit
import ApplicationServices
import VeloDiveShared

enum AppReadiness {
    /// From the start of one look to the start of the next.
    static let pollMillis: Double = 25
    /// How long open/switch wait at most for a usable window.
    static let capMillis: Double = 1500
    /// Menu bar apps (no Dock icon) often have no window at all: they get this long.
    static let accessoryCapMillis: Double = 300
    /// An app that never reports "finished launching" (not AppKit) counts after this long.
    static let launchGraceMillis: Double = 750
    /// A window of an app that was not just launched and still isn't on screen after this
    /// many looks is on another desktop (Space) or minimized: no point in waiting longer.
    static let offScreenLooks = 4
    /// Smaller windows (badges, tooltips) don't count.
    static let minSide: CGFloat = 60

    enum State: Equatable {
        case ready          // a usable window
        case panel          // only an Open panel or a template chooser
        case noWindow       // no usable window (yet)
        case notOnScreen    // accessibility lists one, the window server doesn't show it
        case starting       // has a window but hasn't finished launching
        case busy           // its window says it is busy (AXElementBusy)
        case notAnswering   // accessibility timed out: its main thread is busy
        case hidden         // the app is hidden (⌘H): none of its windows are on screen
        case gone           // quit or crashed
        case cancelled
    }

    struct Look {
        var state: State
        var title: String? = nil      // the usable window's title (never logged)
    }

    struct Report {
        var state: State
        var title: String?
        var millis: Double
        var looks: Int
    }

    // MARK: Waiting

    /// Looks every 25 ms until the app is ready, shows only an Open panel or chooser, is gone
    /// or hidden, or `capMillis` runs out (then the last state). Never activates anything.
    /// `activated`: the app was just brought to the front (switch, foreground open), so a
    /// hidden app is being shown and a window on another desktop is being switched to: those
    /// states may still clear, keep looking.
    static func wait(pid: pid_t, capMillis: Double = AppReadiness.capMillis, activated: Bool = false,
                     accessoryCap: Double = AppReadiness.accessoryCapMillis, cancelled: () -> Bool) -> Report {
        let start = nowMillis()
        let app = RunningApps.app(pid)
        let accessory = app.map { $0.activationPolicy != .regular } ?? false
        // How long ago it was launched (LaunchServices sets it for every app it starts; a
        // process without one was not just launched by open). In the last few seconds, a
        // window that is not on screen yet may still be coming.
        let launchedMillis = app?.launchDate.map { Date().timeIntervalSince($0) * 1000 } ?? .infinity
        let fresh = launchedMillis < 3000
        var looks = 0
        var offScreen = 0
        while true {
            let t = nowMillis()
            looks += 1
            let graceOver = launchedMillis + (t - start) >= launchGraceMillis
            let l = look(pid, launchGraceOver: graceOver)
            // A menu bar app with no window gives up sooner; once a window shows, the full cap.
            let cap = (accessory && l.state == .noWindow) ? min(capMillis, accessoryCap) : capMillis
            switch l.state {
            case .ready, .panel, .gone:
                return Report(state: l.state, title: l.title, millis: nowMillis() - start, looks: looks)
            case .hidden:
                if !activated { return Report(state: l.state, title: nil, millis: nowMillis() - start, looks: looks) }
            case .notOnScreen:
                offScreen += 1
                if !fresh && !activated && offScreen >= offScreenLooks {
                    return Report(state: l.state, title: nil, millis: nowMillis() - start, looks: looks)
                }
            default:
                break
            }
            let now = nowMillis()
            if cancelled() { return Report(state: .cancelled, title: nil, millis: now - start, looks: looks) }
            if now - start >= cap { return Report(state: l.state, title: nil, millis: now - start, looks: looks) }
            let rest = min(pollMillis - (now - t), cap - (now - start))
            if rest >= 1 { usleep(useconds_t(rest * 1000)) }
        }
    }

    // MARK: One look

    /// The app's state right now. `launchGraceOver`: count a window even when the app has
    /// not said it finished launching (apps that never say so).
    static func look(_ pid: pid_t, launchGraceOver: Bool = true) -> Look {
        guard let app = RunningApps.app(pid), !app.isTerminated else { return Look(state: .gone) }
        if app.isHidden { return Look(state: .hidden) }
        let launched = app.isFinishedLaunching || launchGraceOver
        guard AXIsProcessTrusted() else {
            // Without accessibility only the window server can tell.
            let on = WindowList.read().contains {
                $0.pid == pid && $0.layer == 0 && $0.alpha > 0 && $0.bounds.width >= minSide && $0.bounds.height >= minSide
            }
            return Look(state: on ? (launched ? .ready : .starting) : .noWindow)
        }
        let r = AX.batch(AX.app(pid, timeout: AX.readTimeout),
                         [kAXFocusedWindowAttribute, kAXMainWindowAttribute, kAXWindowsAttribute], timeout: AX.readTimeout)
        if r.error == .cannotComplete { return Look(state: .notAnswering) }
        guard let v = r.values else { return Look(state: .noWindow) }      // accessibility not up yet
        // The focused and main windows first, then the rest (at most 8).
        var order: [AXUIElement] = []
        for w in [AX.asElement(v[0]), AX.asElement(v[1])].compactMap({ $0 }) + AX.asElements(v[2]) {
            if order.count >= 8 { break }
            if !order.contains(where: { CFEqual($0, w) }) { order.append(w) }
        }
        guard !order.isEmpty else { return Look(state: .noWindow) }
        let bundleID = app.bundleIdentifier
        let chooserApp = DocumentApps.chooserApps[bundleID ?? ""] != nil
        var usable: [(element: AXUIElement, title: String, frame: CGRect)] = []
        var sawPanel = false
        var sawBusy = false
        for w in order {
            guard let a = AX.batch(w, [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXIdentifierAttribute,
                                       kAXPositionAttribute, kAXSizeAttribute, kAXMinimizedAttribute, "AXElementBusy"],
                                   timeout: AX.readTimeout).values,
                  AX.stringValue(a[0]) == "AXWindow", (a[6] as? Bool) != true,
                  let f = AX.frame(position: a[4], size: a[5]), f.width >= minSide, f.height >= minSide else { continue }
            var win = DocumentApps.Win(element: w, title: AX.stringValue(a[2]) ?? "", subrole: AX.stringValue(a[1]) ?? "",
                                       identifier: AX.stringValue(a[3]) ?? "")
            // Separate read, as in DocumentApps.windows: only the chooser apps need it.
            if chooserApp, let b = AX.batch(w, [kAXDefaultButtonAttribute, kAXCancelButtonAttribute], timeout: AX.readTimeout).values {
                win.hasDefaultButton = AX.asElement(b[0]) != nil
                win.hasCancelButton = AX.asElement(b[1]) != nil
            }
            if DocumentApps.isOpenPanel(win) || DocumentApps.chooserKind(win, bundleID: bundleID) != nil {
                sawPanel = true
                continue
            }
            if (a[7] as? Bool) == true {
                sawBusy = true
                continue
            }
            usable.append((w, win.title, f))
        }
        guard !usable.isEmpty else { return Look(state: sawPanel ? .panel : sawBusy ? .busy : .noWindow) }
        guard launched else { return Look(state: .starting) }
        // On screen at a working level: what the window picture captures (the snapshot reads
        // the same window). A HUD above those levels (a dictation app's bar) doesn't count.
        let list = WindowList.read()
        var sawOffScreen = false
        for u in usable {
            switch placement(u.element, frame: u.frame, pid: pid, in: list) {
            case .working: return Look(state: .ready, title: u.title)
            case .overlay: continue
            case .notOnScreen: sawOffScreen = true
            }
        }
        return Look(state: sawOffScreen ? .notOnScreen : sawPanel ? .panel : .noWindow)
    }

    /// The window server's levels a working window lives at: normal (0) up to modal panels
    /// (8), the same range the window picture takes (ScreenCapture.pickWindows).
    static let workingLevels = 0...8

    enum Placement { case working, overlay, notOnScreen }

    /// Where the window server has an accessibility window: on screen at a working level
    /// with alpha > 0, above those levels (a HUD), or not on screen (yet). Matched by window
    /// number when the system tells it, else by frame.
    static func placement(_ w: AXUIElement, frame: CGRect, pid: pid_t, in list: [WindowInfo]) -> Placement {
        let entry: WindowInfo?
        if let id = WindowRaise.windowNumber(w) {
            entry = list.first { $0.id == id }
        } else {
            entry = list.first { $0.pid == pid && $0.alpha > 0 && ScreenCapture.sameBounds($0.bounds, frame) }
        }
        guard let e = entry, e.alpha > 0 else { return .notOnScreen }
        return workingLevels.contains(e.layer) ? .working : .overlay
    }

    /// Nothing more will come of waiting.
    static func isFinal(_ s: State) -> Bool {
        switch s {
        case .ready, .panel, .gone, .hidden, .cancelled: return true
        default: return false
        }
    }

    // MARK: Saying it

    /// Adds the readiness to an open/switch result. "…; window ready." (verified) only when
    /// the app has a usable window right now: the planner may read the screen at once. Any
    /// other state says plainly why not (never the word "ready"), and the usual settle applies.
    static func apply(_ r: Report, to result: inout ActionResult, pid: pid_t) {
        guard r.state != .cancelled else { return }
        var m = result.message
        while m.hasSuffix(".") { m.removeLast() }
        switch r.state {
        case .ready, .panel:
            result.message = m + "; window ready."
            result.verified = true
        default:
            result.message = m + "; " + reason(r.state, pid: pid) + "."
            if r.state == .gone { result.verified = false }
        }
    }

    static func reason(_ s: State, pid: pid_t) -> String {
        switch s {
        case .noWindow:
            let accessory = RunningApps.app(pid).map { $0.activationPolicy != .regular } ?? false
            return accessory ? "it has no window (it works from the menu bar)" : "it has no window yet"
        case .notOnScreen: return "its window isn't on this screen (it may be minimized or on another desktop)"
        case .starting: return "it is still starting"
        case .busy: return "its window is still busy loading"
        case .notAnswering: return "it isn't answering yet (still busy starting up)"
        case .hidden: return "it is hidden, so its windows aren't on screen"
        case .gone: return "it closed right after opening"
        case .ready, .panel, .cancelled: return ""
        }
    }

    /// For the log: never window titles or contents.
    static func describe(_ r: Report) -> String {
        let what: String
        switch r.state {
        case .ready: what = "window ready"
        case .panel: what = "Open panel or chooser"
        case .noWindow: what = "no window"
        case .notOnScreen: what = "window not on screen"
        case .starting: what = "still starting"
        case .busy: what = "window busy"
        case .notAnswering: what = "not answering"
        case .hidden: what = "hidden"
        case .gone: what = "gone"
        case .cancelled: what = "stopped"
        }
        return "\(what) after \(Int(r.millis)) ms (\(r.looks) look\(r.looks == 1 ? "" : "s"))"
    }
}
