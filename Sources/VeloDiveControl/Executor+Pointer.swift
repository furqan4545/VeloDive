// click / scroll.
// Background click: AX hit test on the APP element (works under covering windows) ->
// press / focus / select / show menu -> events to the pid with the window number ->
// one step with the real pointer (saved and put back). Background scroll: the scroll
// bar through AX -> wheel events to the pid with the window number (verified on the
// scroll bar when there is one) -> one step with the real pointer.
// Every real (HID) click or scroll, foreground or fallback, first goes through
// readyForRealEvent: the app in front, and its window the top-most one at the point
// (front to back in the window list), raised for that one step when another covers it.
// Whole screen (Settings.screenScope == .wholeScreen): a click goes to whatever is at the point
// system-wide instead, menu bar and Dock included (wholeScreenClick, WholeScreen.swift).

import AppKit
import VeloDiveShared

extension Executor {
    func click(_ spec: PointSpec, _ button: MouseButton, _ count: Int, _ s: Step) -> ActionResult {
        let p: CGPoint
        switch spec {
        case .grid(let x, let y):
            guard let shot = s.context.screenshot else {
                return ActionResult(ok: false, message: "A grid point needs a screenshot first. Use look.")
            }
            guard let g = shot.globalPoint(gridX: x, gridY: y) else {
                return ActionResult(ok: false, message: "The point \(Int(x)),\(Int(y)) is outside the 0–1000 grid.")
            }
            p = g
        case .global(let x, let y):
            p = CGPoint(x: x, y: y)
        }
        guard Displays.isOnScreen(p) else { return ActionResult(ok: false, message: "That point is not on any screen.") }
        if !s.dryRun, let denied = needsAccessibility() { return denied }
        // The picture is the whole display: click whatever is there, whichever app owns it.
        if WholeScreen.on { return wholeScreenClick(p, button: button, count: count, s) }
        let windows = WindowList.read()
        // The app being worked in; else whoever owns the window under the point.
        let pid = s.context.targetPID ?? WindowList.topAppWindow(at: p, in: windows)?.pid ?? targetPID(s)
        let kind = count > 1 ? "Double-click" : (button == .right ? "Right-click" : "Click")
        if s.dryRun {
            if let why = PowerGuard.refusal(at: p, pid: pid) { return ActionResult(ok: false, message: why) }
            let where_ = pid.map { " in \(RunningApps.name(of: $0))" } ?? ""
            let how = s.background ? (count == 1 ? " (accessibility first, pointer stays put)" : " (sent to the app, pointer stays put)")
                                   : " (real pointer)"
            return ActionResult(ok: true, message: "Would \(kind.lowercased()) at \(Int(p.x)),\(Int(p.y))\(where_)\(how).")
        }
        indicate(p, "click", s)
        return clickAt(p, button: button, count: count, pid: pid, tryAX: true, s, windows: windows)
    }

    /// The real pointer, whatever the mode: the last resort after a press that changed nothing.
    func realPointerClick(_ p: CGPoint, button: MouseButton, count: Int, _ s: Step) -> ActionResult {
        guard let pid = s.context.snapshot?.pid ?? targetPID(s) else { return ActionResult(ok: false, message: "No app is there to click.") }
        if let why = PowerGuard.refusal(at: p, pid: pid) { return ActionResult(ok: false, message: why) }
        if s.dryRun { return ActionResult(ok: true, message: "Would click at \(Int(p.x)),\(Int(p.y)) in \(RunningApps.name(of: pid)) with the real pointer.") }
        indicate(p, "click", s)
        return pointerFallbackClick(p, button: button, count: count, pid: pid, s)
    }

