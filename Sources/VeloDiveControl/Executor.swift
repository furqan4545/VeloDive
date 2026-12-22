// ActionExecuting: runs one Action at a time on its own serial queue.
//
// Background mode (default) climbs a ladder and stops at the first rung that works:
//   1. direct APIs (NSWorkspace, CoreAudio),
//   2. accessibility actions (AXPress/AXConfirm/AXPick, AXFocused, AXValue/AXSelectedText
//      with read-back, menu items for shortcuts, scroll bars),
//   3. events posted to the app's pid (window number set for mouse and scroll),
//   4. a one-step foreground fallback (save pointer, real click or keys, put the pointer
//      back, re-activate the user's app), reported in ActionResult.fallback.
// Foreground mode posts real HID events and brings the app forward.
// Whole screen (Settings.screenScope == .wholeScreen, the default): the AI sees the whole display,
// so a click goes to whatever is at the point system-wide (WholeScreen.swift), apps it opens come
// to the front, and nothing is pushed back behind the user's app afterwards.
//
// Cancellation: a generation counter is captured when an action is queued and checked
// before it runs and between events; cancelAll() bumps it and releases held input.

import AppKit
import VeloDiveShared

final class Executor: ActionExecuting {
    let queue = DispatchQueue(label: "velodive.executor", qos: .userInitiated)
    let poster = EventPoster.shared
    private let genLock = NSLock()
    private var generation = 0
    private var serial = 0          // actions started (touched on `queue` only)
    /// After a background action: the user's app to keep in front, the app acted on, when
    /// the action ended (touched on `queue` only). `id` is the action's serial.
    private var keepFront: (user: pid_t, target: pid_t, ended: Double, id: Int)?
    /// How long after a background action a self-activation of its app is undone.
    static let keepFrontMillis: Double = 4500

    init() {
        KeyboardMap.shared.warmUp()
        queue.async { _ = AppIndex.shared.all() }      // warm the app-name index
    }

    var currentGeneration: Int {
        genLock.lock(); defer { genLock.unlock() }
        return generation
    }

    // MARK: ActionExecuting

    func execute(_ action: Action, context: ActionContext, completion: @escaping (ActionResult) -> Void) {
        let gen = currentGeneration
        queue.async {
            let start = nowMillis()
            self.serial += 1
            let mine = self.serial
            // Whole screen: what the AI works in must be visible, so the front is never handed back.
            let wholeScreen = WholeScreen.on
            let guardFront = context.mode == .background && !context.dryRun && Executor.mayStealFront(action) && !wholeScreen
            var userFront = guardFront ? RunningApps.frontmostPID() : nil
            // The app of an earlier step may have activated itself after the last check
            // (Finder opens a search window about half a second after ⌘F, measured): the
            // user's app is still the one to keep in front, not that app.
            if let u = userFront, let k = self.keepFront, k.target == u, nowMillis() - k.ended < Executor.keepFrontMillis,
               !Executor.userClicked(since: k.ended), RunningApps.app(k.user)?.isTerminated == false {
                userFront = k.user
            }
            if context.mode == .foreground || action.isSwitch || wholeScreen { self.keepFront = nil }     // the front changes on purpose
            let actedOn = context.targetPID ?? context.snapshot.map { $0.pid }
            var result: ActionResult
            // A window picture taken before this action is never served as fresh after it.
            let changesScreen = !context.dryRun && Executor.changesScreen(action)
            if changesScreen {
                ActionClock.touch()
                ScreenChange.markAction(stroke: action.isContinuous)   // "did the screen change after it?" (ControlModule.screenChangedSinceLastAction)
            }
            if gen != self.currentGeneration {
                result = ActionResult(ok: false, message: "Stopped before it ran.")
            } else {
                // Foreground: the real pointer glides to each target so the person can follow it
                // (background keeps its quick, put-back pointer steps instant).
                self.poster.glidesPointer = context.mode == .foreground
                result = self.run(action, Step(context: context, generation: gen, executor: self))
                self.poster.glidesPointer = false
                if gen != self.currentGeneration && result.ok {
                    result = ActionResult(ok: false, message: "Stopped.", fallback: result.fallback)
                }
            }
            if changesScreen {
                ActionClock.touch()
                ScreenChange.actionEnded()
            }
            // The app acted on (or just opened) is the one the live stream should show next.
            if !context.dryRun, let p = result.newTargetPID ?? context.targetPID, p > 0 { ControlRun.noteTarget(p) }
            if let u = userFront, let t = actedOn, t != u, result.fallback == nil {
                if self.giveFrontBack(to: u, from: t) { result.message += " (\(RunningApps.name(of: u)) was kept in front.)" }
                // Apps also activate a moment later (a close-confirmation sheet, a new
                // search window): check again for a few seconds, between actions (this
                // queue is serial), until a later action takes over the watch.
                // A real click since then means the user may have picked that app: leave it.
                self.keepFront = (u, t, nowMillis(), mine)
                for delay in [0.35, 0.8, 1.5, 2.5, 4.0] {
                    self.queue.asyncAfter(deadline: .now() + delay) {
                        guard gen == self.currentGeneration, let k = self.keepFront, k.id == mine,
                              !Executor.userClicked(since: k.ended) else { return }
                        _ = self.giveFrontBack(to: u, from: t)
                    }
                }
            } else if guardFront {
                // The user works in the target app itself, or a fallback step managed the
                // front (a right-click keeps its menu's app in front): stop watching.
                self.keepFront = nil
            }
            result.millis = nowMillis() - start
            Log.info("\(context.dryRun ? "dry " : "")\(context.mode.rawValue) \(Executor.logName(action)) -> "
                     + "\(result.ok ? "ok" : "FAILED") \(Int(result.millis)) ms\(Executor.holdsWords(action) ? "" : ": \(result.message)")"
                     + (result.fallback.map { " [fallback: \($0)]" } ?? ""), "control")
            DispatchQueue.main.async { completion(result) }
        }
    }