    /// The click ladder shared by `click` and `press` (no AX action on the element).
    func clickAt(_ p: CGPoint, button: MouseButton, count: Int, pid: pid_t?, tryAX: Bool, _ s: Step,
                 windows: [WindowInfo]? = nil) -> ActionResult {
        let at = "\(Int(p.x)),\(Int(p.y))"
        let what = count > 1 ? "Double-clicked" : (button == .right ? "Right-clicked" : "Clicked")
        // Never the Apple menu or a power command, whichever way the click is sent.
        if let why = PowerGuard.refusal(at: p, pid: pid) { return ActionResult(ok: false, message: why) }
        if !s.background {
            var note = ""
            if let t = pid {
                let (ready, failure) = readyForRealEvent(at: p, pid: t, verb: "clicked", mustActivate: true, strict: false, s)
                if let f = failure { return f }
                note = ready.note(RunningApps.name(of: t), "click")
            }
            guard poster.click(at: p, button: button, count: count, to: .hid, window: nil, cancelled: { s.cancelled })
            else { return ActionResult(ok: false, message: "Stopped.") }
            return ActionResult(ok: true, message: "\(what) at \(at)\(note).")
        }
        guard let pid = pid else { return ActionResult(ok: false, message: "No app owns a window at \(at).") }
        let appName = RunningApps.name(of: pid)

        // A double-click on a file or folder: Finder's own "open".
        if button == .left, count == 2, let r = finderOpen(AX.element(atGlobal: p, inApp: AX.app(pid)), pid: pid, s) { return r }

        // 1. Accessibility at that point.
        if tryAX, count == 1, let r = axClick(at: p, button: button, pid: pid, appName: appName) { return r }

        // 2. A pointer-free click into the app's window under the point (BackgroundClick: Finder files
        //    and web pages take it, where the old posted click was ignored). Without the SkyLight
        //    calls (an old macOS), the old posted click, except for Chromium.
        let list = windows ?? WindowList.read()
        if let wid = WindowList.windowID(pid: pid, at: p, in: list) {
            if button == .left, count <= 2, BackgroundClick.usable(pid: pid), let w = list.first(where: { $0.id == wid }) {
                if BackgroundClick.click(pid: pid, window: wid, at: p, windowOrigin: w.bounds.origin, count: count, cancelled: { s.cancelled }) {
                    return ActionResult(ok: true, message: "\(what) at \(at) in \(appName) without moving the pointer (not verified).",
                                        pointerFreePID: pid)
                }
                if s.cancelled { return ActionResult(ok: false, message: "Stopped.") }
            } else if !BackgroundClick.available, !RunningApps.isChromiumFamily(pid) {
                guard poster.click(at: p, button: button, count: count, to: .pid(pid), window: wid, cancelled: { s.cancelled })
                else { return ActionResult(ok: false, message: "Stopped.") }
                return ActionResult(ok: true, message: "\(what) at \(at) in \(appName) without moving the pointer (not verified).")
            }
        }
        // 3. One click with the real pointer (Chromium web content drops synthetic
        //    clicks; or the app has no window at that point).
        return pointerFallbackClick(p, button: button, count: count, pid: pid, s)
    }

    /// A double-click on a Finder file or folder, through its AXOpen. (Live 22 Dec 2026: the
    /// pointer-free double-click only selected the file, and the model went looking for it
    /// elsewhere.) Finder answers "attribute unsupported" even when it opened the file, so that
    /// counts as done; the next look at the screen shows it. nil: not a Finder item.
    func finderOpen(_ hit: AXUIElement?, pid: pid_t, _ s: Step) -> ActionResult? {
        guard NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.finder" else { return nil }
        var node = hit
        for _ in 0..<3 {
            guard let n = node, let v = AX.batch(n, [kAXTitleAttribute, kAXDescriptionAttribute, kAXParentAttribute]).values else { return nil }
            if AX.actions(n).contains("AXOpen") {
                let front = RunningApps.frontmostPID()
                let window = { AX.element(AX.app(pid), kAXFocusedWindowAttribute).flatMap { AX.string($0, kAXTitleAttribute) } }
                let before = window()
                let err = AX.perform(n, "AXOpen")
                guard err == .success || err == .attributeUnsupported || err == .cannotComplete else { return nil }
                // The app it opens in is the one to work in next.
                var opened: pid_t? = nil
                let until = Date().addingTimeInterval(1.5)
                while Date() < until, !s.cancelled {
                    if let f = RunningApps.frontmostPID(), f != front, f != getpid() { opened = f; break }
                    if window() != before { break }
                    usleep(50_000)
                }
                let name = [AX.stringValue(v[0]), AX.stringValue(v[1])].compactMap { $0 }.first { !$0.isEmpty } ?? "it"
                let where_ = opened.map { " in \(RunningApps.name(of: $0))" } ?? ""
                return ActionResult(ok: true, message: "Opened \(Executor.quoted(name))\(where_).", newTargetPID: opened)
            }
            node = AX.asElement(v[2])
        }
        return nil
    }

    /// Left: press / focus / select the element at the point or a near ancestor.
    /// Right: AXShowMenu. nil when accessibility can't do it.
    private func axClick(at p: CGPoint, button: MouseButton, pid: pid_t, appName: String) -> ActionResult? {
        guard let hit = AX.element(atGlobal: p, inApp: AX.app(pid)) else { return nil }
        return axPress(hit, at: p, button: button, appName: appName)
    }

    /// Left: press / focus / select `hit` (the element at `p`) or a near ancestor. Right:
    /// AXShowMenu. nil when accessibility can't do it.
    func axPress(_ hit: AXUIElement, at p: CGPoint, button: MouseButton, appName: String) -> ActionResult? {
        // An app that is not active can answer with an element that does not hold the
        // point (often its menu bar): ignore such hits.
        if let f = AX.frame(hit), !f.insetBy(dx: -1, dy: -1).contains(p) { return nil }
        if let why = PowerGuard.refusal(for: hit) { return ActionResult(ok: false, message: why) }
        var node: AXUIElement? = hit
        for _ in 0..<4 {
            guard let n = node, let v = AX.batch(n, [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute,
                                                       kAXDescriptionAttribute, kAXParentAttribute]).values else { return nil }
            let role = AX.stringValue(v[0]) ?? "", sub = AX.stringValue(v[1]) ?? ""
            if role == "AXWindow" || role == "AXApplication" || role == "AXWebArea" || role == "AXScrollArea" { return nil }
            let label = [AX.stringValue(v[2]), AX.stringValue(v[3])].compactMap { $0 }.first { !$0.isEmpty }
            let name = label.map { "\(AXRoles.short(role: role, subrole: sub)) \(Executor.quoted($0))" } ?? AXRoles.short(role: role, subrole: sub)
            let acts = AX.actions(n)
            if button == .right {
                if acts.contains(kAXShowMenuAction), AX.perform(n, kAXShowMenuAction) == .success {
                    return ActionResult(ok: true, message: "Opened the menu of \(name) in \(appName).")
                }
            } else if AXRoles.isTextInput(role: role, subrole: sub) {
                if AX.set(n, kAXFocusedAttribute, kCFBooleanTrue) == .success {
                    return ActionResult(ok: true, message: "Focused \(name) in \(appName).", verified: AX.bool(n, kAXFocusedAttribute))
                }
                return nil
            } else if AXRoles.pressRoles.contains(role) || sub == "AXTabButton", acts.contains(kAXPressAction) {
                let page = Executor.inWebPage(n)
                let err = AX.perform(n, kAXPressAction)
                if err == .success || err == .cannotComplete {
                    var r = ActionResult(ok: true, message: "Pressed \(name) in \(appName).")
                    var owner: pid_t = 0
                    AXUIElementGetPid(n, &owner)
                    r.late = err == .cannotComplete || page || RunningApps.isChromiumFamily(owner)
                    return r
                }
                return nil
            } else if role == "AXRow" || role == "AXCell", AX.isSettable(n, kAXSelectedAttribute) {
                if AX.set(n, kAXSelectedAttribute, kCFBooleanTrue) == .success {
                    return ActionResult(ok: true, message: "Selected \(name) in \(appName).", verified: AX.bool(n, kAXSelectedAttribute))
                }
            }
            node = AX.asElement(v[4])
        }
        return nil
    }