    func cancelAll() {
        genLock.lock()
        generation += 1
        genLock.unlock()
        poster.releaseAll()
    }

    // MARK: Dispatch

    private func run(_ action: Action, _ s: Step) -> ActionResult {
        switch action {
        case .open(let name): return open(name, s)
        case .switchTo(let name): return switchTo(name, s)
        case .quit(let name): return quit(name, s)
        case .press(let n): return press(n, s)
        case .typeInto(let n, let text): return typeInto(n, text, s)
        case .type(let text): return typeText(text, s)
        case .key(let combo): return key(combo, s)
        case .click(let point, let button, let count): return click(point, button, count, s)
        case .scroll(let dir, let amount, let n): return scroll(dir, amount, n, s)
        case .wait(let seconds): return wait(seconds, s)
        case .look: return ActionResult(ok: true, message: "I'll look at the screen next.")
        case .lookFiles(let spec, let from):
            let (sheet, problem) = ContactSheet.make(spec, from: from)
            guard let s = sheet else { return ActionResult(ok: false, message: "Couldn't show the pictures: \(problem ?? "unknown reason")") }
            return ActionResult(ok: true, message: "Showing \(s.shown) of \(s.total) pictures, lettered A-\(Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")[s.shown - 1])",
                                verified: true, output: s.legend, image: s.jpeg)
        case .say(let text): return ActionResult(ok: true, message: text)
        case .done(let summary): return ActionResult(ok: true, message: summary ?? "Done.")
        case .system(let a): return system(a, s)
        case .drag(let points, let button): return drag(points, button, s)
        case .draw(let shape): return draw(shape, s)
        case .mouse(let phase, let point): return mouse(phase, point, s)
        case .watch(let seconds): return watch(seconds, s)
        case .shell(let command): return shell(command, s)
        case .menu(let path): return menu(path, s)
        // The brain does these itself (VeloDiveBrain/FileCommands.swift).
        case .findFiles, .readFile: return ActionResult(ok: false, message: "Files are looked up by the brain.")
        }
    }

    private func wait(_ seconds: Double, _ s: Step) -> ActionResult {
        let t = max(0, min(5, seconds.isFinite ? seconds : 0))
        if s.dryRun { return ActionResult(ok: true, message: "Would wait \(Executor.secs(t)).") }
        let end = Date().addingTimeInterval(t)
        while Date() < end {
            if s.cancelled { return ActionResult(ok: false, message: "Stopped.") }
            usleep(20_000)
        }
        return ActionResult(ok: true, message: "Waited \(Executor.secs(t)).")
    }

    private func system(_ a: SystemAction, _ s: Step) -> ActionResult {
        switch a {
        case .volumeUp: return SystemControls.changeVolume(up: true, dryRun: s.dryRun)
        case .volumeDown: return SystemControls.changeVolume(up: false, dryRun: s.dryRun)
        case .mute: return SystemControls.toggleMute(dryRun: s.dryRun)
        case .soundOff: return SystemControls.toggleMute(to: true, dryRun: s.dryRun)
        case .soundOn: return SystemControls.toggleMute(to: false, dryRun: s.dryRun)
        case .pause:
            // Only one key for both: with nothing playing it would start the music.
            guard SystemControls.isPlaying() == true else {
                return ActionResult(ok: false, message: "no app is playing sound on this Mac as far as VeloDive can tell; it may play on another speaker. Press play/pause only if the screen shows something playing")
            }
            return system(.playPause, s)
        case .playPause, .nextTrack, .previousTrack:
            let (key, what) = a == .playPause ? (16, "play/pause") : a == .nextTrack ? (17, "next track") : (18, "previous track")
            if s.dryRun { return ActionResult(ok: true, message: "Would press the \(what) media key.") }
            if let denied = needsAccessibility() { return denied }
            let ok = SystemControls.mediaKey(key)
            return ActionResult(ok: ok, message: ok ? "Pressed \(what)." : "Couldn't send the \(what) key.")
        case .screenshot: return SystemControls.saveScreenshot(dryRun: s.dryRun, cancelled: { s.cancelled })
        case .showDesktop: return SystemControls.showDesktop(dryRun: s.dryRun)
        case .missionControl: return SystemControls.missionControl(dryRun: s.dryRun)
        }
    }

    /// Everything but talking, waiting and looking may change what is on screen.
    static func changesScreen(_ a: Action) -> Bool {
        switch a {
        case .say, .done, .look, .wait: return false
        default: return true
        }
    }

    // MARK: Where VeloDive acts (for the app's on-screen AI cursor)

    /// Posted on the main queue right before a pointer, press, type or scroll action, with
    /// userInfo ["x": Double, "y": Double (global points), "kind": "click"|"type"|"press"|"scroll"],
    /// so the app can draw its own cursor there (background mode never moves the real one).
    static let actionTargetNotification = Notification.Name("VeloDiveActionTarget")

    func indicate(_ p: CGPoint?, _ kind: String, _ s: Step) {
        guard let p = p, !s.dryRun, p.x.isFinite, p.y.isFinite else { return }
        let info: [String: Any] = ["x": Double(p.x), "y": Double(p.y), "kind": kind, "background": s.background]
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Executor.actionTargetNotification, object: nil, userInfo: info)
        }
    }

    /// The middle of the part of `frame` that is on screen inside the app's front window (a
    /// text view can be far taller than its window).
    func visibleMiddle(_ frame: CGRect?, pid: pid_t, _ s: Step) -> CGPoint? {
        guard var r = frame, r.width >= 1, r.height >= 1 else { return nil }
        let win = (s.context.snapshot?.pid == pid ? s.context.snapshot?.windowFrame : nil)
            ?? WindowList.mainWindowFrame(pid: pid, in: WindowList.read())
        if let w = win {
            let i = r.intersection(w)
            if !i.isNull, i.width >= 1, i.height >= 1 { r = i }
        }
        let d = r.intersection(Displays.desktopBounds())
        if !d.isNull, d.width >= 1, d.height >= 1 { r = d }
        return CGPoint(x: r.midX, y: r.midY)
    }

    // MARK: Keeping the user's app in front (background mode)

    /// Actions after which the target app may activate itself (a press that opens a
    /// sheet, ⌘W asking to save). open/switch/quit change the front on purpose.
    static func mayStealFront(_ a: Action) -> Bool {
        switch a {
        case .press, .typeInto, .type, .key, .click, .scroll: return true
        default: return false
        }
    }

    /// True when the user pressed a real mouse button after `t` (nowMillis). The HID
    /// state counts hardware events; our own clicks only happen inside actions.
    static func userClicked(since t: Double) -> Bool {
        let secs = min(CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .leftMouseDown),
                       CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .rightMouseDown))
        return nowMillis() - secs * 1000 > t
    }

    /// If the app we acted on took the front from `user` during a background action, give
    /// it back (only that app: if the user switched to some other app, leave it). Returns
    /// true when it did.
    private func giveFrontBack(to user: pid_t, from target: pid_t) -> Bool {
        guard RunningApps.frontmostPID() == target, RunningApps.app(user)?.isTerminated == false else { return false }
        Log.info("\(RunningApps.name(of: target)) took the front during a background action; giving it back to \(RunningApps.name(of: user))", "control")
        return RunningApps.activate(user, wait: 0.4)
    }

    // MARK: Helpers shared by the action files

    /// The app keys and text go to: the explicit target, else the snapshot's app, else the
    /// frontmost app (never VeloDive). Explicit only: never "the app last pointed at".
    func targetPID(_ s: Step) -> pid_t? {
        if let t = s.context.targetPID, t > 0, RunningApps.app(t) != nil { return t }
        if let p = s.context.snapshot?.pid, p > 0, RunningApps.app(p) != nil { return p }
        return RunningApps.frontmostPID()
    }

    /// Accessibility is required for AX actions and for posting events at all.
    func needsAccessibility() -> ActionResult? {
        if AXIsProcessTrusted() { return nil }
        return ActionResult(ok: false, message: "VeloDive can't press buttons or type yet. Turn on VeloDive in System Settings › Privacy & Security › Accessibility.")
    }

    static func secs(_ t: Double) -> String { t == t.rounded() ? "\(Int(t)) s" : String(format: "%.1f s", t) }

    static func quoted(_ s: String) -> String { "“\(s.count > 50 ? String(s.prefix(50)) + "…" : s)”" }

    /// Element name for messages: `button “Send” (#4)`.
    static func describe(_ el: UIElement) -> String {
        return el.title.isEmpty ? "\(el.role) #\(el.index)" : "\(el.role) \(quoted(el.title)) (#\(el.index))"
    }

    /// Action names for the log: never the typed text (it may be private).
    /// The log never holds the name of a file, or what is typed.
    static func holdsWords(_ a: Action) -> Bool {
        switch a {
        case .open(let x): return x.hasPrefix("$") || x.hasPrefix("file:") || !x.contains("://") && FileKind.of(ending: (x as NSString).pathExtension) != .other || x.hasPrefix("/") || x.hasPrefix("~") || x.hasPrefix("mailto:") || x.contains("://mail.")
        case .typeInto, .type, .shell, .lookFiles, .findFiles, .readFile: return true
        default: return false
        }
    }

    static func logName(_ a: Action) -> String {
        switch a {
        case .open(let x) where holdsWords(a): return x.hasPrefix("mailto:") || x.contains("://mail.") ? "open an email" : "open a file"
        case .shell(let l): return "run (\(l.count) chars)"
        case .lookFiles: return "look at pictures"
        case .findFiles: return "find files"
        case .readFile: return "read a file"
        case .typeInto(let n, let t): return "typeInto #\(n) (\(t.count) chars)"
        case .type(let t): return "type (\(t.count) chars)"
        case .say: return "say"
        default: return "\(a)"
        }
    }
}

/// Per-action state handed to every helper.
struct Step {
    let context: ActionContext
    let generation: Int
    unowned let executor: Executor

    var cancelled: Bool { executor.currentGeneration != generation }
    var dryRun: Bool { context.dryRun }
    var background: Bool { context.mode == .background }
}

private extension Action {
    var isSwitch: Bool {
        if case .switchTo = self { return true }
        return false
    }
}