    /// Save the pointer, click for real, put the pointer back, give the front back.
    /// A real click on a window of an app that is not active activates that app anyway
    /// (taking the user's front), and Chromium/Electron (no "first mouse") use it only to
    /// activate, so nothing is pressed. So an inactive app is always brought forward first,
    /// even when its window is already on top at the point; then its window must be the
    /// top-most one at the point (raised for this one click when another covers it), and the
    /// user's app is put back afterwards.
    func pointerFallbackClick(_ p: CGPoint, button: MouseButton, count: Int, pid: pid_t, _ s: Step) -> ActionResult {
        let appName = RunningApps.name(of: pid)
        let saved = Displays.pointerLocation()
        let prev = RunningApps.frontmostPID()
        let (ready, failure) = readyForRealEvent(at: p, pid: pid, verb: "clicked", mustActivate: true, strict: true, s)
        if let f = failure {
            if ready.broughtForward, let q = prev { returnFront(from: pid, to: q, s) }
            return f
        }
        let ok = poster.click(at: p, button: button, count: count, to: .hid, window: nil, cancelled: { s.cancelled })
        usleep(40_000)
        CGWarpMouseCursorPosition(saved)
        CGAssociateMouseAndMouseCursorPosition(1)
        // A right-click opens a menu that must stay open: keep that app in front then.
        if ready.broughtForward, button != .right, let q = prev { returnFront(from: pid, to: q, s) }
        guard ok else { return ActionResult(ok: false, message: "Stopped.") }
        let what = count > 1 ? "Double-clicked" : (button == .right ? "Right-clicked" : "Clicked")
        return ActionResult(ok: true, message: "\(what) at \(Int(p.x)),\(Int(p.y)) in \(appName)\(ready.note(appName, "click")).",
                            fallback: ready.fallback("moved the pointer for one click", appName))
    }

    /// What readying a real event took, for the result.
    struct RealEventPrep {
        var broughtForward = false      // the app was not active: brought forward for this step
        var raised = false              // its window was covered at the point and was raised

        func note(_ app: String, _ noun: String) -> String {
            return raised ? " (another window covered \(app)'s window there, so I raised it for this \(noun))" : ""
        }

        func fallback(_ base: String, _ app: String) -> String {
            var f = base
            if broughtForward { f += " and brought \(app) forward for a moment" }
            if raised { f += broughtForward ? ", raising its window over the one covering it" : " and raised \(app)'s window over the one covering it" }
            return f
        }
    }

    /// Readies a real (HID) click or scroll at `p` meant for `pid`. Real events go to the
    /// top-most window at the point, whoever owns it, so:
    /// 1. When the app is not active it is brought forward (`mustActivate`, else only when
    ///    its window is not on top there); NSWorkspace has to report it frontmost.
    /// 2. The window list, front to back at `p`, must show the app's window on top. When
    ///    another window covers it, the app's window there (the one in the last picture, when
    ///    that contains `p`) is raised for this step through accessibility and checked again
    ///    for up to 0.3 s. A floating window above normal ones can't be raised over: refused.
    /// `strict` (background): the app must have a window at `p`, and must come to the front.
    /// Not strict (foreground): an app that does not come to the front still gets the event
    /// when its own window is the one at `p`; with no window of its own there (the picture was
    /// the whole screen) the event goes where it was aimed. A failure says why nothing was sent.
    func readyForRealEvent(at p: CGPoint, pid: pid_t, verb: String, mustActivate: Bool, strict: Bool,
                           _ s: Step) -> (RealEventPrep, ActionResult?) {
        var prep = RealEventPrep()
        let appName = RunningApps.name(of: pid)
        let at = "\(Int(p.x)),\(Int(p.y))"
        let stopped = ActionResult(ok: false, message: "Stopped.")
        let picture = s.context.screenshot?.globalFrame
        var list = WindowList.read()
        var target = WindowRaise.targetWindow(pid: pid, at: p, in: list, picture: picture)
        var hasWindow = target != nil || WindowRaise.appHasWindow(pid: pid, at: p, in: list)
        if strict && !hasWindow {
            // Background never unhides an app or switches Spaces for one click.
            let why = RunningApps.app(pid)?.isHidden == true ? "is hidden" : "has no window at \(at)"
            return (prep, ActionResult(ok: false, message: "\(appName) \(why), so nothing was \(verb)."))
        }
        var now = WindowRaise.atPoint(pid: pid, p, in: list)
        if !RunningApps.isActive(pid) && (mustActivate || now != .app) {
            let prev = RunningApps.frontmostPID()
            if RunningApps.bringToFront(pid, cancelled: { s.cancelled }) {
                prep.broughtForward = true
                usleep(80_000)          // let its windows come forward before reading the list again
                // Read again: activation can also unhide the app or show its windows.
                list = WindowList.read()
                target = WindowRaise.targetWindow(pid: pid, at: p, in: list, picture: picture) ?? target
                hasWindow = hasWindow || target != nil || WindowRaise.appHasWindow(pid: pid, at: p, in: list)
                now = WindowRaise.atPoint(pid: pid, p, in: list)
            } else {
                if strict, let q = prev { RunningApps.undoLateActivation(of: pid, backTo: q) }
                if s.cancelled { return (prep, stopped) }
                now = WindowRaise.atPoint(pid: pid, p, in: WindowList.read())
                if strict || now != .app {
                    return (prep, ActionResult(ok: false, message: "\(appName) did not come to the front, so nothing was \(verb)."))
                }
                return (prep, nil)      // foreground: its own window is the one at the point
            }
        }
        if now == .app { return (prep, nil) }
        if !strict && !hasWindow { return (prep, nil) }
        // Another app's window covers the point: raise the app's window there for this step.
        if let t = target, case .other(let cover) = now, cover.layer <= t.layer,
           let w = WindowRaise.axWindow(pid: pid, for: t), WindowRaise.raise(w) {
            prep.raised = true
            now = WindowRaise.waitOnTop(pid: pid, at: p, seconds: 0.3, cancelled: { s.cancelled })
            if now == .app {
                Log.info("raised \(appName)'s window #\(t.id) over \(RunningApps.name(of: cover.pid))'s for a real event at \(at)", "control")
                return (prep, nil)
            }
        }
        if s.cancelled { return (prep, stopped) }
        let message: String
        switch now {
        case .other(let cover):
            message = "A \(RunningApps.name(of: cover.pid)) window covers \(appName) at \(at)"
                + (prep.raised ? ", even after raising \(appName)'s window" : "") + "; nothing was \(verb)."
        default:
            message = "No window at \(at) would take a real \(verb == "scrolled" ? "scroll" : "click") for \(appName); nothing was \(verb)."
        }
        Log.info("real event refused: \(message)", "control")
        return (prep, ActionResult(ok: false, message: message))
    }

    /// After a one-step activation, the user's app gets the front back. After a stop, only
    /// while the app we brought forward still has it (the user may be picking an app now).
    func returnFront(from pid: pid_t, to user: pid_t, _ s: Step) {
        guard user != pid, RunningApps.app(user)?.isTerminated == false else { return }
        let front = RunningApps.frontmostPID()
        if front == user || (s.cancelled && front != pid) { return }
        if !RunningApps.activate(user, wait: 0.5) { RunningApps.undoLateActivation(of: pid, backTo: user) }
    }

    // MARK: scroll

    func scroll(_ dir: ScrollDirection, _ amount: Int, _ n: Int?, _ s: Step) -> ActionResult {
        let lines = amount > 0 ? min(amount, 60) : 5
        var pid: pid_t? = nil
        var point: CGPoint? = nil
        if let n = n {
            guard let el = s.context.snapshot?.element(n) else {
                return ActionResult(ok: false, message: "There is no #\(n) in the element list. Read the screen again.")
            }
            pid = el.pid
            var e = el
            if let ax = el.ax, let f = AX.frame(ax) { e.frame = f }
            point = visibleCenter(e, s)
        } else {
            pid = targetPID(s)
            if let snap = s.context.snapshot, snap.pid == pid, let w = snap.windowFrame {
                point = CGPoint(x: w.midX, y: w.midY)
            } else if let t = pid, let w = WindowList.mainWindowFrame(pid: t, in: WindowList.read()) {
                point = CGPoint(x: w.midX, y: w.midY)
            }
        }
        let dy = dir == .up ? lines : (dir == .down ? -lines : 0)
        let dx = dir == .left ? lines : (dir == .right ? -lines : 0)
        let appName = pid.map { RunningApps.name(of: $0) } ?? "the app"
        if s.dryRun {
            let at = point.map { " at \(Int($0.x)),\(Int($0.y))" } ?? ""
            return ActionResult(ok: true, message: "Would scroll \(dir.rawValue) \(lines) lines in \(appName)\(at).")
        }
        if let denied = needsAccessibility() { return denied }
        indicate(point, "scroll", s)

        // Every way is checked against the window itself (ScrollCheck): one that moved nothing
        // is never reported as done, and the next way is tried. Live: Edge ignored the posted
        // wheel and VeloDive said "scrolled (not verified)" ten times while the page never moved.
        if !s.background {
            let p = point ?? Displays.pointerLocation()
            var note = ""
            let before = pid.flatMap { ScrollCheck.snap(pid: $0) }
            if let t = pid {
                let (ready, failure) = readyForRealEvent(at: p, pid: t, verb: "scrolled", mustActivate: true, strict: false, s)
                if let f = failure { return f }
                note = ready.note(RunningApps.name(of: t), "scroll")
            }
            guard poster.scroll(at: p, dy: dy, dx: dx, to: .hid, window: nil, cancelled: { s.cancelled })
            else { return ActionResult(ok: false, message: "Stopped.") }
            guard let t = pid else { return ActionResult(ok: true, message: "Scrolled \(dir.rawValue)\(note).") }
            switch ScrollCheck.moved(since: before, pid: t) {
            case .moved(let how):
                return ActionResult(ok: true, message: "Scrolled \(dir.rawValue)\(note) (\(how)).", verified: true)
            case .unknown:
                return ActionResult(ok: true, message: "Scrolled \(dir.rawValue)\(note).")
            case .unchanged:
                if dy != 0, let r = pageKey(dy, pid: t, before: ScrollCheck.snap(pid: t), s) { return r }
                return couldNotScroll(appName, dir, tried: [.realWheel], s)
            }
        }
        guard let target = pid, let p = point else {
            return ActionResult(ok: false, message: "\(appName) has no window to scroll.")
        }
        let app = ScrollMemory.key(target)
        var failed: [ScrollMemory.Way] = []
        func worked(_ way: ScrollMemory.Way, _ how: String, _ extra: String = "") -> ActionResult {
            ScrollMemory.learned(worked: way, failed: failed, app)
            return ActionResult(ok: true, message: "Scrolled \(dir.rawValue) in \(appName) with \(way.rawValue)\(extra) (\(how)).", verified: true)
        }

        // 1. The scroll bar, through accessibility (the bar's own value says whether it moved):
        //    Finder, Notes, TextEdit, Mail. Like dragging the slider, with no events at all.
        let bar = AXScroll.scrollBar(at: p, pid: target, vertical: dy != 0)
        if let b = bar, !ScrollMemory.skip(.scrollBar, app) {
            switch AXScroll.move(b, lines: dy != 0 ? -dy : -dx) {
            case .moved: return worked(.scrollBar, "the scroll bar moved")
            case .atEnd: return ActionResult(ok: true, message: "\(appName) is already scrolled all the way \(dir.rawValue).", verified: true)
            case .sent:
                // Queued in a busy app: wheel events on top would scroll twice.
                return ActionResult(ok: true, message: "Asked \(appName) to scroll \(dir.rawValue); it is busy, so this is not verified.")
            case .notPossible: failed.append(.scrollBar)
            }
        }
        // 2. A background wheel: SkyLight-posted wheel events with the window number (web pages,
        //    Chromium apps), or the plain posted wheel where SkyLight is missing. Checked on the
        //    window's picture.
        let list = WindowList.read()
        if !ScrollMemory.skip(.wheel, app), let wid = WindowList.windowID(pid: target, at: p, in: list) {
            let before = ScrollCheck.snap(pid: target)
            let origin = list.first(where: { $0.id == wid })?.bounds.origin ?? .zero
            let sent = BackgroundClick.available
                ? BackgroundClick.scroll(pid: target, window: wid, at: p, windowOrigin: origin, dy: dy, dx: dx, cancelled: { s.cancelled })
                : poster.scroll(at: p, dy: dy, dx: dx, to: .pid(target), window: wid, cancelled: { s.cancelled })
            if s.cancelled { return ActionResult(ok: false, message: "Stopped.") }
            if sent {
                switch ScrollCheck.moved(since: before, pid: target) {
                case .moved(let how): return worked(.wheel, how, " without moving the pointer")
                case .unknown:
                    // No picture to compare (Screen Recording off): as before, not verified.
                    return ActionResult(ok: true, message: "Scrolled \(dir.rawValue) in \(appName) without moving the pointer (not verified).")
                case .unchanged: failed.append(.wheel)
                }
            }
        }
        // 3. Page Down / Page Up, when the focus isn't in a text field (there it would move the
        //    caret, not the page). A whole page at a time.
        if dy != 0, !ScrollMemory.skip(.pageKey, app),
           let r = pageKey(dy, pid: target, before: ScrollCheck.snap(pid: target), s) {
            ScrollMemory.learned(worked: .pageKey, failed: failed, app)
            return r
        }
        if dy != 0 { failed.append(.pageKey) }
        // 4. Real wheel events under the real pointer for one step, then the pointer goes back.
        //    They reach an inactive app's window when it is the top one at the point; otherwise
        //    the app comes forward (and its window is raised there) for this step.
        let before = ScrollCheck.snap(pid: target)
        let saved = Displays.pointerLocation()
        let prev = RunningApps.frontmostPID()
        let (ready, failure) = readyForRealEvent(at: p, pid: target, verb: "scrolled", mustActivate: false, strict: true, s)
        if let f = failure {
            if ready.broughtForward, let q = prev { returnFront(from: target, to: q, s) }
            return f
        }
        let ok = poster.scroll(at: p, dy: dy, dx: dx, to: .hid, window: nil, cancelled: { s.cancelled })
        usleep(40_000)
        CGWarpMouseCursorPosition(saved)
        CGAssociateMouseAndMouseCursorPosition(1)
        let verdict = ok ? ScrollCheck.moved(since: before, pid: target) : .unknown
        if ready.broughtForward, let q = prev { returnFront(from: target, to: q, s) }
        guard ok else { return ActionResult(ok: false, message: "Stopped.") }
        switch verdict {
        case .moved(let how):
            ScrollMemory.learned(worked: .realWheel, failed: failed, app)
            return ActionResult(ok: true, message: "Scrolled \(dir.rawValue) in \(appName) with a real wheel\(ready.note(appName, "scroll")) (\(how)).",
                                verified: true, fallback: ready.fallback("moved the pointer to scroll", appName))
        case .unknown:
            return ActionResult(ok: true, message: "Scrolled \(dir.rawValue) in \(appName)\(ready.note(appName, "scroll")).",
                                fallback: ready.fallback("moved the pointer to scroll", appName))
        case .unchanged:
            return couldNotScroll(appName, dir, tried: failed + [.realWheel], s)
        }
    }

    /// Page Down / Page Up to the app, checked on its picture; nil when the focus is in a text
    /// field, the key couldn't be pressed, or nothing moved.
    func pageKey(_ dy: Int, pid: pid_t, before: ScrollCheck.Snap?, _ s: Step) -> ActionResult? {
        guard !AppFacts.focusedIsText(pid: pid), let combo = KeyboardMap.shared.parse(dy < 0 ? "pagedown" : "pageup").combo else { return nil }
        let r = pressCombo(combo, pid: pid, s)
        guard r.ok else { return nil }
        if case .moved(let how) = ScrollCheck.moved(since: before, pid: pid) {
            return ActionResult(ok: true, message: "Scrolled \(dy < 0 ? "down" : "up") a page in \(RunningApps.name(of: pid)) with \(dy < 0 ? "Page Down" : "Page Up") (\(how)).", verified: true)
        }
        return nil
    }

    /// Every way left the window as it was: say so (never "scrolled").
    func couldNotScroll(_ appName: String, _ dir: ScrollDirection, tried: [ScrollMemory.Way], _ s: Step) -> ActionResult {
        let ways = tried.map { $0.rawValue }
        let list = ways.count > 1 ? ways.dropLast().joined(separator: ", ") + " and " + ways.last! : (ways.first ?? "the wheel")
        return ActionResult(ok: false, message: "Nothing moved in \(appName): tried \(list). It may already be at the \(dir == .up ? "top" : "end"), "
                            + "or the part under the middle doesn't scroll: scroll the list itself (scroll \(dir.rawValue) 10 #N), "
                            + "or click an empty spot in it first.")
    }
}

/// Scrolling through a scroll area's scroll bar (AXValue 0...1), no events at all.
enum AXScroll {
    enum Outcome {
        case moved, atEnd
        case sent           // the app did not answer in time; the move is queued and will most likely happen
        case notPossible    // nothing was moved: safe to use wheel events
    }
    static let pointsPerLine: CGFloat = 40

    /// The vertical (or horizontal) scroll bar of the scroll area under `p`.
    static func scrollBar(at p: CGPoint, pid: pid_t, vertical: Bool) -> AXUIElement? {
        guard var node = AX.element(atGlobal: p, inApp: AX.app(pid)) else { return nil }
        for _ in 0..<14 {
            let role = AX.role(node)
            if role == "AXScrollArea" {
                return AX.element(node, vertical ? kAXVerticalScrollBarAttribute : kAXHorizontalScrollBarAttribute)
            }
            if role == "AXWindow" || role == "AXApplication" { return nil }
            guard let parent = AX.element(node, kAXParentAttribute) else { return nil }
            node = parent
        }
        return nil
    }

    static func value(_ bar: AXUIElement) -> Double? {
        return (AX.attr(bar, kAXValueAttribute) as? NSNumber)?.doubleValue
    }

    /// Moves the bar by `lines` (positive = toward the end: down or right).
    static func move(_ bar: AXUIElement, lines: Int) -> Outcome {
        guard let v = value(bar), AX.isSettable(bar, kAXValueAttribute) else { return .notPossible }
        // How far is a line? The content length is in the scroll area's AXContents.
        var fraction = 0.1 * Double(abs(lines)) / 5
        if let area = AX.element(bar, kAXParentAttribute), let visible = AX.frame(area),
           let content = AX.elements(area, kAXContentsAttribute).first, let cf = AX.frame(content) {
            let vertical = (AX.string(bar, kAXOrientationAttribute) ?? kAXVerticalOrientationValue) == kAXVerticalOrientationValue
            let scrollable = vertical ? cf.height - visible.height : cf.width - visible.width
            if scrollable <= 1 { return .atEnd }
            fraction = Double(pointsPerLine * CGFloat(abs(lines)) / scrollable)
        }
        let target = max(0, min(1, v + (lines > 0 ? fraction : -fraction)))
        if abs(target - v) < 0.00001 { return .atEnd }
        let err = AX.set(bar, kAXValueAttribute, NSNumber(value: target))
        if err == .cannotComplete { return .sent }
        guard err == .success else { return .notPossible }
        // Most apps move at once; web views a moment later.
        let end = Date().addingTimeInterval(0.15)
        repeat {
            usleep(15_000)
            if let after = value(bar), abs(after - v) > 0.00001 { return .moved }
        } while Date() < end
        return .notPossible
    }
}
