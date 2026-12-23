// The planner loop: snapshot -> prompt -> stream -> run each line the moment its newline
// arrives, strictly in order, one at a time, settling after each -> next turn. Loop rules
// from the brief (learned from Freefall's bugs): a rejected, refused or failed line ends the
// turn; nothing runs after `done`; a half line cut at the token limit is dropped; same
// commands with no change -> warn, third time -> stop; 3 useless turns -> stop; max turns.
// A line that opens or switches apps also ends the turn, so the next line is planned and
// safety-checked against the app it will really reach.

import Foundation
import AppKit
import CoreGraphics
import VeloDiveShared

/// What a turn waits for before asking the model: the elements and (maybe) the picture.
final class TurnInputs {
    var snap: ScreenSnapshot?
    var shot: Screenshot?
    var shotDone = false
    var started = false
    /// First turn, and the request names another app than the one shown: no element list and
    /// no picture of the shown app (PlannerPrompt.namedOtherApp).
    var namedApp: String?
}

/// One planner turn's progress.
final class TurnState {
    let number: Int
    let snapshot: ScreenSnapshot
    let screenshot: Screenshot?
    /// Screen sharing: the picture came because it comes every turn (not after `look`).
    let sharing: Bool
    var requestAt: Double
    let maxTokens: Int
    var splitter = LineSplitter()
    var queue: [(line: String, cmd: PlannerCommand)] = []
    /// One action per turn: this reply's action has been taken; nothing after it is read, except
    /// one follow-up line (followUp): `key enter` right after typing (VeloDive checks the text is in
    /// the field before pressing it), or `waitfor <words>` right after any action.
    var actionTaken = false
    enum FollowUp { case none, afterTyping, afterAction }
    var followUp: FollowUp = .none
    /// Lines read while a follow-up could still come (bounded).
    var followUpSkipped = 0
    /// The typing this turn showed up in its field (read back, or seen in the facts).
    var typedConfirmed: Bool?
    /// The windows on screen when this turn's screen was read: an action that points at the
    /// screen is refused (nothing sent) when a new window appeared since.
    var windowsAtRead = Set<Int>()
    /// Lines of this turn refused before anything was sent (safe to try another way).
    var refusedBeforeSending = 0
    /// The turn's action, as written (a waitfor can't follow one that opens or switches apps).
    var firstActing: PlannerCommand?
    /// The model's "check wrong" this turn was overruled by VeloDive's own check of the same fact.
    var verdictContradicted = false
    /// This reply waited (wait N): progress of its own, not a useless reply.
    var waited = false
    var busy = false
    var closed = false          // no more lines will run this turn
    var streamDone = false
    var ended = false
    var gotFirstToken = false
    var modelLines: [String] = []   // every non-empty line the model wrote (for logs)
    var acted: [String] = []        // lines that ran an action
    var actionCount = 0
    var refused = 0
    var rejected = 0
    var said: [String] = []
    /// A `say` was just read: the lines after it are the rest of the answer (AgentRun.continuesAnswer).
    var saying = false
    var sayTail: [String] = []
    /// A `type` for a box of several lines (an email, a document): the lines after it are more of that text
    /// (AgentRun.continuesText), and it goes in whole once the next command or the end of the reply is there.
    /// Run line by line, every email came out as "Hi," (23 Dec 2026).
    var typing: [String]?
    var doneSummary: String??       // set when `done` was accepted
    var looked = false
    /// Every action this turn reported itself verified (read back / saw the change).
    var allVerified = true
    /// The actions that came back without verified == true, in order (what a quick re-read
    /// after `done` has to confirm instead of a whole look turn).
    var unconfirmed: [Action] = []
    /// Some line of this turn put text somewhere (its field's value is expected to change).
    var typed = false
    /// The line that opened or switched apps. After it only `done` (when believable) and
    /// `say` may run in this turn: anything else was planned against the old app.
    var appChange: (line: String, action: Action, verified: Bool)?
    /// A line of this turn that changed the screen a lot (Return, ⌘N, pressing a button or
    /// link): after it the element numbers and the picture are old, so lines that point at
    /// #N or x y wait for the next turn. Keys and `type <text>` (into the focus) still run.
    var changedScreen: String?
    var ignoredProse = 0
    var commandLines = 0        // command lines received this turn (for the prose cut)
    /// The request is for this other app and the shown app was not listed or pictured
    /// (PlannerPrompt.namedOtherApp): only opening, switching or quitting apps may run.
    var namedApp: String?
    var inThinking = false      // inside a <think>...</think> block (skipped like a fence)
    var error: String?
    /// The model's own format for this turn (ModelDialects.swift). VeloDive lines go through the
    /// line splitter and CommandParser; GUI-Owl and UI-TARS replies through `reader`.
    var profile: DialectProfile = .veloDiveLines
    var reader: DialectReader?

    /// A thinking model on a server whose template opens <think> in the prompt writes bare
    /// reasoning and then "</think>". Until the first command, lines that aren't commands
    /// are held (not rejected) in case that "</think>" is still coming.
    var mayThinkBare: Bool
    var held: [String] = []

    /// Where keyboard focus is now, as far as VeloDive knows: as read, on the element this
    /// turn typed into, or unknown (something was pressed or a key moved it).
    enum Focus { case asRead, element(Int), unknown }
    var focus: Focus = .asRead

    init(number: Int, snapshot: ScreenSnapshot, screenshot: Screenshot?, sharing: Bool = false, maxTokens: Int,
         mayThinkBare: Bool) {
        self.number = number
        self.snapshot = snapshot
        self.screenshot = screenshot
        self.sharing = sharing
        self.maxTokens = maxTokens
        self.mayThinkBare = mayThinkBare
        requestAt = nowMillis()
    }

    /// The turn's element table with focus as it stands after this turn's earlier lines.
    /// Safety and redaction judge the next line against this, not the turn's first read.
    var current: ScreenSnapshot {
        var s = focused
        // What was just typed is in the field already (an address, before the Return that opens it).
        if let t = lastTyped, let i = s.elements.firstIndex(where: { $0.index == t.into && !$0.isSecure }) { s.elements[i].value = t.text }
        return s
    }
    private var lastTyped: (into: Int, text: String)?

    private var focused: ScreenSnapshot {
        switch focus {
        case .asRead:
            return snapshot
        case .element(let n):
            var s = snapshot
            s.elements = s.elements.map { e in var e = e; e.focused = (e.index == n); return e }
            return s
        case .unknown:
            var s = snapshot
            s.elements = s.elements.map { e in var e = e; e.focused = false; return e }
            return s
        }
    }

    /// Updates `focus` after an action ran.
    func noteFocus(after a: Action) {
        switch a {
        case .typeInto(let n, let text):
            focus = .element(n)
            lastTyped = (n, text)
        case .type(let text):
            lastTyped = focused.elements.first { $0.focused }.map { ($0.index, text) }
        case .press(let n):
            if let e = snapshot.element(n), Safety.isTextInput(e.role) { focus = .element(n) } else { focus = .unknown }
        case .click(let p, _, _):
            if case .global(let x, let y) = p, let e = Safety.element(at: CGPoint(x: x, y: y), in: snapshot),
               Safety.isTextInput(e.role) {
                focus = .element(e.index)
            } else {
                focus = .unknown
            }
        case .key(let k):
            if !TurnState.keyKeepsFocus(k) { focus = .unknown }
        case .open, .switchTo, .quit, .system:
            focus = .unknown
        default:
            break
        }
    }

    /// Editing keys that never move focus to another element.
    static func keyKeepsFocus(_ combo: String) -> Bool {
        let keys = KeyCombo.parts(combo)
        let editing: Set<String> = ["delete", "forwarddelete", "left", "right", "up", "down", "home", "end", "space"]
        if keys.count == 1, let k = keys.first { return editing.contains(k) || k.count == 1 }
        let clipboard: [Set<String>] = [["cmd", "a"], ["cmd", "c"], ["cmd", "v"], ["cmd", "x"], ["cmd", "z"],
                                        ["cmd", "shift", "z"], ["shift", "left"], ["shift", "right"],
                                        ["option", "delete"], ["option", "left"], ["option", "right"]]
        return clipboard.contains(keys)
    }
}

extension AgentRun {
    // MARK: - Starting a turn

    func nextTurn() {
        guard !finished else { return }
        // The planner is writing the steps (one short call): the first clicker turn waits for them.
        if planPending {
            whenPlanReady { [weak self] in self?.nextTurn() }
            return
        }
        // The reply ended with the mouse button still down (its mouseup was cut, refused or never
        // written): let go there before looking, and tell the model.
        if let held = mouseHeldAt {
            mouseHeldAt = nil
            feedback.append("The mouse button was still down when your reply ended, so VeloDive let go of it. "
                            + "Write mousedown, mousemove and mouseup in ONE reply, or use drag / draw for a whole stroke.")
            let ctx = ActionContext(mode: config.mode, snapshot: nil, screenshot: nil, targetPID: targetPID, dryRun: config.dryRun)
            executor.execute(.mouse(.up, held), context: ctx) { [weak self] _ in
                DispatchQueue.main.async { self?.nextTurn() }
            }
            return
        }
        // The 5-second watch: when one picture after the last action can't show what happened,
        // wait until 5 s of pictures exist; the turn then carries them as a second picture.
        if !watchWaited, pendingWatch == nil, let w = watchTrigger() {
            pendingWatch = w
            let wait = w.waitUntil - nowMillis()
            if wait > 200 {
                watchWaited = true
                emit(.thinking("Watching the screen"))
                Log.info("turn \(turnNumber + 1): watching the screen \(Int(wait)) ms more (\(w.why))", "brain")
                DispatchQueue.main.asyncAfter(deadline: .now() + wait / 1000) { [weak self] in
                    guard let self = self, !self.finished else { return }
                    self.nextTurn()
                }
                return
            }
        }
        watchWaited = false
        if pendingWatch != nil, config.vision != nil, config.useVision { needLook = true }
        turnNumber += 1
        // No turn limit (21 Dec 2026, the user: "there should be no limit"): a run goes on until
        // it's done or the person stops it (Stop, "stop", Esc twice). It stops by itself only when
        // it's stuck: six turns in a row whose actions changed nothing on screen.
        if lookedEnough {
            Log.info("turn \(turnNumber): only listed files for \(lookingTurns) turns; stopping", "brain")
            finish(false, "Stopped: I looked through files for \(lookingTurns) steps in a row and got no further.")
            return
        }
        if turnNumber - lastProgressTurn > AgentRun.stuckTurns {
            Log.info("turn \(turnNumber): nothing changed for \(AgentRun.stuckTurns) turns; stopping", "brain")
            finish(false, "Stopped: nothing changed for \(AgentRun.stuckTurns) steps"
                   + (plan.map { " (stuck at step \(min($0.current + 1, $0.steps.count)) of \($0.steps.count): \(TaskPlan.goal($0.currentStep ?? ""))" } ?? "") + ".")
            return
        }
        if circleSteps >= AgentRun.circleLimit {
            Log.info("turn \(turnNumber): the same steps came round again on the same screens\(circleTold >= 2 ? "; stopping" : "")", "brain")
            if circleTold >= 2 {
                finish(false, "Stopped: the same steps kept leading back to the same screen" + (lastActed.map { " (last: \($0.line))" } ?? "") + ".")
                return
            }
            circleTold += 1
            circleSteps = 0
            lap = []
            feedback.append("You are going in a circle: the same steps came round again on exactly the same screens and led back "
                            + "here. Unless each round really does the next item of the job, that way is closed: don't open or press those again. "
                            + "Reach the goal another way (another app, the website in the browser, a run line). "
                            + "If only the person can unblock it, write say with what blocks you in plain words.")
        }
        turnStartedAt = nowMillis()
        let fresh = handoverSnapshot.flatMap { nowMillis() - $0.timestamp < 1500 ? $0 : nil }
        handoverSnapshot = nil
        let visionReady = config.vision != nil && config.useVision
        // The run's very first look (before any feedback, like "Screen Recording is off", is added).
        let firstLook = turnNumber == 1 && history.isEmpty && feedback.isEmpty && fresh == nil && !needLook
        if needLook && !visionReady {
            feedback.append("look is not available: no model that can see is set up. Use the element list.")
        }
        // Screen sharing (computer use): a fresh picture of the target window every turn. When
        // needed: only after `look`. Either way it is taken while the elements are read.
        // "Only when needed": a picture still comes on the first turn and after a step whose result
        // the elements and VeloDive's checks can't show (a click, a key, an app or page change, a
        // failure); after typing or scrolling the facts and the check say enough.
        let sharing = visionReady && (config.screenSharing || pictureNeededNow()) && pictureAllowed()
        let inputs = TurnInputs()
        // "write I am Ali in TextEdit" with Claude in front: the first turn only has to open
        // TextEdit, so Claude's elements and picture (~1,500 tokens, ~1 s before the first
        // token) are left out, and its elements aren't even read (~200 ms for a big app).
        var bare: ScreenSnapshot?
        if firstLook, let pid = capturePID(nil), let app = NSRunningApplication(processIdentifier: pid),
           let shown = app.localizedName {
            inputs.namedApp = PlannerPrompt.namedOtherApp(config.text, shownApp: shown)
            if inputs.namedApp != nil { bare = AgentRun.bareSnapshot(app) }
        }
        let early = inputs.namedApp == nil && (sharing || (visionReady && needLook && pictureAllowed()))
        needLook = false
        let shotPID = early ? capturePID(fresh) : nil
        let go: () -> Void = { [weak self] in
            guard let self = self, !self.finished, !inputs.started, let snap = inputs.snap,
                  shotPID == nil || inputs.shotDone else { return }
            inputs.started = true
            self.judgeScreenChange(inputs.shot) { [weak self] screenChanged in
                guard let self = self, !self.finished else { return }
                self.inputsReady(snap, inputs.shot, shotPID: shotPID, wantedPicture: early, sharing: sharing,
                                 visionReady: visionReady, namedApp: inputs.namedApp, screenChanged: screenChanged)
            }
        }
        let ts = nowMillis()
        if let snap = fresh ?? bare {
            inputs.snap = snap
        } else {
            readScreen { [weak self] snap in
                guard let self = self, !self.finished else { return }
                self.emit(.timing("snapshot", nowMillis() - ts))
                inputs.snap = snap
                go()
            }
        }
        if let pid = shotPID {
            // The visual settle after the last action already took this window's picture, once
            // it stopped changing: no second capture.
            if let settled = settledShot, settled.pid == pid, nowMillis() - settled.at < 2500,
               wantsWholeScreen == WholeScreen.isWholeDisplay(settled.shot.globalFrame) {
                settledShot = nil
                emit(.timing("screenshot", 0))
                Log.debug("turn picture from the settle, \(Int(nowMillis() - settled.at)) ms old", "brain")
                inputs.shot = settled.shot
                inputs.shotDone = true
            } else {
                settledShot = nil
                takePicture(pid) { shot in
                    inputs.shot = shot
                    inputs.shotDone = true
                    go()
                }
            }
        }
        go()
    }

    /// When the next turn should see the seconds after the last action, not just one picture:
    /// the model asked (`watch`), the screen was still changing when the turn began, or two actions
    /// in a row changed nothing. At most once every three turns unless asked.
    private func watchTrigger() -> AgentRun.PendingWatch? {
        // GUI-Owl and UI-TARS are asked in their own one-picture format: no second picture there.
        let ownFormat = config.vision.map { DialectProfile.forModel($0.model.name).dialect != .veloDiveLines } ?? true
        guard let watcher = ScreenWatch.shared, config.vision != nil, config.useVision, !config.dryRun, !ownFormat else {
            watchAsked = nil
            return nil
        }
        if let since = watchAsked {
            watchAsked = nil
            return AgentRun.PendingWatch(since: since, waitUntil: 0, why: "You asked to watch the screen.")
        }
        guard lastActionAt > 0, lastActionTurn == turnNumber, turnNumber - lastWatchTurn > 2 else { return nil }
        let m = watcher.motion(since: lastActionAt)
        guard m.frames >= 2 else { return nil }
        let full = lastActionAt + 5000
        let pid = targetPID ?? snapshot?.pid
        // "Still changing" is motion AFTER the action's own effect: the settle waited its whole time
        // without the window going quiet, or (no settle) two changes in a row after the action ended.
        // The effect itself (a menu opening after a click, a stroke being drawn) is not "kept changing"
        // (live: a click that opened a panel cost a 4 s watch and 18 s more model time).
        let stillMoving: Bool
        if let quiet = lastSettleQuiet {
            stillMoving = !quiet && m.changes >= 1
        } else {
            let after = watcher.motion(since: lastActionEndedAt)
            stillMoving = after.lastChanged && after.changes >= 2
        }
        if stillMoving && (pid == nil || pid != alwaysMovingPID) {
            return AgentRun.PendingWatch(since: lastActionAt, waitUntil: full, why: "The screen kept changing after your last action.")
        }
        if m.changes == 0, turnNumber >= 2, lastProgressTurn < turnNumber {
            return AgentRun.PendingWatch(since: lastActionAt, waitUntil: full,
                                         why: "Your last two actions showed no change, so VeloDive watched the screen for a few seconds after the last one.")
        }
        return nil
    }

    /// The elements (and the picture, when one was wanted) are in: check progress and ask.
    private func inputsReady(_ snap: ScreenSnapshot, _ earlyShot: Screenshot?, shotPID: pid_t?, wantedPicture: Bool,
                             sharing: Bool, visionReady: Bool, namedApp: String?, screenChanged: Bool? = nil) {
        // The front app may have changed while it was read: judge the app that was read.
        var named = namedApp
        if named != nil, !snap.appName.isEmpty {
            named = PlannerPrompt.namedOtherApp(config.text, shownApp: snap.appName)
        }
        var wantedPicture = wantedPicture
        if namedApp != nil && named == nil {
            wantedPicture = sharing   // after all it is about the app shown: picture it as usual
        }
        let nearlyEmpty = !snap.axAvailable || snap.elements.count < 3
        checkProgress(snap, pictured: wantedPicture && nearlyEmpty, screenChanged: screenChanged)
        guard !finished else { return }
        snapshot = snap
        // Code checks the last action against the new screen (what changed, did it do what it
        // should) and ticks off a plan step whose end state just came true.
        judgeLastAction(snap, screenChanged: screenChanged)
        if let facts = turnFacts, autoStepCheck(snap, facts) {
            Log.info("turn \(turnNumber): the step was ticked off by code; this turn works on step \((plan?.current ?? 0) + 1)", "brain")
        }
        let pid = snap.pid > 0 ? snap.pid : shotPID
        // A picture of another app than the one whose elements were read (the front app
        // changed in between, or no pid was known): take the right one.
        let stale = earlyShot != nil && pid != nil && pid != shotPID
        let wantNow = named == nil
            && ((wantedPicture && (earlyShot == nil && shotPID == nil || stale))
                || (!wantedPicture && visionReady && nearlyEmpty && pictureAllowed()))
        if wantNow, let p = pid {
            takePicture(p) { [weak self] shot in
                guard let self = self, !self.finished else { return }
                self.planGate(snap, shot) { [weak self] shot in
                    guard let self = self, !self.finished else { return }
                    self.ask(snap, shot, sharing: sharing, namedApp: nil)
                }
            }
            return
        }
        if let other = named {
            Log.info("turn \(turnNumber): the request is for \(other), not \(snap.appName): "
                     + "no element list or picture of \(snap.appName)", "brain")
        }
        let shotNow = named == nil ? earlyShot : nil
        // Interruptions (a new window, a dialog, a failure, the clicker stuck) go to the planner first.
        planGate(snap, shotNow) { [weak self] shot in
            guard let self = self, !self.finished else { return }
            self.ask(snap, named == nil ? shot : nil, sharing: sharing, namedApp: named)
        }
    }

    /// The shown app without its elements (name, pid, the other running apps): all a first turn
    /// needs when the request is about another app (namedOtherApp).
    static func bareSnapshot(_ app: NSRunningApplication) -> ScreenSnapshot {
        let me = getpid()
        let others = NSWorkspace.shared.runningApplications.compactMap { a -> String? in
            guard a.activationPolicy == .regular, !a.isTerminated, a.processIdentifier != app.processIdentifier,
                  a.processIdentifier != me else { return nil }
            return a.localizedName
        }
        return ScreenSnapshot(timestamp: nowMillis(), appName: app.localizedName ?? "", bundleID: app.bundleIdentifier,
                              pid: app.processIdentifier, windowTitle: nil, windowFrame: nil, elements: [],
                              truncated: false, axAvailable: AXIsProcessTrusted(), screenFrame: .zero, readMillis: 0,
                              otherApps: others)
    }

    /// takePicture for the planner (AgentPlan.swift).
    func takeTurnPicture(_ pid: pid_t, _ done: @escaping (Screenshot?) -> Void) {
        takePicture(pid, done)
    }

    /// The picture of one app's window (even behind other windows), or nil. Counts failures:
    /// Screen Recording off, or 3 failures in a row, turns pictures off for the run.
    private func takePicture(_ pid: pid_t, _ done: @escaping (Screenshot?) -> Void) {
        let t = nowMillis()
        let size = config.imageSize
        let whole = wantsWholeScreen
        AgentRun.once(within: 3, fallback: nil, { finishOnce in
            // Whole screen: Control's window picture IS the whole display the app is on (live
            // frames when the stream runs). A reader that still gives a window gets one region
            // capture of that display instead (VeloDive's own windows are left out of both).
            self.screen.windowScreenshot(pid: pid, maxLongEdge: size) { shot in
                guard whole, shot == nil || !WholeScreen.isWholeDisplay(shot!.globalFrame) else { finishOnce(shot); return }
                self.screen.screenshot(region: WholeScreen.display(for: pid), maxLongEdge: size) { full in finishOnce(full ?? shot) }
            }
        }) { [weak self] (shot: Screenshot?) in
            guard let self = self, !self.finished else { return }
            self.emit(.timing("screenshot", nowMillis() - t))
            if let s = shot {
                self.captureFailures = 0
                Log.debug("turn picture \(s.pixelWidth)x\(s.pixelHeight) \(s.jpeg.count / 1024) KB in \(Int(nowMillis() - t)) ms", "brain")
            } else {
                self.captureFailures += 1
                if !AgentRun.screenRecordingAllowed() {
                    self.sharingOff = "Screen Recording is off"
                    self.feedback.append("There is no picture: Screen Recording is off for VeloDive. Use the element list.")
                } else {
                    if self.captureFailures >= 3 { self.sharingOff = "pictures keep failing" }
                    self.feedback.append("The picture couldn't be taken this turn. Use the element list.")
                }
            }
            done(shot)
        }
    }

    /// "Only when needed" (Settings.screenSharing .whenNeeded): this turn needs a picture.
    func pictureNeededNow() -> Bool {
        guard turnNumber > 1, let last = lastActed, !lastActionFailed else { return true }
        switch last.action {
        case .type(let s), .typeInto(_, let s): return s.hasSuffix("\n")
        case .scroll, .wait, .say, .done, .look: return false
        default: return true
        }
    }

    /// Settings.screenScope == .wholeScreen: the turn's picture is the whole display.
    var wantsWholeScreen: Bool { return config.screenScope == .wholeScreen }

    /// Pictures can be taken: Screen Recording is on and they haven't kept failing.
    func pictureAllowed() -> Bool {
        guard sharingOff == nil else { return false }
        if !AgentRun.screenRecordingAllowed() {
            sharingOff = "Screen Recording is off"
            feedback.append("There is no picture: Screen Recording is off for VeloDive. Use the element list.")
            return false
        }
        return true
    }

    static func screenRecordingAllowed() -> Bool {
        return CGPreflightScreenCaptureAccess()
    }

    /// The app whose window to picture: the one the elements will be read from (the app being
    /// worked in, in background mode; else the front app).
    func capturePID(_ fresh: ScreenSnapshot?) -> pid_t? {
        if let s = fresh, s.pid > 0 { return s.pid }
        if !followsFront, let t = targetPID, t > 0,
           let app = NSRunningApplication(processIdentifier: t), !app.isTerminated {
            return t
        }
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid() {
            return front.processIdentifier
        }
        return nil
    }

    /// True when the picture is one of the app's windows; false when the app had no window
    /// and the screen was taken instead.
    static func pictureIsWindow(_ shot: Screenshot, pid: pid_t) -> Bool {
        guard pid > 0, let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return true }
        let f = shot.globalFrame
        return list.contains { w in
            guard (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b) else { return false }
            if abs(r.minX - f.minX) <= 2 && abs(r.minY - f.minY) <= 2
                && abs(r.width - f.width) <= 2 && abs(r.height - f.height) <= 2 { return true }
            // Control's picture can be the main window plus menus/popups over and around it:
            // the region is a little larger than the window but still that app's window.
            return r.width >= 200 && r.height >= 120 && f.insetBy(dx: -2, dy: -2).contains(r)
                && r.width * r.height >= 0.6 * f.width * f.height
        }
    }

    /// Compares the new screen with the last one: no-change feedback and the repeat guard.
    /// `pictured`: the app shows (almost) no elements and a picture comes with this turn, so
    /// the element list can't tell whether anything changed: the model judges from the picture.
    /// `screenChanged` (whole screen, judgeScreenChange): something on the screen changed after the
    /// step even though no element of the app in front did (a menu-bar, Dock or other-app click),
    /// so "No visible change" would be wrong. The repeat guard still goes by the element list.
    private func checkProgress(_ snap: ScreenSnapshot, pictured: Bool = false, screenChanged: Bool? = nil) {
        let sig = AgentRun.signature(snap)
        let changed = lastSignature.map { $0 != sig } ?? true
        // "No change" only when the picture really didn't change: on the whole screen the element list
        // misses a Finder file turning blue, a menu opening or another app's window (live: a file got
        // selected, the feedback said "No visible change", and the model clicked it again and again).
        // The "nothing changed" note itself comes from judgeLastAction (ChangeSummary and
        // ResultCheck), with what did change when something did.
        if let line = changeExpectedAfter, !changed, !pictured {
            if screenChanged == true {
                Log.info("“\(lineForLog(line))”: no element of \(snap.appName.isEmpty ? "the app in front" : snap.appName) changed, "
                         + "but the screen did", "brain")
            } else {
                Log.info("“\(lineForLog(line))”: no element changed\(screenChanged == nil && wantsWholeScreen ? " (screen change unknown)" : "")", "brain")
            }
        }
        if changeExpectedAfter != nil { notePlanProgress(changed: changed, screenChanged: screenChanged) }
        changeExpectedAfter = nil
        changeSince = nil
        lastSignature = sig
        if repeatStreak >= 1 && (changed || screenChanged == true) { repeatStreak = 0 }
        if repeatStreak >= 2, plan.map({ !$0.finishedAll }) == true, planCallsLeft > 0 {
            // With a plan the planner looks first (it may change the step) instead of giving up.
            repeatStreak = 0
            pendingReplan = "The clicking model repeated the same actions with no effect: "
                + PlannerPrompt.clip(previousActed.joined(separator: "; "), 120)
        } else if repeatStreak >= 2 {
            finish(false, "Stopped: it kept trying the same thing with no effect.")
        } else if repeatStreak == 1 && !changed {
            feedback.append(screenChanged == true
                ? "You wrote the same commands as last turn, and the screen changed after them: they went in. If the request is done, finish; otherwise do something different."
                : "You wrote the same commands as last turn and nothing changed. Do something different, or say what is blocking you.")
        }
    }

    /// The new screen against the one the last action was planned on: reads this turn's facts,
    /// then puts what changed and VeloDive's verdict on that action at the top of the feedback
    /// (AgentChecks.swift). Once per action.
    private func judgeLastAction(_ snap: ScreenSnapshot, screenChanged: Bool?) {
        let facts = config.dryRun ? [] : (AgentRun.factsProvider?(targetPID ?? snap.pid) ?? [])
        turnFacts = facts
        // Every turn and both reply formats (dialect turns never ran ask()): checks and refusals
        // judge this turn's facts, not an older turn's.
        lastFacts = facts
        factsTurn = turnNumber
        codeVerdict = nil
        guard let rec = lastActed, !lastActedJudged else { return }
        lastActedJudged = true
        let nearlyEmpty = !snap.axAvailable || snap.elements.count < 3
        let unsure = nearlyEmpty || (screenChanged == nil && wantsWholeScreen && AgentRun.isPointer(rec.action))
        var change = ChangeSummary.between(rec.before, snap, factsBefore: rec.factsBefore, factsAfter: facts,
                                           screenChanged: screenChanged, unsure: unsure)
        // The executor read the action's effect back (a scroll it measured, text it read back): it
        // went in, whatever the element list and the whole-screen picture say. Live 20 Dec: a
        // YouTube page in Edge, behind another window, scrolled 15 rows; the list (tabs only) and
        // the screen didn't show it, the model was told "Nothing changed" and scrolled twice more.
        let repeatedRun: Bool = {
            switch rec.action { case .shell, .lookFiles, .findFiles, .readFile: return lastShellRepeated; default: return false }
        }()
        if rec.result.verified == true, !change.changed, !repeatedRun {
            change = ChangeSummary.Result(
                text: "Your last action went in: VeloDive read its effect back (\(ChangeSummary.clip(rec.result.message, 140))). "
                    + "The element list may not show it (web page text often isn't listed); trust this over \"nothing changed\".",
                changed: true, sure: true, newFrontApp: change.newFrontApp)
        }
        if change.changed { lastProgressTurn = turnNumber }
        var top = [change.text]
        if let v = ResultCheck.judge(rec, after: snap, facts: facts, change: change, request: config.text) {
            codeVerdict = v
            // Text the check found missing or wrong may be typed again (the no-repeat rule is for
            // text that went in right).
            if v.passed == false, let key = AgentRun.repeatKey(rec.action, in: rec.before), key.hasPrefix("type:") { allowRetype(key) }
            codeChecks.append("\(rec.line): \(v.line)")
            if codeChecks.count > 6 { codeChecks.removeFirst(codeChecks.count - 6) }
            top.insert(v.line, at: 0)
            // A pointer-free click that surely changed nothing: that app ignores them. Control uses the
            // real pointer there from now on, and the same click may be tried again at once.
            if v.passed == false, change.sure, !change.changed, let pid = rec.result.pointerFreePID, case .click = rec.action {
                AgentRun.backgroundClickIgnored?(pid)
                let app = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "that app"
                if let key = AgentRun.repeatKey(rec.action, in: rec.before) {
                    if lastActionKey == key { lastActionKey = nil }
                    actionTrail.removeAll { $0.key == key }
                }
                lastClick = nil
                top.insert("\(app) ignored VeloDive's pointer-free click. The same click may be tried once more: it now uses the real pointer.", at: 1)
            }
            Log.info("turn \(turnNumber): \(forLog(v.line))", "brain")
        }
        Log.info("turn \(turnNumber): \(forLog(change.text))", "brain")
        feedback.insert(contentsOf: top, at: 0)
    }

    /// A typed text may go in once more (it didn't land right).
    private func allowRetype(_ key: String) {
        typedKeys.remove(key)
        if lastActionKey == key { lastActionKey = nil }
        actionTrail.removeAll { $0.key == key }
    }

    /// A click or press: where it lands decides what it does.
    static func isPointer(_ a: Action) -> Bool {
        switch a {
        case .press, .click, .drag, .draw, .mouse: return true
        default: return false
        }
    }

    /// Whole screen, after a step that should have changed something: did anything on the screen
    /// change since it ran? Control's signal when there is one (ScreenChangeSensing), else the
    /// step's picture against this turn's (PictureChange, off the main queue). nil = not asked or
    /// can't tell; then the element list alone decides, as before.
    private func judgeScreenChange(_ now: Screenshot?, _ done: @escaping (Bool?) -> Void) {
        guard changeExpectedAfter != nil, wantsWholeScreen, let since = changeSince else { done(nil); return }
        let region = now?.globalFrame ?? since.shot?.globalFrame ?? WholeScreen.display(for: snapshot?.pid)
        if let sensor = config.changes, let v = sensor.screenChanged(since: since.at, region: region) {
            Log.debug("screen changed since the step (Control): \(v)", "brain")
            done(v)
            return
        }
        guard let before = since.shot, let after = now, WholeScreen.isWholeDisplay(after.globalFrame) else { done(nil); return }
        let t0 = nowMillis()
        DispatchQueue.global(qos: .userInitiated).async {
            let v = PictureChange.changed(before, after)
            DispatchQueue.main.async {
                Log.debug("screen changed since the step (pictures): \(v.map { "\($0)" } ?? "can't tell") in \(Int(nowMillis() - t0)) ms", "brain")
                done(v)
            }
        }
    }

    /// Sends the turn to the model and starts streaming.
    private func ask(_ snap: ScreenSnapshot, _ shot: Screenshot?, sharing: Bool, namedApp: String?) {
        guard !finished else { return }
        // A turn with a picture goes to the model that can see.
        guard let client = (shot != nil ? config.vision : nil) ?? config.planner else {
            finish(false, AgentRun.noBrainMessage)
            return
        }
        // A picture turn for a model with its own trained format (GUI-Owl, UI-TARS) is asked
        // and read in that format; every other turn exactly as before (VeloDive command lines).
        if let shot = shot {
            let profile = DialectProfile.forModel(client.model.name)
            if profile.dialect != .veloDiveLines {
                pendingWatch = nil
                askInDialect(snap, shot, client: client, profile: profile, sharing: sharing)
                return
            }
        }
        var options = ChatOptions()
        options.maxTokens = PlannerPrompt.replyTokens(for: config.text)
        let shared = sharing && shot != nil
        let t = TurnState(number: turnNumber, snapshot: snap, screenshot: shot, sharing: shared, maxTokens: options.maxTokens,
                          mayThinkBare: client.model.thinking && client.model.server != .ollama)
        t.namedApp = namedApp
        t.windowsAtRead = Set(WindowWatch.list().map { $0.id })
        turn = t
        let tPrompt = nowMillis()
        // Facts come from the app the task works in (the one it opened or switched to), not
        // whatever is in front: live, the user typing in Claude made the facts describe Claude.
        // Read once a turn (judgeLastAction already read them for the checks).
        let currentFacts = turnFacts ?? (config.dryRun ? [] : (AgentRun.factsProvider?(targetPID ?? snap.pid) ?? []))
        turnFacts = nil
        lastFacts = currentFacts
        // Muse Glimmer reads again only what comes after the first change, and the picture is new
        // every turn: the how-to goes ahead of it (22 Dec 2026: about 5 s of reading saved a turn).
        let about = [config.text, plan?.currentStep ?? "", feedback.joined(separator: " "), history.suffix(2).joined(separator: " ")]
        let howToLead = Understand.leads(client) ? HowTo.block(for: about, keeping: &howTosRead).map { $0 + "\n\n" } ?? "" : ""
        let user = PlannerPrompt.userMessage(PlannerPrompt.Turn(
            request: config.text, mode: config.mode, snapshot: snap, history: history, feedback: feedback,
            turn: turnNumber, maxTurns: maxTurnsNow, screenshot: shot,
            visionAvailable: config.vision != nil && config.useVision,
            sharing: shared, pictureIsWindow: shot.map { AgentRun.pictureIsWindow($0, pid: snap.pid) } ?? true,
            namedApp: namedApp, wholeScreen: shot.map { WholeScreen.isWholeDisplay($0.globalFrame) } ?? false,
            plan: planBlock(), notes: notes,
            // Facts come from the app the task works in (the one it opened or switched to),
            // not whatever is in front: live, the user typing in Claude made Claude the front
            // app and the facts described Claude instead of TextEdit.
            facts: currentFacts,
            // What this turn is about decides which how-to entries come along: the request, the
            // step, and the last result ("Nothing moved in Edge" brings the scroll entry).
            howTo: howToLead.isEmpty ? HowTo.block(for: about) : nil,
            earlier: earlier, commandOutputs: commandOutputs, shownSteps: plan == nil ? shownSteps?.steps ?? [] : []))
        if !commandOutputs.isEmpty || pendingSheet != nil { shownOutputs = commandOutputs; shownSheet = pendingSheet }
        commandOutputs = []
        emit(.timing("prompt", nowMillis() - tPrompt))
        feedback = []
        var images = shot.map { [$0.jpeg] } ?? []
        var userText = user
        if let w = pendingWatch, shot != nil, let g = ScreenWatch.shared?.grid(since: w.since) {
            images.append(g.jpeg)
            userText += "\n\n" + AgentRun.watchNote(g, why: w.why)
            lastWatchTurn = turnNumber
            if g.frames >= 4 && g.changes >= g.frames - 2 { alwaysMovingPID = snap.pid }
            Log.info("turn \(t.number): watch picture, \(g.frames) frames over \(String(format: "%.1f", g.seconds)) s, "
                     + "\(g.changes) changed (\(w.why))", "brain")
        }
        pendingWatch = nil
        // look <folder>: the lettered thumbnails go with this turn (their names are under Command output).
        if let sheet = pendingSheet {
            images.append(sheet)
            userText += "\n\nThe second picture shows the pictures you asked to look at, each with a letter under it; "
                + "the letters and file names are under Command output. Move each one by its full name."
            Log.info("turn \(t.number): pictures sheet (\(sheet.count / 1024) KB) sent as a second picture", "brain")
        }
        pendingSheet = nil
        let messages = [ChatMessage(role: .system, text: PlannerPrompt.system),
                        ChatMessage(role: .user, text: userText, imagesJPEG: images, lead: howToLead)]
        emit(.thinking("Asking \(client.model.name)"))
        if let shot = shot {
            Log.info("turn \(t.number): \(shared ? "screen shared" : "looked"), picture \(shot.pixelWidth)x\(shot.pixelHeight) "
                     + "(\(shot.jpeg.count / 1024) KB) to \(client.model.name), ready \(Int(nowMillis() - turnStartedAt)) ms after the turn began", "brain")
            // The HUD shows the user what the AI is looking at (VeloDiveApp's AIViewFeed). The app
            // name only when the picture is that app's window; else the feed names it by frame.
            var info: [String: Any] = ["jpeg": shot.jpeg, "frame": NSValue(rect: shot.globalFrame)]
            if !WholeScreen.isWholeDisplay(shot.globalFrame) && AgentRun.pictureIsWindow(shot, pid: snap.pid) {
                info["app"] = snap.appName
                info["pid"] = NSNumber(value: snap.pid)
            }
            NotificationCenter.default.post(name: Notification.Name("VeloDiveAIView"), object: nil, userInfo: info)
        }
        logPrompt("turn \(t.number)", howToLead + user)
        stream = client.stream(messages: messages, options: options, onDelta: { [weak self, weak t] piece in
            DispatchQueue.main.async {
                guard let self = self, let t = t else { return }
                self.receive(piece, t)
            }
        }, completion: { [weak self, weak t] result in
            DispatchQueue.main.async {
                guard let self = self, let t = t else { return }
                self.streamEnded(result, t)
            }
        })
    }

    /// A picture turn in the model's own format: its trained prompt (no VeloDive system prompt),
    /// the picture smart-resized for it, and a reader that turns its reply into actions.
    private func askInDialect(_ snap: ScreenSnapshot, _ shot: Screenshot, client: LLMClient, profile: DialectProfile,
                              sharing: Bool) {
        // A joined cut-off request's steps come first, marked, so GUI-Owl and UI-TARS see them too.
        let carried = earlier.map { "(before the person added to the request) " + $0 }
        var text = ModelDialects.TurnText(request: clickerInstruction(), snapshot: snap, screenshot: shot, history: carried + history,
                                          notes: dialectNotes, feedback: feedback,
                                          elements: profile.dialect == .guiOwl && GUIOwlPrompt.listsElements,
                                          wholeScreen: WholeScreen.isWholeDisplay(shot.globalFrame))
        if let p = plan, !p.finishedAll {
            // The clicker works on the current step; the task and the plan are context.
            text.task = config.text
            text.planLine = "step \(p.current + 1) of \(p.steps.count)"
                + (p.current > 0 ? "; done: " + p.steps.prefix(p.current).map(TaskPlan.goal).joined(separator: ", ") : "")
        }
        var options = ChatOptions()
        // GUI-Owl (GUIOwlStep): the run's first model step, when the request (or what is left of it
        // after an instant open) starts with one UI step, begins the reply with that step and the tool
        // call's opening, so the model writes ~16 tokens instead of ~55. Ollama continues a final
        // assistant message; other servers aren't relied on to.
        var step: String?
        if profile.dialect == .guiOwl, !text.plainAnswer, !prefillTried, client.model.server == .ollama,
           !PlannerPrompt.asksAboutScreen(config.text) {
            step = plan.map { p in (p.currentHow.flatMap(GUIOwlStep.step) ?? p.currentGoal.flatMap(GUIOwlStep.step)) }
                ?? GUIOwlStep.step(leadRest ?? config.text)
            if step != nil { prefillTried = true }
        }
        let prefill = step.map(GUIOwlStep.prefill)
        switch profile.dialect {
        case .guiOwl where !text.plainAnswer:
            // One Action line and one tool call (49-60 tokens measured); nothing after the call is used.
            options.maxTokens = GUIOwlStep.replyTokens(request: config.text, step: step)
            options.stop = GUIOwlStep.stop
        case .uiTars:
            options.maxTokens = 500
        default:
            options.maxTokens = PlannerPrompt.replyTokens(for: config.text) + 100
        }
        if text.plainAnswer { options.maxTokens = max(options.maxTokens, 400) }   // a list of apps, read aloud
        let names = text.plainAnswer ? SystemNames.topics(config.text) : []
        let t = TurnState(number: turnNumber, snapshot: snap, screenshot: shot, sharing: sharing,
                          maxTokens: options.maxTokens, mayThinkBare: false)
        t.profile = profile
        turn = t
        feedback = []
        emit(.thinking("Asking \(client.model.name)"))
        var info: [String: Any] = ["jpeg": shot.jpeg, "frame": NSValue(rect: shot.globalFrame)]
        if !text.wholeScreen && AgentRun.pictureIsWindow(shot, pid: snap.pid) {
            info["app"] = snap.appName
            info["pid"] = NSNumber(value: snap.pid)
        }
        NotificationCenter.default.post(name: Notification.Name("VeloDiveAIView"), object: nil, userInfo: info)
        let tPrompt = nowMillis()
        // Resizing and re-encoding the picture takes a few ms, and a list question's exact names
        // (Dock items, menu bar icons, windows, apps) ~10-150 ms of accessibility reads: off the main queue.
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak t] in
            var turnText = text
            let tNames = nowMillis()
            if !names.isEmpty {
                turnText.systemNames = SystemNames.text(for: names)
                Log.info("turn names for \(names): \(Int(nowMillis() - tNames)) ms, \(turnText.systemNames?.count ?? 0) characters", "brain")
            }
            let picture = ModelDialects.picture(shot, profile)
            let messages = ModelDialects.messages(profile, turnText, picture: picture, prefill: prefill)
            DispatchQueue.main.async {
                guard let self = self, let t = t, !self.finished, self.turn === t else { return }
                self.emit(.timing("prompt", nowMillis() - tPrompt))
                t.reader = DialectReaders.make(DialectContext(profile: profile, pictureWidth: picture.width,
                                                              pictureHeight: picture.height, snapshot: snap, screenshot: shot),
                                               plainAnswer: text.plainAnswer)
                // The reply continues the prefill: the reader reads both as one reply.
                if let start = prefill, let reader = t.reader { for e in reader.feed(start) { self.acceptDialect(e, t) } }
                Log.info("turn \(t.number): \(profile.dialect.rawValue) format\(text.plainAnswer ? " (plain answer)" : "")"
                         + "\(step.map { " (step given: \(self.forLog($0)))" } ?? ""), picture \(picture.width)x\(picture.height)"
                         + "\(picture.resized ? " (resized from \(shot.pixelWidth)x\(shot.pixelHeight))" : "") "
                         + "(\(picture.jpeg.count / 1024) KB) to \(client.model.name), ready \(Int(nowMillis() - self.turnStartedAt)) ms after the turn began", "brain")
                self.logPrompt("turn \(t.number)", messages.last(where: { $0.role == .user })?.text ?? "")
                t.requestAt = nowMillis()
                self.stream = client.stream(messages: messages, options: options, onDelta: { [weak self, weak t] piece in
                    DispatchQueue.main.async {
                        guard let self = self, let t = t else { return }
                        self.receive(piece, t)
                    }
                }, completion: { [weak self, weak t] result in
                    DispatchQueue.main.async {
                        guard let self = self, let t = t else { return }
                        self.streamEnded(result, t)
                    }
                })
            }
        }
    }

    // MARK: - Streaming

    private func receive(_ piece: String, _ t: TurnState) {
        // streamDone: the reply was cut (cutReply); pieces already on their way are dropped.
        guard !finished, turn === t, !t.closed, !t.streamDone else { return }
        if !t.gotFirstToken {
            t.gotFirstToken = true
            emit(.timing("first token", nowMillis() - t.requestAt))
        }
        if let reader = t.reader {
            for e in reader.feed(piece) { acceptDialect(e, t) }
            return
        }
        for line in t.splitter.feed(piece) { accept(line, t) }
    }

    /// One step from a GUI-Owl / UI-TARS reply: queued like a command line, or rejected (the
    /// rest of the turn doesn't run, and the model is told why next turn).
    private func acceptDialect(_ e: DialectEvent, _ t: TurnState) {
        guard !t.closed else { return }
        switch e {
        case .command(var c):
            // "where is the clock?" on the whole screen: the model points at it; say where that is.
            if t.commandLines == 0, let shot = t.screenshot, WholeScreen.isWholeDisplay(shot.globalFrame),
               case .action(.click(.grid(let x, let y), _, _)) = c.command, let p = shot.globalPoint(gridX: x, gridY: y),
               let answer = ModelDialects.whereAnswer(request: config.text, point: p, screen: shot) {
                Log.info("turn \(t.number): “\(lineForLog(c.line))” answers a where-question: \(forLog(answer))", "brain")
                c = DialectCommand(line: "say " + answer, command: .action(.say(answer)), note: c.note)
                t.modelLines.append(c.line)
                t.commandLines += 1
                t.queue.append((c.line, c.command))
                let done = Action.done(nil)
                t.queue.append((AgentRun.commandLine(done), .action(done)))
                // The rest of the reply doesn't matter: stop it, but let `say` and `done` run.
                if !t.streamDone {
                    t.streamDone = true
                    stream?.cancel()
                    stream = nil
                }
                pump(t)
                return
            }
            // The same step again right after it went in: GUI-Owl on a whole-screen picture doesn't
            // always see what its step did, and repeats it. Live: "open textedit and write I am Ali"
            // typed it 9 times, one per turn; "click the wifi icon in the menu bar" pressed the
            // Wi-Fi item 3 times (open, close, open). The same text typed again, or the same click
            // again when the request is that one click, is taken as done; nothing runs twice.
            if t.commandLines == 0, let last = history.last, Outcome.wentIn(last, command: c.line), codeVerdict?.passed != false,
               AgentRun.repeatMeansDone(c.command, request: config.text) {
                Log.info("turn \(t.number): “\(lineForLog(c.line))” again right after it went in: taken as done", "brain")
                let done = Action.done(nil)
                c = DialectCommand(line: AgentRun.commandLine(done), command: .action(done), note: c.note)
            }
            t.modelLines.append(c.note.map { "\(c.line)  [\($0)]" } ?? c.line)
            if let n = c.note { dialectNotes[c.line] = n }
            t.commandLines += 1
            t.queue.append((c.line, c.command))
            pump(t)
        case .reject(let raw, let why):
            t.modelLines.append(raw)
            t.rejected += 1
            feedback.append("Your last reply “\(PlannerPrompt.clip(raw, 80))” was not used: \(why).")
            close(t)
        }
    }

    private func streamEnded(_ result: Result<LLMUsage, Error>, _ t: TurnState) {
        guard !finished, turn === t, !t.streamDone else { return }
        t.streamDone = true
        stream = nil
        switch result {
        case .failure(let e):
            let why = (e as? VeloDiveError)?.message ?? e.localizedDescription
            if t.actionTaken || t.actionCount > 0 || t.busy {
                // The reply's action already went in (or is running): a late stream error only ends
                // the reply, and the lines already read still run. A real server problem shows again
                // on the next turn's request.
                Log.info("turn \(t.number): the reply's stream failed after its action (\(why)); the reply ends here", "brain")
                t.followUp = .none
            } else {
                t.error = why
                close(t)
            }
        case .success(let usage):
            emit(.timing("model reply", usage.totalMillis))
            Log.info("turn \(t.number): \(usage.promptTokens) prompt tokens, \(usage.outputTokens) out, "
                     + "first token \(Int(usage.firstTokenMillis)) ms, total \(Int(usage.totalMillis)) ms", "brain")
            // A text cut off at the limit: what there is of it doesn't go in as if it were all.
            if usage.outputTokens >= t.maxTokens, let typing = t.typing {
                t.typing = nil
                _ = t.splitter.finish()
                t.modelLines.append(typing.joined(separator: "\\n"))
                t.rejected += 1
                feedback.append("The text you were typing was cut off at the length limit, so none of it was typed. Type it again, shorter.")
            }
            if let reader = t.reader {
                for e in reader.finish(truncated: usage.outputTokens >= t.maxTokens) { acceptDialect(e, t) }
            } else if let last = t.splitter.finish() {
                if usage.outputTokens >= t.maxTokens {
                    t.modelLines.append(last)
                    t.rejected += 1      // a bare "check ok" before it can't finish the run or the step
                    feedback.append("Your reply was cut off at the length limit; its last line did not run. Write fewer commands.")
                } else {
                    accept(last, t)
                }
            }
            typeHeld(t)
            // Held lines with no "</think>" after them were not reasoning: judge them now,
            // in order, as ordinary lines (the first non-command is rejected as before).
            if t.mayThinkBare && !t.held.isEmpty {
                let held = t.held
                t.held = []
                t.mayThinkBare = false
                for line in held { accept(line, t) }
            }
        }
        maybeEndTurn(t)
    }

    /// A complete line from the model: parse it and queue it, or reject it.
    private func accept(_ line: String, _ t: TurnState) {
        guard !t.closed else { return }
        if t.typing != nil {
            if AgentRun.continuesText(line, after: t.typing?.first ?? "") { t.typing?.append(line.trimmingCharacters(in: .whitespaces)); return }
            typeHeld(t)
        }
        // "check ok | type #41 I am Ali | done": small models often put several commands on one
        // line joined by " | " (the history format). Each part is its own line, except a shell
        // pipe inside a run line ("run ls -1 x | grep y"): cutting it there ran only `ls` and the
        // model listed the Desktop 14 times (22 Dec).
        // "step 1: run ls …": the step mark and the command written as one line. Read as only a mark,
        // the command was dropped and the turn did nothing (live 22 Dec 2026, photos by month).
        for part in AgentRun.joinedParts(line) { acceptOne(part, t) }
    }

    /// The text is complete: all of it is typed as one.
    private func typeHeld(_ t: TurnState) {
        guard !t.closed, let lines = t.typing else { return }
        t.typing = nil
        let whole = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        acceptOne(whole.replacingOccurrences(of: "\n", with: "\\n"), t, whole: true)
    }

    /// The box this types into takes several lines: a text area, or a box in a web page or an app whose kind
    /// VeloDive can't see. Not a search box, and not a terminal (each line there is a command that runs).
    static func takesLines(_ a: Action, _ s: ScreenSnapshot) -> Bool {
        guard !Safety.isTerminal(s) else { return false }
        let box: UIElement?
        switch a {
        case .typeInto(let n, _): box = s.element(n)
        case .type: box = s.elements.first { $0.focused }
        default: return false
        }
        guard let b = box else { return true }
        if b.isSecure { return false }
        // Gmail's message box comes as a "textfield" too: only "Hello," of the text went in, over the finished
        // email (live 23 Dec 2026). A box several lines high takes lines, whatever it is called.
        if ["textfield", "field"].contains(b.role.lowercased()) { return b.frame.height >= severalLines }
        return !["searchfield", "combobox", "search"].contains(b.role.lowercased())
    }
    /// The height (points) from which a text field is no longer a one-line one: the tallest of those are about 56.
    static let severalLines: CGFloat = 80

    /// The line breaks a box can't take become spaces; a terminal gets the first line alone.
    static func fitted(_ a: Action, _ s: ScreenSnapshot) -> Action {
        func fit(_ text: String) -> String {
            guard text.dropLast().contains(where: { $0.isNewline }), !takesLines(a, s) else { return text }
            let lines = text.split(whereSeparator: { $0.isNewline }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            // printf "one\ntwo": the break is inside the quotes, so it belongs to the command.
            if Safety.isTerminal(s), let first = lines.first, ["\"", "'"].contains(where: { q in first.filter { String($0) == q }.count % 2 == 1 }) {
                return text.dropLast().replacingOccurrences(of: "\n", with: "\\n") + String(text.last!)
            }
            return (Safety.isTerminal(s) ? lines.first ?? "" : lines.joined(separator: " ")) + (text.last?.isNewline == true ? "\n" : "")
        }
        switch a {
        case .type(let t): return .type(fit(t))
        case .typeInto(let n, let t): return .typeInto(n, fit(t))
        default: return a
        }
    }

    /// After a `type`: more of the text, not the next command. Commands are lowercase words that parse as one
    /// ("key cmd+s", "press #4", "done"); "Find attached the invoice", "- the total" and an empty line are text.
    /// opening: the `type` line. Written as a list item, in backticks or with a capital, the next command is too.
    static func continuesText(_ raw: String, after opening: String = "") -> Bool {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if let o = opening.first, !o.isLowercase, case .command = CommandParser.parse(line) { return false }
        if line.hasPrefix("<") || line.hasPrefix("```") { return false }
        guard let first = line.first, first.isLetter, CommandParser.startsCommand(line) else { return true }
        let word = line.prefix { $0.isLetter }.lowercased()
        if first.isUppercase { return !(["done", "next"].contains(word) && line.count <= 5) }
        if ["check", "note", "thought", "step"].contains(word) { return false }
        if case .reject = CommandParser.parse(line) { return true }
        return false
    }

    /// whole: a text that was held until its last line was there.
    private func acceptOne(_ line: String, _ t: TurnState, whole: Bool = false) {
        guard !t.closed else { return }
        typeHeld(t)
        // ONE action per reply: after it, nothing more is read, except one follow-up line: key enter
        // right after typing, or waitfor right after any action. The model sees the result in a
        // fresh picture before anything else (including done/next) is accepted.
        if t.actionTaken {
            acceptFollowUp(line.trimmingCharacters(in: .whitespaces), t)
            return
        }
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        // The lines after a `say` are the rest of that answer (a list, more paragraphs), until the
        // next command.
        if t.saying, !trimmed.isEmpty {
            if AgentRun.continuesAnswer(trimmed) {
                if t.said.isEmpty { t.sayTail.append(trimmed) }      // the say itself is still queued
                else {
                    t.said[t.said.count - 1] += "\n" + trimmed
                    lastAnswer = t.said[t.said.count - 1]
                    emit(.said(t.said[t.said.count - 1]))
                }
                return
            }
            t.saying = false
        }
        // A thinking model that ignored think:false (or an old server) writes its reasoning in
        // <think>...</think> first. That block is not a command line: skip it like a fence.
        if t.inThinking || trimmed.hasPrefix("<think>") {
            guard let end = trimmed.range(of: "</think>") else { t.inThinking = true; return }
            t.inThinking = false
            trimmed = String(trimmed[end.upperBound...]).trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { return }
        }
        // "step 2": which of the steps the person sees this turn is for (the window's marks).
        if let n = AgentRun.stepNumber(trimmed) {
            onStep(n)
            return
        }
        // "check ok" / "check wrong the email is to Brenda": the model's verdict on its last
        // action, from the new picture. A mistake goes into its memory so it fixes it.
        if let verdict = AgentRun.memoryLine(trimmed, keyword: "check") {
            t.modelLines.append("check " + verdict)
            Log.info("turn \(t.number) check: \(forLog(verdict))", "brain")
            let low = verdict.lowercased()
            if low.hasPrefix("wrong") || low.hasPrefix("not ") {
                // VeloDive's own check beats the model's word: live, it wrote "the search box is not
                // focused yet" six turns in a row while the facts said it was, and saved each as a
                // mistake. A contradicted verdict is not remembered, and the model is told why.
                if let why = contradictedVerdict(low) {
                    t.verdictContradicted = true
                    Log.info("turn \(t.number): the model's “check \(forLog(PlannerPrompt.clip(verdict, 60)))” is contradicted — \(forLog(why))", "brain")
                    feedback.append("Your check said “\(PlannerPrompt.clip(verdict, 80))”, but \(why). Trust that on this point. "
                                    + "Write next (or done) if the step is finished, otherwise the next action.")
                } else {
                    remember("Mistake seen: \(PlannerPrompt.clip(verdict, 140))")
                    // The model saw its typing go wrong (live: "the box shows cat videosjazz piano"): it
                    // may type that text again. Not when it hit the wrong field: the text did go in there,
                    // and a bare retype would double it.
                    if let rec = lastActed, let key = AgentRun.repeatKey(rec.action, in: rec.before), key.hasPrefix("type:"),
                       !AgentRun.saysWrongTarget(low) {
                        allowRetype(key)
                    }
                    // Code ticked this step off before the model looked, but the model saw it go wrong: undo.
                    if autoTickedTurn == t.number, let p = plan, p.current == autoTickedStep + 1 {
                        p.goBack()
                        p.post()
                        autoTickedTurn = -1
                        stepCondition = nil
                        stepConditionAtStart = nil
                        stepConditionFor = -1
                        Log.info("turn \(t.number): the model saw step \(p.current + 1) go wrong: VeloDive's tick-off is undone", "brain")
                        feedback.append("VeloDive had ticked step \(p.current + 1) off, but you saw a mistake: you are back on step \(p.current + 1).")
                    }
                }
            }
            return
        }
        // "note Daniel's email is daniel@acme.com": a fact to keep for the rest of the task.
        if let fact = AgentRun.memoryLine(trimmed, keyword: "note") {
            t.modelLines.append("note " + fact)
            Log.info("turn \(t.number) note: \(forLog(fact))", "brain")
            remember(PlannerPrompt.clip(fact, 160))
            return
        }
        // "thought find the trash in the dock": the clicker's tiny plan, logged, never run.
        if let th = AgentRun.thought(trimmed) {
            t.modelLines.append("thought " + th)
            Log.info("turn \(t.number) thought: \(forLog(th))", "brain")
            return
        }
        // Bare reasoning (the "<think>" was in the prompt): everything up to "</think>" is
        // dropped; until then nothing is run or rejected.
        if t.mayThinkBare {
            if let end = trimmed.range(of: "</think>") {
                t.modelLines += t.held
                t.held = []
                t.mayThinkBare = false
                trimmed = String(trimmed[end.upperBound...]).trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { return }
            } else if !t.held.isEmpty || isReject(trimmed) {
                t.held.append(trimmed)
                return
            }
        }
        if !trimmed.isEmpty { t.modelLines.append(trimmed) }
        switch CommandParser.parse(trimmed) {
        case .skip:
            return
        case .reject(let why):
            // Plain words between commands are skipped, not fatal: the commands still run.
            if CommandParser.isProse(trimmed) {
                t.ignoredProse += 1
                if t.ignoredProse == 1 {
                    feedback.append("Write only commands, one per line. Lines of words like “\(PlannerPrompt.clip(trimmed, 60))” are ignored"
                        + "\(CommandParser.startsCommand(trimmed) ? " (\(why))" : "").")
                }
                // A second line of words before any command: it is explaining, not acting
                // (~80 tokens a second). Stop reading. After commands, a `done` may still
                // come (losing it costs a whole turn), so the cut waits for a third line.
                if t.ignoredProse >= (t.commandLines == 0 ? 2 : 3) { cutReply(t) }
                return
            }
            t.rejected += 1
            let hint = trimmed.hasPrefix("<") || trimmed.hasPrefix("{")
                ? "Write plain command lines like press #3, not tool calls, XML or JSON."
                : why
            feedback.append("Rejected line “\(PlannerPrompt.clip(trimmed, 80))”: \(hint). The lines after it did not run.")
            close(t)
        case .command(var c):
            t.mayThinkBare = false     // real commands have started: no reasoning comes after
            if case .action(let a) = c, AgentRun.typesWithoutEnter(c) {
                if !whole, AgentRun.takesLines(a, t.snapshot) {
                    if !t.modelLines.isEmpty { t.modelLines.removeLast() }     // comes back with the rest of its text
                    t.typing = [trimmed]
                    return
                }
                c = .action(AgentRun.fitted(a, t.snapshot))
            }
            t.commandLines += 1
            if AgentRun.isActing(c) {
                // The one action of this turn: run it. One follow-up may still come (key enter
                // after typing, waitfor after anything); any other line ends the reply.
                t.actionTaken = true
                t.firstActing = c
                t.followUp = AgentRun.typesWithoutEnter(c) ? .afterTyping : .afterAction
                t.queue.append((trimmed, c))
                pump(t)
                return
            }
            if case .action(.say) = c { t.saying = true }
            t.queue.append((trimmed, c))
            pump(t)
        }
    }

    /// A line after the turn's action: `key enter` right after typing (two replies' worth in one,
    /// but VeloDive checks the text is in the field before pressing it), or `waitfor <words>` right
    /// after any action (the wait runs as part of this turn, no extra model call). Check, note and
    /// thought lines are read as usual; anything else ends the reply.
    private func acceptFollowUp(_ line: String, _ t: TurnState) {
        guard t.followUp != .none, !line.isEmpty else { return }
        // A drawing: after a stroke, more strokes may follow in the same reply (one picture after
        // them all), and a `watch` may close it. Anything else ends the reply as usual.
        if case .command(let c) = CommandParser.parse(line), case .action(let a) = c {
            let firstIsStroke: Bool = { if let f = t.firstActing, case .action(let fa) = f { return fa.isContinuous }; return false }()
            let firstIsShell: Bool = { if let f = t.firstActing, case .action(let fa) = f { return fa.isLine }; return false }()
            // Command lines: several in one reply (mkdir, then the moves); one look after them all.
            if a.isLine, firstIsShell {
                t.modelLines.append(line)
                t.commandLines += 1
                t.queue.append((line, c))
                Log.info("turn \(t.number): command “\(lineForLog(PlannerPrompt.clip(line, 60)))” runs in the same turn", "brain")
                pump(t)
                return
            }
            if a.isContinuous && firstIsStroke {
                t.modelLines.append(line)
                t.commandLines += 1
                t.queue.append((line, c))
                Log.info("turn \(t.number): stroke “\(lineForLog(PlannerPrompt.clip(line, 60)))” runs in the same turn", "brain")
                pump(t)
                return
            }
            if case .watch = a {
                t.followUp = .none
                t.modelLines.append(line)
                t.commandLines += 1
                t.queue.append((line, c))
                Log.info("turn \(t.number): “\(lineForLog(line))” runs right after the action", "brain")
                pump(t)
                return
            }
        }
        if AgentRun.stepNumber(line) != nil { return }
        if AgentRun.memoryLine(line, keyword: "check") != nil || AgentRun.memoryLine(line, keyword: "note") != nil
            || AgentRun.thought(line) != nil {
            let open = t.followUp
            t.actionTaken = false
            accept(line, t)
            t.actionTaken = true
            t.followUp = open
            return
        }
        if case .command(let c) = CommandParser.parse(line) {
            var ok = false
            if case .waitFor = c {
                // Not after a line that opens or switches apps: the wait would start on a page that
                // is still loading, and "new" would count the page's own buttons.
                if let first = t.firstActing, case .action(let a) = first, AgentRun.changesApp(a) || { if case .open = a { return true }; return false }() {
                    t.followUp = .none
                    t.modelLines.append(line)
                    feedback.append("“\(line)” did not run: write waitfor next turn, once you can see the app or page you opened.")
                    cutReply(t)
                    return
                }
                ok = true
            }
            if t.followUp == .afterTyping && AgentRun.isEnterKey(c) { ok = true }
            if ok {
                t.followUp = .none
                t.modelLines.append(line)
                t.commandLines += 1
                t.queue.append((line, c))
                Log.info("turn \(t.number): follow-up “\(lineForLog(line))” runs right after the action", "brain")
                cutReply(t)
                pump(t)
                return
            }
        }
        t.followUpSkipped += 1
        // A second action is never run in the same reply; say so, or the model believes it ran
        // (live, 22 Dec: `open … | key cmd+4` twice, and the gallery view never came up).
        if case .command(let c) = CommandParser.parse(line), AgentRun.isActing(c) {
            feedback.append("“\(PlannerPrompt.clip(line, 60))” did not run: one action per reply. Write it again now if it is still needed.")
        }
        if !line.isEmpty { t.modelLines.append(line) }
        t.followUp = .none
        cutReply(t)
    }

    /// Typing that doesn't press Enter itself (a follow-up key enter may come).
    static func typesWithoutEnter(_ c: PlannerCommand) -> Bool {
        guard case .action(let a) = c else { return false }
        switch a {
        case .type(let s), .typeInto(_, let s): return !s.hasSuffix("\n") && !s.isEmpty
        default: return false
        }
    }

    /// Why the model's "check wrong" is wrong, when VeloDive knows: its own check passed, or the
    /// facts say a field has the cursor while the model says it doesn't. nil = believe the model.
    /// Only a verdict about the very fact VeloDive checked is overruled: a typing ✓ beats "not typed",
    /// a bold ✓ beats "not bold", a toggle ✓ beats "not checked", a field ✓ beats "not focused".
    /// "Wrong field / person / page" is always believed (a ✓ can't see which field it was), and
    /// nothing is overruled while VeloDive's own check of the last action is ✗.
    private func contradictedVerdict(_ low: String) -> String? {
        guard let rec = lastActed, codeVerdict?.passed != false, !AgentRun.saysWrongTarget(low) else { return nil }
        let notTyped = ["not typed", "not in the", "didn't appear", "did not appear", "not showing", "isn't there",
                        "is not there", "no text", "still empty", "is empty", "nothing happened", "didn't work", "did not work"]
        let notFocused = ["not focused", "no focus", "isn't focused", "cursor is not", "no cursor", "not selected yet"]
        func says(_ cues: [String]) -> Bool { cues.contains { low.contains($0) } }
        if let v = codeVerdict, v.passed == true {
            switch rec.action {
            case .type, .typeInto:
                if says(notTyped) { return "VeloDive checked it: \(v.text)" }
            case .key(let k):
                let keys = KeyCombo.parts(k)
                if keys == ["cmd", "b"], low.contains("not bold") || low.contains("isn't bold") { return "VeloDive checked it: \(v.text)" }
                if keys == ["cmd", "i"], low.contains("not italic") || low.contains("isn't italic") { return "VeloDive checked it: \(v.text)" }
            case .press:
                if says(notFocused) || says(["not checked", "unchecked", "not ticked", "still off", "not on"]) {
                    return "VeloDive checked it: \(v.text)"
                }
            default:
                break
            }
        }
        // The facts say the very field the action aimed at has the cursor.
        if says(notFocused), FocusCheck.textFocused(lastFacts) == true,
           let f = lastFacts.first(where: { $0.hasPrefix("Focused:") }),
           let target = rec.target, !target.title.isEmpty, f.lowercased().contains(target.title.lowercased()) {
            return "the app says “\(PlannerPrompt.clip(f, 90))”"
        }
        return nil
    }

    /// "check wrong I typed into the address bar, not the search box" / "the draft is to Brenda":
    /// the action hit the wrong thing (always believed).
    static func saysWrongTarget(_ low: String) -> Bool {
        return ["instead of", "wrong field", "wrong box", "wrong person", "wrong page", "wrong tab", "wrong window",
                "wrong app", "address bar", "not the right", "not the search", "wrong one", "the other"].contains { low.contains($0) }
    }

    private func isReject(_ line: String) -> Bool {
        if case .reject = CommandParser.parse(line) { return true }
        return false
    }

    /// Stops reading the reply but lets the lines already received run (unlike close).
    private func cutReply(_ t: TurnState) {
        guard !t.closed, !t.streamDone else { return }
        t.streamDone = true
        stream?.cancel()
        stream = nil
        Log.info("turn \(t.number): reply cut (\(Int(nowMillis() - t.requestAt)) ms after asking)", "brain")
        maybeEndTurn(t)
    }

    /// Ends the turn early: no more lines run, the stream is stopped.
    private func close(_ t: TurnState) {
        guard !t.closed else { return }
        t.closed = true
        t.queue.removeAll()
        t.held.removeAll()
        if !t.streamDone {
            t.streamDone = true
            stream?.cancel()
            stream = nil
        }
        maybeEndTurn(t)
    }

    // MARK: - Running lines in order

    private func pump(_ t: TurnState) {
        guard !finished, turn === t, !t.busy, !t.queue.isEmpty else { return }
        let (line, cmd) = t.queue.removeFirst()
        t.busy = true
        run(cmd, line: line, t) { [weak self] keepGoing in
            guard let self = self, !self.finished else { return }
            t.busy = false
            if keepGoing, let changed = t.appChange, t.queue.isEmpty, !t.streamDone {
                // After opening an app, a `done` right behind it has long arrived (the open took
                // longer than writing it). A reply still being written was planned against the
                // old app: end the turn instead of waiting for it.
                self.feedback.append("The turn ended after “\(changed.line)” so you see the app it opened; nothing after it ran.")
                self.close(t)
            } else if !keepGoing {
                self.close(t)
            } else if AgentRun.isActing(cmd) {
                // One action per turn: after it the model gets a fresh picture and judges it
                // (check ok / check wrong) before anything else runs. Only its follow-up stays
                // (key enter after typing, waitfor); while one may still be written, the reply
                // is read on (acceptFollowUp ends it at any other line).
                let strokeRan: Bool = { if case .action(let a) = cmd { return a.isContinuous }; return false }()
                let shellRan: Bool = { if case .action(let a) = cmd { return a.isLine }; return false }()
                t.queue.removeAll { item in
                    if case .waitFor = item.cmd { return false }
                    if case .action(let a) = item.cmd {
                        // acceptFollowUp queued these on purpose: a watch after the action, more strokes
                        // after a stroke, more command lines after a command line.
                        if case .watch = a { return false }
                        if strokeRan && a.isContinuous { return false }
                        if shellRan, a.isLine { return false }
                    }
                    return !(AgentRun.isEnterKey(item.cmd) && AgentRun.typesWithoutEnter(cmd))
                }
                if t.followUp == .none || t.streamDone { self.cutReply(t) }
            }
            self.pump(t)
            self.maybeEndTurn(t)
        }
    }

    /// Runs one planner command. `next(false)` ends the turn.
    private func run(_ cmd: PlannerCommand, line rawLine: String, _ t: TurnState, next: @escaping (Bool) -> Void) {
        let snap = t.snapshot
        // Focus as it stands now (after this turn's earlier lines), for safety and redaction.
        let view = t.current
        // History, feedback and logs never carry text typed into a password field.
        let line = AgentRun.redacted(rawLine, view)
        var action: Action
        // "waitfor Skip 30": keep checking the app until a NEW element with those words appears
        // (an ad's Skip button), then a fresh look. Live: the model clicked around during a
        // 15 s ad instead of waiting for Skip. Right after an action in the same reply ("press #5"
        // then "waitfor Saved"), "new" means not there before that action (its screen's names),
        // so a "Saved" that shows at once still counts.
        if case .waitFor(let label, let secs) = cmd {
            t.waited = true
            settledShot = nil
            let pid = targetPID ?? snap.pid
            guard let wait = AgentRun.waitForProvider, !config.dryRun else {
                history.append("\(line) -> can't watch for it here; use wait N")
                next(true); return
            }
            let fullList = !snap.elements.isEmpty && snap.elements.count < 300 && snap.elements.allSatisfy { $0.ax == nil }
            let attached = !t.acted.isEmpty && t.appChange == nil && fullList
            let baseline: Set<String>? = attached ? AgentRun.namesMatching(label, in: snap) : nil
            emit(.thinking("Waiting for “\(label)” (up to \(Int(secs)) s)"))
            Log.info("turn \(t.number): waiting up to \(Int(secs)) s for a new “\(forLog(label))”\(attached ? " (counted from before the action)" : "")", "brain")
            let started = nowMillis()
            wait(pid, label, secs, baseline) { [weak self] found in
                guard let self = self, !self.finished else { return }
                let s = String(format: "%.1f", (nowMillis() - started) / 1000)
                if let f = found {
                    self.history.append("\(line) -> “\(f)” appeared after \(s) s: act on it now")
                    Log.info("turn \(t.number): “\(self.forLog(f))” appeared after \(s) s", "brain")
                } else {
                    self.history.append("\(line) -> nothing new with “\(label)” after \(Int(secs)) s")
                }
                self.waitStreak = 0
                next(true)
            }
            return
        }
        // "click 412 603 Pause button": the model names what it clicks; VeloDive moves the click onto
        // that control when one is near (LabelSnap), so a click a few points off still lands.
        if case .labeledClick(let x, let y, let label, let button, let count) = cmd {
            guard let shot = t.screenshot, let p = shot.globalPoint(gridX: x, gridY: y) else {
                refuseLine(line, "click x y needs a picture: press an element #N instead", t)
                next(false); return
            }
            let pid: pid_t? = targetPID ?? (snap.pid > 0 ? snap.pid : nil)
            DispatchQueue.global(qos: .userInitiated).async {
                let hit = AgentRun.snapProvider?(p, label, pid)
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, !self.finished, self.turn === t else { return }
                    let point = hit?.0 ?? p
                    if let h = hit {
                        let d = Int(hypot(Double(point.x - p.x), Double(point.y - p.y)))
                        Log.info("turn \(t.number): “\(self.forLog(label))” snapped to \(self.forLog(h.1)), \(d) pt from the point", "brain")
                        if d > 4 { self.feedback.append("“\(line)”: VeloDive clicked \(h.1) (\(d) pt from your point).") }
                    } else {
                        Log.info("turn \(t.number): no “\(self.forLog(label))” control near the point; clicking the point", "brain")
                    }
                    self.run(.action(.click(.global(Double(point.x), Double(point.y)), button, count)), line: rawLine, t, next: next)
                }
            }
            return
        }
        switch cmd {
        case .waitFor, .labeledClick:
            next(true); return
        case .elementClick(let n, let button, let count):
            guard let el = snap.element(n) else { refuseLine(line, "#\(n) is not in the element list", t); next(false); return }
            action = .click(.global(Double(el.center.x), Double(el.center.y)), button, count)
        case .action(let a):
            action = a
        }

        // Enter right after typing in the same reply: only when the text is really in the field
        // (else the wrong search would be sent).
        if AgentRun.isEnterKey(.action(action)), !t.acted.isEmpty, t.typed, t.typedConfirmed == false {
            history.append("\(line) -> not run (nothing was sent): the typed text didn't show up in the field")
            feedback.append("Enter was not pressed: the text you typed didn't show up in the field. Check the field, then type it again (type #N text).")
            next(false); return
        }

        // After a line that opened or switched apps only `say`, and `done` when the request
        // asked for nothing more than that app, may run in this turn: anything else was planned
        // (and would be safety-checked) against the old app.
        if let changed = t.appChange {
            var allowed = false
            switch action {
            case .say: allowed = true
            case .done: allowed = changed.verified && AgentRun.onlyOpens(stepOrRequest, changed.action)
            default: allowed = false
            }
            if !allowed {
                feedback.append("The turn ended after “\(changed.line)” so you see the app it opened; nothing after it ran.")
                next(false)
                return
            }
        }

        // Things the agent handles itself.
        switch action {
        case .done(let summary):
            if lastActionFailed {
                feedback.append("done was not accepted because the last action failed.")
                next(false); return
            }
            t.doneSummary = .some(summary)
            next(false); return
        case .say(let text):
            // "You're not logged in" while the screen shows no login form (a page still
            // loading, a menu the model opened): once, look again instead of giving up.
            if !loginChallenged, BrowserScreen.claimsLoggedOut(text), !BrowserScreen.showsLoginForm(view) {
                loginChallenged = true
                var what = view.appName.isEmpty ? "the app" : view.appName
                if let w = view.windowTitle, !w.isEmpty { what += " (“\(PlannerPrompt.clip(PlannerPrompt.oneLine(w), 60))”)" }
                history.append("say \(PlannerPrompt.clip(text, 80)) -> not accepted: no login form on screen")
                feedback.append("The picture shows \(what), not a login form; look again. Say the user is not logged in "
                                + "only if the picture shows a login form; otherwise carry on with the request.")
                t.looked = true
                next(false); return
            }
            let whole = ([text] + t.sayTail).joined(separator: "\n")
            t.sayTail = []
            t.said.append(whole)
            lastAnswerTurn = t.number
            lastAnswer = whole
            emit(.said(whole))
            history.append("say \(PlannerPrompt.clip(text, 80))")
            next(true); return
        case .look:
            t.looked = true
            needLook = true
            history.append(t.screenshot != nil ? "look -> you already had a fresh picture" : "look -> screenshot next turn")
            next(false); return
        case .wait(let s):
            let secs = min(max(s, 0), CommandParser.maxWait)
            t.waited = true
            settledShot = nil       // the next turn needs a picture taken after the wait
            emit(.step(action, action.humanDescription))
            history.append("wait \(secs)")
            DispatchQueue.main.asyncAfter(deadline: .now() + (config.dryRun ? 0 : secs)) { [weak self] in
                guard let self = self, !self.finished else { return }
                self.emit(.result(action, ActionResult(ok: true, message: "waited", millis: secs * 1000)))
                next(true)
            }
            return
        default:
            break
        }

        // The turn showed neither the elements nor a picture of the app in front (the request
        // is for another app): keys, typing and clicks would land in an app nobody looked at.
        if let other = t.namedApp {
            switch action {
            case .open, .switchTo, .quit, .shell, .findFiles, .readFile: break
            default:
                refuseLine(line, "the request is for \(other): open or switch to it first", t)
                next(false)
                return
            }
        }
        // "press #14 / key cmd+shift+n / type #10 test": after a line that changed the screen,
        // #N and x y point at the old screen (#10 was the search field, not the new folder's
        // name). Those lines wait for the next turn's fresh list and picture.
        if let changed = t.changedScreen, AgentRun.pointsAtScreen(action) {
            history.append("\(line) -> not run: the screen changed after \(changed)")
            feedback.append("“\(line)” did not run: the screen changed after “\(changed)”, so its #N and x y were old. "
                            + "Here is the new screen.")
            next(false)
            return
        }
        // Validate element numbers and grid points before anything is sent.
        if let problem = validate(&action, snap, t.screenshot) {
            refuseLine(line, problem, t)
            next(false)
            return
        }
        // No repeats, judged on the action as it will run (a grid click is a screen point by now:
        // live, "click 525 143" twice was never caught because the saved key was the screen point
        // and the checked one the grid point).
        if let why = repeatProblem(action, snap) {
            refuseLine(line, why, t)
            next(false)
            return
        }
        // Files this run put somewhere itself, about to be moved on: asked once.
        if case .shell(let c) = action, !filesPut.isEmpty, !filesPutTold, ShellGuard.programsIn(c).contains("mv") {
            let full = c.replacingOccurrences(of: "$HOME", with: NSHomeDirectory())
            if let p = filesPut.first(where: { p in
                let dir = (p as NSString).deletingLastPathComponent
                return full.contains(p) || full.contains(dir + "/\"*") || full.contains(dir + "/*")
            }) {
                filesPutTold = true
                refuseLine(line, "you put “\((p as NSString).lastPathComponent)” into “\((p as NSString).deletingLastPathComponent)” yourself, in this same task. "
                           + "If that is the folder they asked for, the job is finished: write done. Only if it is really the wrong place, write the line once more", t)
                next(false)
                return
            }
        }
        // The screen changed between the look and this line (a window or dialog appeared): its
        // #N and x y may point at something else now. Nothing is sent; the next turn sees it.
        if t.actionCount == 0, AgentRun.pointsAtScreen(action), !t.windowsAtRead.isEmpty,
           let w = WindowWatch.list().first(where: { !t.windowsAtRead.contains($0.id) && $0.pid != getpid() }) {
            let label = w.name.isEmpty ? "" : " “\(PlannerPrompt.clip(w.name, 50))”"
            refuseLine(line, "the screen changed before it could run (a new window\(label) from \(w.owner) appeared). Here is the new screen", t)
            next(false)
            return
        }
        // A bare `type` with no text field focused would fire the page's or app's keyboard
        // shortcuts (YouTube: k pauses, c captions, t theater mode). Nothing is sent.
        if case .type = action, t.actionCount == 0, factsTurn == turnNumber, FocusCheck.textFocused(lastFacts) == false {
            let f = lastFacts.first(where: { $0.hasPrefix("Focused:") }).map { " (\(PlannerPrompt.clip($0, 60)))" } ?? ""
            refuseLine(line, "no text field has the cursor\(f). Use type #N text with the field's number, or click the field first", t)
            next(false)
            return
        }
        // The same web page again ("open youtube.com" twice): it is already there.
        if case .open(let target) = action, let page = BrowserScreen.pageKey(target), openedPages.contains(page) {
            refuseLine(line, "\(page) is already open. If the picture shows it still loading write wait 1; "
                       + "otherwise click what you need on the picture", t)
            next(false)
            return
        }
        // The browser's own profile/settings/extension buttons or menu bar, unasked.
        if let el = AgentRun.target(of: action, in: view), let why = BrowserScreen.chromeMisuse(el, view, request: config.text) {
            refuseLine(line, why, t)
            next(false)
            return
        }
        // "text mom I'm late" with someone else's chat open: never send it there.
        if let chat = AgentRun.wrongChat(action, view, request: config.text) {
            refuseLine(line, "the open chat is “\(chat.open)”, not \(chat.wanted). Open \(chat.wanted)'s chat or start a new "
                       + "message to \(chat.wanted) first; if there is none, say so", t)
            next(false)
            return
        }
        let cap: Int = {
            if action.isContinuous { return AgentRun.maxStrokesPerTurn }
            if action.isLine { return AgentRun.maxCommandsPerTurn }
            return AgentRun.maxActionsPerTurn
        }()
        // A mouseup always runs (a held button must be let go); a watch closes the reply.
        let exempt: Bool = { if case .mouse(.up, _) = action { return true }; if case .watch = action { return true }; return false }()
        if !exempt && t.actionCount >= cap {
            let what: String = { if action.isContinuous { return "strokes" }; if action.isLine { return "run lines" }; return "commands" }()
            feedback.append("Only \(cap) \(what) run per turn; “\(line)” and the rest did not run.")
            next(false)
            return
        }
        t.actionCount += 1
        let actionStart = nowMillis()
        // Pictures two a second from now on (5 s), in case the next turn needs to see what happened.
        if !config.dryRun, config.vision != nil, config.useVision, let watcher = ScreenWatch.shared {
            if t.actionCount == 1 || !action.isContinuous { lastActionAt = actionStart }
            lastActionTurn = turnNumber
            lastSettleQuiet = nil
            watcher.watch(pid: targetPID ?? snap.pid, seconds: 5)
            if case .watch = action { watchAsked = actionStart }
        }
        // "click 830 512 Send": the model's own word for it counts too, in an app that lists nothing there.
        // (As a picture's name, so that the Dock's Trash still opens without a question.)
        var ask: String?
        if case .click(_, .left, _) = action, case .command(.labeledClick(_, _, let name, _, _)) = CommandParser.parse(rawLine),
           case .confirm(let q) = Safety.named(name, role: "image", view) { ask = q }
        perform(action, line: line, fromUser: false, askFirst: ask, snapshot: view, screenshot: t.screenshot) { [weak self] result in
            guard let self = self, !self.finished else { return }
            self.lastActionEndedAt = nowMillis()
            if AgentRun.isTimeout(result) {
                self.actionTimedOut(action, line: line, t, next: next)
                return
            }
            self.lastActionFailed = !result.ok
            if result.ok {
                // Remember it for the no-repeat rules (only actions that worked).
                let sig = AgentRun.structureSignature(snap)
                if let key = AgentRun.repeatKey(action, in: snap) {
                    self.lastActionKey = key
                    if key.hasPrefix("type:") { self.typedKeys.insert(key) }
                } else {
                    self.lastActionKey = nil
                }
                // Free keys (space, arrows) are never refused, but the trail sees them: press, space,
                // press on the same Play/Pause button is going back and forth.
                if let trailKey = AgentRun.repeatKey(action, in: snap) ?? AgentRun.freeKey(action) {
                    self.actionTrail.append((trailKey, sig))
                    if self.actionTrail.count > 6 { self.actionTrail.removeFirst(self.actionTrail.count - 6) }
                }
                self.countCircle(action, snap)
                self.actedSinceBaseline = true
                if case .click(.global(let x, let y), _, _) = action { self.lastClick = (CGPoint(x: x, y: y), sig) } else { self.lastClick = nil }
                // Judged next turn against the new screen (judgeLastAction).
                self.lastActed = ActedRecord(action: action, line: line, before: snap, factsBefore: self.lastFacts, result: result,
                                             target: AgentRun.target(of: action, in: snap) ?? AgentRun.typeTarget(action, snap),
                                             stepText: self.plan?.currentStep ?? self.config.text)
                self.lastActedJudged = false
                self.refusedStreak = 0
                if case .typeInto = action {
                    t.typedConfirmed = AgentRun.typingLanded(action, result, pid: self.targetPID ?? snap.pid, before: self.lastFacts)
                }
                if case .type = action {
                    t.typedConfirmed = AgentRun.typingLanded(action, result, pid: self.targetPID ?? snap.pid, before: self.lastFacts)
                }
                t.acted.append(line)
                self.actedEver = true
                if case .mouse(let phase, let point) = action {
                    // A mousemove with no button down only moves the pointer: nothing is held.
                    switch phase {
                    case .down: self.mouseHeldAt = point
                    case .move: if self.mouseHeldAt != nil { self.mouseHeldAt = point }
                    case .up: self.mouseHeldAt = nil
                    }
                }
                if result.verified != true {
                    t.allVerified = false
                    t.unconfirmed.append(action)
                }
                switch action {
                case .type(let s), .typeInto(_, let s): t.typed = true; self.lastRunTyped = s
                // The text of an email opened filled in counts as typed: it was looked for in the person's own
                // words, a finished email was refused, and the model wrote over it (live 23 Dec 2026).
                case .open(let s): if let mail = EmailLink.read(s), !mail.body.isEmpty { self.lastRunTyped = mail.body }
                default: break
                }
                t.noteFocus(after: action)
                if AgentRun.expectsChange(action) {
                    self.changeExpectedAfter = line
                    // What "changed anywhere on the screen" is judged against (ScreenChange.swift).
                    self.changeSince = (actionStart, t.screenshot)
                }
                if t.changedScreen == nil, AgentRun.changesScreen(action, view) { t.changedScreen = line }
                // Another app now gets keys and presses: the rest of this turn was planned
                // (and would be safety-checked) against the old one. After the settle only a
                // `done` or `say` already written may follow (pump and the check above), so
                // the next acting line is judged against a fresh snapshot.
                let appChanged = AgentRun.changesApp(action)
                    || (result.newTargetPID.map { $0 > 0 && $0 != snap.pid } ?? false)
                // Settle between lines too (~150-220 ms after keys/presses/typing, until the
                // window shows after open), so "key cmd+t" then "type …" doesn't type before the
                // new tab exists. A confirmed action followed by `done` needs no wait.
                self.settleLine(action, pid: result.newTargetPID ?? self.targetPID,
                                verified: result.verified == true && !appChanged,
                                ready: AgentRun.appReady(action, result), t) {
                    if appChanged { t.appChange = (line, action, result.verified == true) }
                    next(true)
                }
            } else {
                // The user said no (or didn't answer): stop instead of asking again.
                if let summary = self.declinedSummary() {
                    self.finish(false, summary)
                    return
                }
                if case .shell(let c) = action {
                    // The next turn's check is about this command, not the one before it.
                    self.lastActed = ActedRecord(action: action, line: line, before: snap, factsBefore: self.lastFacts, result: result,
                                                 target: nil, stepText: self.plan?.currentStep ?? self.config.text)
                    self.lastActedJudged = false
                    if ShellGuard.refusal(c) != nil {
                        t.refused += 1
                        self.feedback.append("“\(line)” was refused: \(result.message)")
                        next(false)
                        return
                    }
                }
                if result.message.hasPrefix("VeloDive never") {
                    t.refused += 1
                    self.feedback.append("“\(line)” was refused: \(result.message)")
                } else {
                    self.feedback.append("“\(line)” failed: \(result.message)")
                    self.lastFailure = "“\(line)” failed: \(PlannerPrompt.clip(result.message, 120))"
                }
                next(false)
            }
        }
    }

    /// The executor didn't answer in time; it may still be doing it (execute() already
    /// dropped anything queued behind it). Never report that as a plain failure: the model
    /// would retry and the press, text or key could happen twice. Inputs stop the run;
    /// opening apps, scrolling and media keys are harmless to check on the next screen.
    private func actionTimedOut(_ action: Action, line: String, _ t: TurnState, next: @escaping (Bool) -> Void) {
        let app = t.snapshot.appName.isEmpty ? "The app" : t.snapshot.appName
        switch action {
        case .press, .click, .type, .typeInto, .key:
            finish(false, "\(app) didn't answer in time, so “\(line)” may or may not have happened. "
                   + "VeloDive stopped so it isn't done twice.")
        default:
            lastActionFailed = false
            t.acted.append(line)
            t.focus = .unknown
            changeExpectedAfter = line
            changeSince = nil
            feedback.append("“\(line)” got no answer in time; it may still have happened. Check the new screen before trying it again.")
            next(false)
        }
    }

    /// "You did a great job." with ", and I'm proud of you." added to it: the old full stop goes, as a person
    /// would do it (23 Dec 2026: Claude's box got "great job., and"). nil when nothing needs changing.
    static func joined(_ text: String, _ facts: [String]) -> String? {
        guard let old = FocusCheck.focusedValue(facts)?.trimmingCharacters(in: .whitespacesAndNewlines), old.hasSuffix("."), !old.hasSuffix(".."),
              text.hasPrefix(old), let next = text.dropFirst(old.count).first(where: { $0 != " " }), ",;".contains(next) else { return nil }
        let last = old.split(whereSeparator: { $0.isWhitespace }).last.map { $0.dropLast().lowercased() } ?? ""
        let short: Set<String> = ["etc", "inc", "ltd", "co", "corp", "jr", "sr", "st", "ave", "no", "vs", "approx", "dept"]
        guard last.count > 1, !last.contains("."), !short.contains(last) else { return nil }
        return String(old.dropLast()) + String(text.dropFirst(old.count)).trimmingCharacters(in: .whitespaces)
    }

    /// Returns a problem, or nil and rewrites grid clicks into global points.
    private func validate(_ action: inout Action, _ snap: ScreenSnapshot, _ shot: Screenshot?) -> String? {
        func check(_ n: Int, needsEnabled: Bool) -> String? {
            guard let el = snap.element(n) else { return "#\(n) is not in the element list" }
            if needsEnabled && !el.enabled { return "#\(n) is disabled" }
            return nil
        }
        switch action {
        case .press(let n): return check(n, needsEnabled: true)
        case .typeInto(let n, let text):
            if let joined = AgentRun.joined(text, lastFacts) { action = .typeInto(n, joined) }
            return check(n, needsEnabled: true)
        case .scroll(_, _, let n?): return check(n, needsEnabled: false)
        case .click(.grid(let x, let y), let b, let c):
            guard let s = shot else { return "click x y needs a screenshot: write look first, or press an element #N" }
            guard let p = s.globalPoint(gridX: x, gridY: y) else {
                return "point \(CommandParser.fmt(x)) \(CommandParser.fmt(y)) is outside the screenshot"
            }
            action = .click(.global(Double(p.x), Double(p.y)), b, c)
            return nil
        case .drag(let pts, let b):
            guard let s = shot else { return "drag needs a screenshot: write look first" }
            var out: [PointSpec] = []
            for pt in pts {
                guard case .grid(let x, let y) = pt else { out.append(pt); continue }
                guard let p = s.globalPoint(gridX: x, gridY: y) else {
                    return "point \(CommandParser.fmt(x)) \(CommandParser.fmt(y)) is outside the screenshot"
                }
                out.append(.global(Double(p.x), Double(p.y)))
            }
            action = .drag(out, b)
            return nil
        case .mouse(let phase, .grid(let x, let y)):
            guard let s = shot else { return "mouse\(phase.rawValue) needs a screenshot: write look first" }
            guard let p = s.globalPoint(gridX: x, gridY: y) else {
                return "point \(CommandParser.fmt(x)) \(CommandParser.fmt(y)) is outside the screenshot"
            }
            action = .mouse(phase, .global(Double(p.x), Double(p.y)))
            return nil
        case .draw:
            // The shape stays in grid units: Control draws it on this same picture.
            return shot == nil ? "draw needs a screenshot: write look first" : nil
        default:
            return nil
        }
    }

    private func refuseLine(_ line: String, _ why: String, _ t: TurnState) {
        t.rejected += 1
        t.refusedBeforeSending += 1
        history.append("\(line) -> not run (nothing was sent): \(why)")
        feedback.append("“\(line)” did not run (nothing was sent, so nothing changed): \(why).")
    }

    /// Why this action must not run again now, or nil. The same text typed twice in a run; exactly
    /// the last action again; a click within 20 pt of the last one on a screen that didn't change;
    /// or the same action as two steps ago on the same screen (going back and forth: live, press
    /// #59 "Pause" and key space alternated for 16 turns).
    private func repeatProblem(_ action: Action, _ snap: ScreenSnapshot) -> String? {
        guard let key = AgentRun.repeatKey(action, in: snap) else { return nil }
        if key.hasPrefix("type:"), typedKeys.contains(key) {
            return "you already typed this text and it is on the screen. Don't type it again: do the next part of the task (or write next/done)"
        }
        if key == lastActionKey {
            return "that is exactly your last action again. Doing it twice undoes it or changes nothing. Look at the picture: if it worked, write next/done; if not, do something different (a keyboard shortcut, another spot)"
        }
        let sig = AgentRun.structureSignature(snap)
        if case .click(.global(let x, let y), _, _) = action, let last = lastClick, last.sig == sig,
           hypot(x - Double(last.point.x), y - Double(last.point.y)) <= 20 {
            return "that is the same spot as your last click and the screen hasn't changed since. Click something else, press an element #N, or use a keyboard shortcut"
        }
        if actionTrail.count >= 2 {
            let back = actionTrail[actionTrail.count - 2]
            if back.key == key && back.sig == sig && actionTrail.last?.key != key {
                return "you did exactly this two steps ago on this same screen: you are going back and forth (each undoes the other). Stop and look: if the result is already right, write next/done; otherwise try a different way"
            }
        }
        return nil
    }

    // MARK: - Ending a turn

    private func maybeEndTurn(_ t: TurnState) {
        guard !finished, turn === t, t.streamDone, !t.busy, t.queue.isEmpty, !t.ended else { return }
        t.ended = true
        Log.info("turn \(t.number) model wrote: \(t.modelLines.map { lineForLog(AgentRun.redacted($0, t.current)) }.joined(separator: " | "))"
                 + " (\(Int(nowMillis() - turnStartedAt)) ms look-to-act)", "brain")
        if let e = t.error { finish(false, config.planner.flatMap { BrainModule.modelFailed?($0.model, e) } ?? e); return }
        let acted = !t.acted.isEmpty
        if config.dryRun && !t.looked && (acted || !t.said.isEmpty) {
            // Nothing really happened, so the screen won't change: one turn shows the plan.
            finish(true, "Dry run: " + (t.acted + t.said.map { "say \($0)" }).joined(separator: "; "))
            return
        }
        // A finish claim: `done`, or a say that reads like one ("say Done", "say I typed it").
        var claim: String?? = t.doneSummary
        var claimRefused = false
        if claim == nil, t.rejected == 0, t.refused == 0, let s = t.said.last, AgentRun.claimsDone(s) {
            if lastActionFailed {
                claimRefused = true
                feedback.append("It is not done: the last action failed. Look at the screen and fix that first.")
            } else {
                claim = .some(s)
            }
        }
        // In the turn code ticked a step off, the model judged its LAST action: its done / next
        // can't finish the step it hasn't seen yet (review: a run ended "done" before Enter).
        if claim != nil, !acted, autoTickedTurn == t.number {
            Log.info("turn \(t.number): done/next right after code ticked step \(autoTickedStep + 1) off: taken as about that step", "brain")
            feedback.append("VeloDive had already ticked step \(autoTickedStep + 1) off; your check was about that action. "
                            + "If the step now marked Now is also done, write next (or done) again; otherwise do it.")
            DispatchQueue.main.async { [weak self] in self?.nextTurn() }
            return
        }
        // The app's own facts and VeloDive's check beat the model's word: a `done` / `next` they
        // contradict is refused (judged against the step being finished, not the whole request).
        if claim != nil, let why = claimProblem() {
            Log.info("turn \(t.number): done/next refused — \(forLog(why))", "brain")
            feedback.append("Not done yet: \(why)")
            history.append("done -> not accepted: \(PlannerPrompt.clip(why, 120))")
            DispatchQueue.main.async { [weak self] in self?.nextTurn() }
            return
        }
        // Files it left behind, an ending that got lost, a command that changed nothing: a done written
        // in the same turn as the command was written before anyone looked. It reads the facts first;
        // what it decides then counts.
        if claim != nil, openFactsTurn == t.number, plan.map({ $0.isLastStep || $0.finishedAll }) ?? true {
            Log.info("turn \(t.number): done waits, the folders show something open", "brain")
            history.append("done -> not yet: read what VeloDive found in the folders")
            countProgress(t, acted: acted)
            DispatchQueue.main.async { [weak self] in self?.nextTurn() }
            return
        }
        if let summary = claim {
            // Every action of this turn confirmed itself (text read back, the app opened): the
            // run ends now, with no extra look turn (~1-1.5 s).
            guard acted && !t.allVerified else {
                finishClaim(summary, t, acted: acted)
                return
            }
            // Done in the same turn as actions nobody confirmed. Typed text and one press,
            // click, key or scroll can be confirmed by re-reading the elements (~30-200 ms).
            // Anything else, or a re-read that shows nothing, gets one more look: the run ends
            // only when a fresh picture (or element list) shows it really happened.
            if AgentRun.quickCheckable(t) {
                quickConfirm(t) { [weak self] confirmed, fresh in
                    guard let self = self, !self.finished else { return }
                    if confirmed {
                        self.finishClaim(summary, t, acted: acted)
                    } else {
                        self.handoverSnapshot = fresh    // the next turn needn't read it again
                        self.lookAgain(summary, t, acted: acted)
                    }
                }
                return
            }
            lookAgain(summary, t, acted: acted)
            return
        }
        if !acted && !t.said.isEmpty && !t.looked && t.rejected == 0 && t.refused == 0 && !claimRefused {
            // An answer or a question for the user (or a report that it's stuck): the run ends.
            // With a plan the planner decides first (once a step): it may fix the step or ask the user.
            let text = t.said.joined(separator: " ")
            if routeSaidToPlanner(text) { return }
            // A question for the user: the question card, and the next words are the answer.
            if text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?") {
                askUser(text)
                return
            }
            // "I moved them all": a spoken answer claims a job done as much as `done` does. Held once.
            if changedSomething, sayHeldTurn != t.number - 1, !AgentRun.reportsFailure(text), let why = claimProblem() {
                sayHeldTurn = t.number
                Log.info("turn \(t.number): the answer waits: \(self.forLog(why))", "brain")
                feedback.append("Not done yet: \(why)")
                history.append("say -> not accepted: \(PlannerPrompt.clip(why, 120))")
                DispatchQueue.main.async { [weak self] in self?.nextTurn() }
                return
            }
            finish(!AgentRun.reportsFailure(text), text)
            return
        }
        // "Which file do you want to delete?" written without `say` and no command at all: it
        // is a question for the user. Ask it, instead of a whole turn only to add the verb.
        if !acted && t.said.isEmpty && !t.looked && t.commandLines == 0 && t.rejected == 0 && t.refused == 0,
           let q = AgentRun.proseQuestion(t.modelLines) {
            if routeSaidToPlanner(q) { return }
            history.append("say \(PlannerPrompt.clip(q, 80))")
            askUser(q)
            return
        }
        // look, look, look: every turn already brings a fresh picture and list. The second
        // look-only turn in a row gets a nudge, the third ends the run.
        if !acted && t.looked && t.said.isEmpty { lookOnlyTurns += 1 } else { lookOnlyTurns = 0 }
        if lookOnlyTurns >= 3 {
            finish(false, "Stopped: it kept looking at the screen without doing anything.")
            return
        }
        if lookOnlyTurns >= 2 {
            feedback.append("You already have a fresh picture; act on it or say what blocks you.")
        }
        if acted { pendingDone = nil }
        // Waiting for a page is a real move, not a useless reply (live: 3 waits on a slow page
        // ended the run as "replies couldn't be used"). Capped: after 3 waits in a row the model
        // is told to reload or click again, after 5 the run stops.
        if !acted && t.waited {
            waitStreak += 1
            if waitStreak >= 5 {
                finish(false, "Stopped: the screen didn't change after waiting about 25 seconds.")
                return
            }
            if waitStreak >= 3 {
                feedback.append("You waited \(waitStreak) times and the screen is the same. Don't wait again: reload (key cmd+r) or click the thing again.")
            }
            countProgress(t, acted: acted)
            DispatchQueue.main.async { [weak self] in self?.nextTurn() }
            return
        }
        if acted { waitStreak = 0 }
        // A reply with only a verdict line (memory loop), no command:
        if !acted && !t.looked && t.commandLines == 0 && t.rejected == 0 && t.refused == 0,
           let lastCheck = t.modelLines.last(where: { $0.hasPrefix("check ") }) {
            let verdict = String(lastCheck.dropFirst(6)).lowercased()
            if verdict.hasPrefix("ok") || verdict.hasPrefix("correct") || verdict.hasPrefix("right") {
                // "check ok" alone: the last action did what this step needed. Move on instead
                // of waiting for `next` (live: Qwen wrote check ok, then typed the text again).
                // The same checks as for `next` (it used to skip them).
                if !lastActionFailed && actedEver {
                    // The last thing it did was look at files, so "check ok" may only be about what it
                    // saw. Live 22 Dec: "check ok, the folder has 12 photos. Next I need to see what each
                    // shows", no command, and VeloDive said "Done" with nothing renamed. Ask once; a
                    // second "check ok" means yes, unless nothing was changed in the whole run.
                    if lookedLast, !(changedSomething && askedIfDoneTurn == t.number - 1) {
                        askedIfDoneTurn = t.number
                        if !changedSomething { uselessTurns += 1 }
                        Log.info("turn \(t.number): bare check ok right after looking; asking if everything is done", "brain")
                        if uselessTurns >= 3 {
                            finish(false, "Stopped: it only looked at the files and wrote no next step.")
                            return
                        }
                        feedback.append("You looked at the files, and your reply had no command. Is everything they asked for done? "
                                        + "If yes, write done with a short summary (or `say` the answer, if they asked a question). "
                                        + "If not, write the next command now.")
                        commandOutputs = shownOutputs
                        pendingSheet = shownSheet
                        DispatchQueue.main.async { [weak self] in self?.nextTurn() }
                        return
                    }
                    if autoTickedTurn == t.number {
                        // An acknowledgment of the action code already ticked off: on to the next turn.
                        DispatchQueue.main.async { [weak self] in self?.nextTurn() }
                        return
                    }
                    if let why = claimProblem() {
                        Log.info("turn \(t.number): bare check ok refused — \(self.forLog(why))", "brain")
                        feedback.append("Not done yet: \(why)")
                        DispatchQueue.main.async { [weak self] in self?.nextTurn() }
                        return
                    }
                    finishClaim(nil, t, acted: false)   // advances the plan step, or ends after the last one
                    return
                }
            } else if t.verdictContradicted {
                // "check wrong" alone, overruled by VeloDive's check of the same fact (it was told why).
                DispatchQueue.main.async { [weak self] in self?.nextTurn() }
                return
            } else if !nudgedFix {
                // "check wrong …" with no command: one nudge to act on it (not a wasted reply).
                nudgedFix = true
                feedback.append("You saw a mistake but wrote no command. Now write ONE command that fixes it "
                                + "(key cmd+z undoes typing, key cmd+w closes a window, key esc cancels, or click the right thing).")
                DispatchQueue.main.async { [weak self] in self?.nextTurn() }
                return
            }
        }
        if acted { nudgedFix = false }
        if !acted && !t.looked && t.refusedBeforeSending > 0 && t.refused == 0 {
            // Refused before anything was sent (a repeat, an old number, no text field focused):
            // safe, and the reason went back to the model. More room than unusable replies, but
            // not endless (live: three refused repeats used to end a run that could recover).
            refusedStreak += 1
            if refusedStreak >= 5 {
                finish(false, "Stopped: its next steps were refused 5 times in a row (nothing was sent).")
                return
            }
            if refusedStreak >= 3 {
                feedback.append("Your last \(refusedStreak) actions were refused before anything was sent. Read why above and do "
                                + "something different: another element, a keyboard shortcut, a menu, or say what blocks you.")
            }
        } else if !acted && !t.looked {
            uselessTurns += 1
            if t.modelLines.isEmpty { feedback.append("Your reply had no commands. Write one command per line.") }
            if uselessTurns >= 3 {
                finish(false, t.refused > 0 ? "Stopped: its next steps were refused 3 times in a row."
                                            : "Stopped: the model's last 3 replies couldn't be used.")
                return
            }
        } else {
            uselessTurns = 0
        }
        countProgress(t, acted: acted)
        // `look` (or wait) on a turn that already had a picture: the page is probably still
        // loading, so the next picture is taken once the window stops changing (up to 1 s).
        if !acted, t.looked, t.screenshot != nil, !config.dryRun, sharingNow(), let p = capturePID(nil) {
            visualSettle(p, maxWait: 1, expectContent: BrowserScreen.isBrowser(t.snapshot)) { [weak self] in
                self?.nextTurn()
            }
            return
        }
        // Every acting line already settled right after it ran (run()), so the next turn
        // can read the screen at once.
        DispatchQueue.main.async { [weak self] in
            self?.nextTurn()
        }
    }

    /// The element a press or a click lands on, when the list knows it.
    static func target(of a: Action, in s: ScreenSnapshot) -> UIElement? {
        switch a {
        case .press(let n): return s.element(n)
        case .click(.global(let x, let y), _, _): return Safety.element(at: CGPoint(x: x, y: y), in: s)
        default: return nil
        }
    }

    /// What the person reads and hears at the end: the answer said in this turn, else the model's
    /// own summary, else an answer said the turn before, else what was done.
    private func closingText(_ summary: String?, _ t: TurnState) -> String {
        if let answer = t.said.last { return answer }
        if let s = summary ?? pendingDone.flatMap({ $0 }), !s.isEmpty { return s }
        if lastAnswerTurn >= t.number - 1, let answer = lastAnswer { return answer }
        return runSummary()
    }

    /// Ends the run on a finish claim that needs no more checking.
    private func finishClaim(_ summary: String?, _ t: TurnState, acted: Bool) {
        // With a plan, `next` / `done` finishes the current step; the run ends after the last one.
        if advancePlanStep(summary ?? pendingDone.flatMap { $0 }) { return }
        let text = closingText(summary, t)
        // A claim made without seeing anything (no picture, no elements) proves nothing.
        let blind = t.screenshot == nil && (!t.snapshot.axAvailable || t.snapshot.elements.isEmpty)
        if blind && actedEver && !acted {
            let app = t.snapshot.appName.isEmpty ? "the app" : t.snapshot.appName
            finish(false, "VeloDive couldn't see \(app) to check the result. \(text)")
            return
        }
        // Before the run ends as done: one short, separate check that must find proof (DoneJudge),
        // unless VeloDive's own check already confirmed the last action.
        if shouldJudge(text) {
            judgeDone(text, t)
            return
        }
        finishLastStep()
        finish(!AgentRun.reportsFailure(text), text)
    }

    /// Why a finish claim (done, next, a bare "check ok") can't be accepted now, or nil. The app's
    /// facts are judged against the step being finished (live: a correct "next" after typing was
    /// refused 5 times because the whole request also said "press enter"). VeloDive's ✗ on the last
    /// action blocks a claim once; the same claim again is believed (the result may have been on
    /// screen before the action).
    private func claimProblem() -> String? {
        if lastActionFailed { return "the last action failed. Look at the screen and fix that first." }
        let lastStep = plan.map { $0.isLastStep || $0.finishedAll } ?? true
        if lastStep, let open = files.question(config.text) { return open }
        let text = lastStep ? config.text : (plan?.currentGoal ?? config.text)
        let shown = (snapshot?.elements ?? []).flatMap { [$0.title, $0.value ?? ""] }.filter { !$0.isEmpty }
        if factsRefusals < 2, let why = AgentRun.factsContradict(text, lastFacts, shown: shown, typed: lastRunTyped) {
            factsRefusals += 1
            return why
        }
        if let v = codeVerdict, v.passed == false, claimBlockedFor != turnNumber - 1 {
            claimBlockedFor = turnNumber
            return "VeloDive checked your last action: ✗ \(v.text). If the screen already shows the step is done anyway, write next (or done) again."
        }
        return nil
    }

    /// The separate done check runs when the run acted, VeloDive didn't confirm the last action
    /// itself, and it hasn't already said "not done" twice.
    private func shouldJudge(_ text: String) -> Bool {
        // Off (the user's choice, 20 Dec 2026): the model's own done, written on a fresh picture,
        // ends the run. Live: the song played, the model said done, and this second check rejected it
        // ("not proof the first search result was played"), so the run went on clicking.
        if config.planner?.model.isMuseGlimmer == true || config.vision?.model.isMuseGlimmer == true { return false }
        guard actedEver, !config.dryRun, judgeRejections < 3, (config.planner ?? config.vision) != nil else { return false }
        if AgentRun.reportsFailure(text) { return false }
        return !verdictCoversRequest()
    }

    /// VeloDive's ✓ on the last action proves the WHOLE request only when that action was the request:
    /// an open/switch for "open X", or typing for a write request that asks for nothing after it (no
    /// send, search, Enter). Anything else goes to the judge (a typed message isn't a sent one).
    private func verdictCoversRequest() -> Bool {
        guard let v = codeVerdict, v.passed == true, let rec = lastActed else { return false }
        switch rec.action {
        case .open, .switchTo:
            return AgentRun.onlyOpens(config.text, rec.action)
        case .type, .typeInto:
            let low = " " + config.text.lowercased() + " "
            let more = [" send", " search", " enter", " return", " submit", " post", " press", " reply", " email", " mail",
                        " message", " text ", " play", " click", " save", " then ", " and "]
            return !more.contains { low.contains($0) } && AgentRun.factsContradict(config.text, lastFacts) == nil
        default:
            return false
        }
    }

    /// Asks the model, in a fresh call with no chat history, whether the whole request is done,
    /// with the facts, the last actions and what they did, VeloDive's checks and a fresh picture.
    /// REJECT: the run goes on with the reason (twice at most); ACCEPT or no clear answer: it ends.
    private func judgeDone(_ text: String, _ t: TurnState) {
        guard let client = config.planner ?? config.vision else { finishLastStep(); finish(true, text); return }
        emit(.thinking("Checking that it's really done"))
        let pid = targetPID ?? (t.snapshot.pid > 0 ? t.snapshot.pid : nil)
        let t0 = nowMillis()
        let ask: (Screenshot?) -> Void = { [weak self] shot in
            guard let self = self, !self.finished else { return }
            let facts = pid.flatMap { AgentRun.factsProvider?($0) } ?? self.lastFacts
            self.judgeCall = DoneJudge.ask(client, request: self.config.text, facts: facts, history: self.history,
                                           checks: self.codeChecks, picture: shot, commands: self.recentCommandOutputs) { [weak self] v in
                guard let self = self else { return }
                self.judgeCall = nil
                guard !self.finished else { return }
                self.emit(.timing("done check", nowMillis() - t0))
                Log.info("done check by \(client.model.name): \(v.accepted == true ? "ACCEPT" : v.accepted == false ? "REJECT" : "unclear") "
                         + "— \(self.forLog(v.reason)) (\(Int(nowMillis() - t0)) ms)", "brain")
                if v.accepted == false {
                    self.judgeRejections += 1
                    if self.judgeRejections >= 3 {
                        // Rejected three times: with a picture it saw, that is "not done"; without one
                        // (it could only read facts) the ending stays hedged.
                        if shot != nil {
                            self.finish(false, "Not done. The final check says: \(v.reason)")
                        } else {
                            self.finishLastStep()
                            self.finish(true, text + " (the final check couldn't confirm it: \(v.reason))")
                        }
                        return
                    }
                    self.feedback.append("Not done yet — VeloDive's final check says: \(v.reason) Fix that, then write done.")
                    self.history.append("done -> not accepted by the final check: \(PlannerPrompt.clip(v.reason, 120))")
                    self.pendingDone = nil
                    DispatchQueue.main.async { [weak self] in self?.nextTurn() }
                    return
                }
                self.finishLastStep()
                self.finish(!AgentRun.reportsFailure(text), text)
            }
        }
        if client.model.vision, config.useVision, pictureAllowed(), let p = capturePID(nil) {
            takeTurnPicture(p) { ask($0) }
        } else {
            ask(nil)
        }
    }

    /// A finish claim VeloDive couldn't confirm: one more turn with a fresh look decides.
    private func lookAgain(_ summary: String?, _ t: TurnState, acted: Bool) {
        pendingDone = .some(closingText(summary, t))
        let what = config.screenSharing && sharingOff == nil ? "picture" : "element list"
        feedback.append("VeloDive could not confirm your last commands. Write done only if the \(what) shows the "
                        + "request is complete; otherwise write the commands that finish it.")
        needLook = config.vision != nil && config.useVision
        countProgress(t, acted: acted)
        DispatchQueue.main.async { [weak self] in self?.nextTurn() }
    }

    /// Re-reads the elements and checks the turn's unconfirmed actions against them; when a
    /// press, click, key or scroll shows no effect yet, once more 300 ms later.
    private func quickConfirm(_ t: TurnState, _ done: @escaping (Bool, ScreenSnapshot?) -> Void) {
        let start = nowMillis()
        let effects = t.unconfirmed.contains(where: AgentRun.isEffect)
        func attempt(_ n: Int) {
            readScreen { [weak self] snap in
                guard let self = self, !self.finished else { return }
                let ok = AgentRun.confirms(t, now: snap)
                if ok || n >= 2 || !effects {
                    self.emit(.timing("quick check", nowMillis() - start))
                    Log.info("turn \(t.number): done \(ok ? "confirmed" : "not confirmed") by re-reading "
                             + "\(snap.appName.isEmpty ? "the app" : snap.appName) (\(n) read\(n > 1 ? "s" : ""), "
                             + "\(Int(nowMillis() - start)) ms)", "brain")
                    done(ok, snap)
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    guard let self = self, !self.finished else { return }
                    attempt(n + 1)
                }
            }
        }
        attempt(1)
    }

    /// The settle after a planner line (see settle). An action that confirmed itself (typed
    /// text read back) and is followed by `done` needs no wait: nothing else runs in this turn
    /// and the run ends. An app Control opened and confirmed (`ready`) needs only a moment.
    /// Otherwise the full settle, so the next line or turn sees the change.
    private func settleLine(_ action: Action, pid: pid_t?, verified: Bool, ready: Bool, _ t: TurnState,
                            then: @escaping () -> Void) {
        // Strokes of one drawing, and command lines, run straight after each other: one look after the last.
        let chained: Bool = {
            guard let nextLine = t.queue.first, case .action(let n) = nextLine.cmd else { return false }
            if action.isContinuous && n.isContinuous { return true }
            if action.isLine, n.isLine { return true }
            return false
        }()
        if chained {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
                guard let self = self, !self.finished else { return }
                then()
            }
            return
        }
        let limit = AgentRun.settleTime(action)
        guard verified, !config.dryRun, limit > 0 else {
            settle(after: action, more: true, pid: pid, ready: ready, visual: true, then: then)
            return
        }
        let start = nowMillis()
        func poll() {
            if AgentRun.nextIsDone(t) || (nowMillis() - start) / 1000 >= limit {
                then()
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.015) { [weak self] in
                guard let self = self, !self.finished else { return }
                poll()
            }
        }
        poll()
    }

    static func nextIsDone(_ t: TurnState) -> Bool {
        guard let first = t.queue.first, case .action(.done) = first.cmd else { return false }
        return true
    }

    /// A press, click, key or scroll: confirmed only by a change on screen.
    static func isEffect(_ a: Action) -> Bool {
        switch a {
        case .press, .click, .key, .scroll, .drag, .draw, .mouse(.up, _): return true
        default: return false
        }
    }

    /// The unconfirmed actions of a turn that wrote done can be checked by one re-read: text
    /// typed into a field (it must show in a field's value), and at most one press, click,
    /// key or scroll (the screen must have changed; with two, a change could be either's).
    static func quickCheckable(_ t: TurnState) -> Bool {
        guard !t.unconfirmed.isEmpty else { return false }
        var effects = 0
        for a in t.unconfirmed {
            switch a {
            case .type(let s), .typeInto(_, let s):
                if collapse(s).isEmpty { return false }
            case .press, .click, .key, .scroll:
                effects += 1
            default:
                return false
            }
        }
        return effects <= 1
    }

    /// The re-read confirms the turn's unconfirmed actions: each typed text shows in a field,
    /// and a press, click, key or scroll changed something besides the text typed this turn.
    static func confirms(_ t: TurnState, now: ScreenSnapshot) -> Bool {
        guard now.axAvailable, !now.elements.isEmpty else { return false }
        for a in t.unconfirmed {
            switch a {
            case .type(let s), .typeInto(_, let s):
                if !shows(s, in: now) { return false }
            default:
                break
            }
        }
        guard t.unconfirmed.contains(where: isEffect) else { return true }
        return effectSignature(now, typed: t.typed) != effectSignature(t.snapshot, typed: t.typed)
    }

    /// Typed text shows in some field's value (values are one line, cut at 80 characters).
    static func shows(_ text: String, in s: ScreenSnapshot) -> Bool {
        let want = TextMatch.norm(text)
        guard !want.isEmpty else { return false }
        let probe = String(want.prefix(30))
        return s.elements.contains { e in
            guard !e.isSecure, var v = e.value, !v.isEmpty else { return false }
            if v.hasSuffix("…") { v.removeLast() }
            return TextMatch.norm(v).contains(probe)
        }
    }

    static func collapse(_ s: String) -> String {
        return s.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// What a press, click, key or scroll can change: window, elements, labels, values, enabled
    /// state. Never focus (typing moves it). After typing, also not the text fields' values or
    /// the window title ("Edited"), which the typing itself changed.
    static func effectSignature(_ s: ScreenSnapshot, typed: Bool) -> Int {
        var h = Hasher()
        h.combine(s.appName)
        if !typed { h.combine(s.windowTitle ?? "") }
        h.combine(s.elements.count)
        for e in s.elements {
            h.combine(e.role)
            h.combine(e.title)
            h.combine(e.enabled)
            h.combine(e.context ?? "")
            if !(typed && PlannerPrompt.isTextInput(e.role)) { h.combine(e.value ?? "") }
        }
        return h.finalize()
    }

    /// "check my calendar" after "open Calendar": the request asked for nothing more than that
    /// app (or site or folder), so `done` right after opening it is believable. "write hi in
    /// TextEdit" is not: done after "open TextEdit" is dropped and the next turn looks.
    static func onlyOpens(_ request: String, _ action: Action) -> Bool {
        let target: String
        switch action {
        case .open(let s), .switchTo(let s): target = s
        default: return false
        }
        let have = Set(PlannerPrompt.words(target))
        let openish: Set<String> = ["launch", "start", "run", "see", "view", "check", "bring", "pull", "get", "up",
                                    "switch", "back", "focus", "display", "look", "application", "window", "folder",
                                    "website", "site", "page"]
        let wanted = PlannerPrompt.requestWords(request)
        guard !wanted.isEmpty else { return false }
        for w in wanted where !openish.contains(w) {
            let covered = have.contains { h in h == w || (h.count >= 4 && w.count >= 4 && (h.hasPrefix(w) || w.hasPrefix(h))) }
            if !covered { return false }
        }
        return true
    }

    /// A step repeated right after it went in means the model didn't see that it worked: a `type`
    /// (the same text twice is never what was asked), or a click when the whole request is one
    /// click ("click the wifi icon in the menu bar": no "and", "then" or comma).
    static func repeatMeansDone(_ command: PlannerCommand, request: String) -> Bool {
        switch command {
        case .action(.type): return true
        case .action(.click):
            let lower = request.lowercased()
            let verbs: Set<String> = ["click", "press", "tap", "select", "choose", "hit"]
            guard let first = PlannerPrompt.words(request).first, verbs.contains(first) else { return false }
            return !lower.contains(" and ") && !lower.contains(" then ") && !lower.contains(",") && !lower.contains(";")
        default: return false
        }
    }

    /// Same acting lines as last turn: counted now, judged after the next snapshot.
    private func countProgress(_ t: TurnState, acted: Bool) {
        if acted && t.acted == previousActed { repeatStreak += 1 } else if acted { repeatStreak = 0 }
        if acted { previousActed = t.acted }
    }

    /// "Done", "All set", "I did it", "I've typed it", "Task complete": a say that claims the
    /// request is finished counts like `done`.
    private static let doneClaim = Rx(#"^(?:ok(?:ay)?[,.!]?\s+|great[,.!]?\s+)?(?:done|all done|all set|finished|completed?|task (?:is )?(?:done|complete|completed|finished)|(?:it|that)(?:'s| is| has been) done|i(?:'ve| have)? (?:did|done|finished|completed|opened|typed|wrote|written|entered|searched|created|added|clicked|pressed|made|saved)\b)"#)
    /// "I can't …", "Sorry, …", "Unable to …": the run ends, but not as a success.
    private static let failureReport = Rx(#"^(?:sorry\b|unable to\b|i (?:can't|cannot|can not|couldn't|could not|was unable|wasn't able|am unable|am not able)\b|i'm (?:unable|not able)\b|(?:it|that) (?:didn't|did not) work)"#)

    /// The reply's lines when they are all plain words (at most 3, 300 characters) ending in a
    /// question mark: a question for the user. nil otherwise.
    static func proseQuestion(_ lines: [String]) -> String? {
        let text = lines.map { CommandParser.stripDecoration($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !text.isEmpty, text.count <= 3, text.allSatisfy(CommandParser.isProse),
              let last = text.last, last.hasSuffix("?") else { return nil }
        let q = text.joined(separator: " ")
        return q.count <= 300 ? q : nil
    }

    /// After a `say`: more of the answer, not a command. Bullets and numbers always are ("- Open
    /// Settings"), and so is a sentence; the model's commands are bare lowercase words.
    static func continuesAnswer(_ line: String) -> Bool {
        if line.range(of: #"^([-*•]|\d{1,2}[.)])\s+"#, options: .regularExpression) != nil { return true }
        if line.hasPrefix("<") || line.hasPrefix("```") { return false }
        guard CommandParser.startsCommand(line) else { return true }
        guard let first = line.first, first.isUppercase else { return false }
        let word = line.prefix { $0.isLetter }.lowercased()
        return !["done", "next", "finish", "finished", "complete", "say", "check", "note", "thought", "step"].contains(word)
    }

    /// "check ok | run ls -1 x | grep -i y | done" → ["check ok", "run ls -1 x | grep -i y", "done"].
    /// After a run or type line, a " | " whose next word is not one of VeloDive's own (grep, head,
    /// wc, cat …) belongs to that line: a shell pipe, or text that holds one. Inside a run line's
    /// open double quotes it always does (grep -E "a | b"). Everything else splits as before.
    static func joinedParts(_ line: String) -> [String] {
        var out: [String] = []
        for part in line.components(separatedBy: " | ") {
            guard let last = out.last else { out += splitStep(part); continue }
            let kind = lineKind(last)
            let inQuotes = kind == .run && last.filter { $0 == "\"" }.count % 2 == 1
            if kind != .other && (inQuotes || !CommandParser.startsCommand(part)) {
                out[out.count - 1] = last + " | " + part
            } else {
                out += splitStep(part)
            }
        }
        return out
    }

    /// "step 2: run mkdir x" → ["step 2", "run mkdir x"], and "step 2: Move the files" → ["step 2"]:
    /// the words of the step itself are not a command. Commands are bare lowercase words, the
    /// steps' own words start with a capital ("Open Flat lease.txt" must not open an app).
    static func splitStep(_ part: String) -> [String] {
        guard let r = part.range(of: #"^\s*\**[Ss]tep\s+\d+\**\s*[:.\-–—)]*\**\s+(?=\S)"#, options: .regularExpression) else { return [part] }
        let mark = part[r].trimmingCharacters(in: CharacterSet(charactersIn: " :.-–—)*"))
        let rest = String(part[r.upperBound...])
        guard rest.first?.isLowercase == true, CommandParser.startsCommand(rest) else { return [mark] }
        return [mark, rest]
    }

    private enum LineKind { case run, text, other }
    private static func lineKind(_ line: String) -> LineKind {
        guard case .command(.action(let a)) = CommandParser.parse(line.trimmingCharacters(in: .whitespaces)) else { return .other }
        switch a {
        case .shell, .findFiles, .readFile: return .run
        case .type, .typeInto: return .text
        default: return .other
        }
    }

    /// "check ok", "Check: wrong …", "note …": a memory line (the text after the keyword).
    static func memoryLine(_ line: String, keyword: String) -> String? {
        let l = line.lowercased()
        guard l.hasPrefix(keyword + ":") || l.hasPrefix(keyword + " ") || l.hasPrefix(keyword + "-") else { return nil }
        let rest = line.dropFirst(keyword.count).trimmingCharacters(in: CharacterSet(charactersIn: " :-"))
        return rest.isEmpty ? nil : rest
    }

    /// "step 2" (also "Step 2:"), and nothing else on the line.
    static func stepNumber(_ line: String) -> Int? {
        guard let r = memoryLine(line, keyword: "step") else { return nil }
        return Int(r.trimmingCharacters(in: CharacterSet(charactersIn: " .:*")))
    }

    /// Adds a fact to the run's memory (no duplicates, the newest 12 kept).
    func remember(_ fact: String) {
        let f = fact.trimmingCharacters(in: .whitespaces)
        guard !f.isEmpty, !notes.contains(f) else { return }
        notes.append(f)
        if notes.count > 12 { notes.removeFirst(notes.count - 12) }
    }

    /// The no-repeat key of an action, or nil for actions that may repeat (scroll, arrows, tab,
    /// space, page keys, wait/say/done). Clicks at the same spot (±8 pt) share a key.
    /// The no-repeat key, with presses keyed on the element as listed (its role and place), not its
    /// number: a toggle whose label flips ("Play (k)" → "Pause (k)") gets a new #N but is the same
    /// button (review: the Play/Pause loop slipped past the number-based key).
    static func repeatKey(_ a: Action, in s: ScreenSnapshot?) -> String? {
        if case .press(let n) = a, let el = s?.element(n) {
            return "press:\(el.role)@\(Int(el.center.x / 8)),\(Int(el.center.y / 8))"
        }
        return repeatKey(a)
    }

    /// A key that may repeat (space, arrows, tab, Return…), for the back-and-forth trail only.
    static func freeKey(_ a: Action) -> String? {
        guard case .key(let k) = a else { return nil }
        return "freekey:" + k.lowercased().replacingOccurrences(of: " ", with: "")
    }

    /// Counts a step that was done before on exactly the same screen; anything new starts over.
    /// Only pressing listed controls, opening apps and run lines count. A click on a point or a key
    /// done before says nothing either way: a page or game that isn't in the list can have moved on.
    /// The same step twice in a row isn't a circle ("skip five songs").
    func countCircle(_ action: Action, _ snap: ScreenSnapshot) {
        // A list that is nearly empty, or cut short, can't tell one screen from the next.
        guard snap.axAvailable, snap.elements.count >= 3, snap.elements.count < 300 else { return }
        // Moving on to the next thing in a way the list may not show.
        var movedOn = false
        switch action {
        case .draw, .drag, .mouse(.up, _), .scroll: movedOn = true
        case .key(let k): movedOn = ["up", "down", "left", "right", "tab", "pageup", "pagedown"].contains(k.lowercased())
        default: break
        }
        if movedOn { lap = []; circleSteps = 0; return }
        var key: String
        var counts = true
        switch action {
        case .shell(let c): key = "run:" + c
        case .findFiles, .readFile: key = AgentRun.commandLine(action)
        case .open(let a), .switchTo(let a): key = "open:" + a.lowercased()
        default:
            guard let k = AgentRun.repeatKey(action, in: snap) else { return }
            key = k
            if case .press = action {} else { counts = false }
        }
        var h = Hasher()
        h.combine(AgentRun.structureSignature(snap))
        for e in snap.elements where !e.role.contains("slider") && !e.role.contains("progress") { h.combine(e.value) }
        key += "|\(h.finalize())"
        defer { lastStepSeen = key }
        if stepsSeen.insert(key).inserted {
            lap = []; circleSteps = 0
        } else if counts, key != lastStepSeen, !lap.insert(key).inserted {
            circleSteps = AgentRun.circleLimit
        }
    }

    /// The screen's shape without values: window, roles, labels, focus. A playing video's time and
    /// slider change every look; they mustn't hide a loop.
    static func structureSignature(_ s: ScreenSnapshot) -> Int {
        var h = Hasher()
        h.combine(s.appName)
        h.combine(s.windowTitle ?? "")
        h.combine(s.elements.count)
        for e in s.elements {
            h.combine(e.role)
            if !e.role.contains("slider") && !e.role.contains("progress") { h.combine(e.title) }
            h.combine(e.focused)
        }
        return h.finalize()
    }

    static func repeatKey(_ a: Action) -> String? {
        switch a {
        case .type(let text): return "type:" + text.lowercased().trimmingCharacters(in: .whitespaces)
        case .typeInto(_, let text): return "type:" + text.lowercased().trimmingCharacters(in: .whitespaces)
        case .press(let n): return "press:\(n)"
        case .click(let p, let b, let n):
            switch p {
            case .global(let x, let y): return "click:\(Int(x / 8)),\(Int(y / 8)),\(b.rawValue),\(n)"
            case .grid(let x, let y): return "gclick:\(Int(x / 5)),\(Int(y / 5)),\(b.rawValue),\(n)"
            }
        case .key(let k):
            let n = k.lowercased().replacingOccurrences(of: " ", with: "")
            let free = ["up", "down", "left", "right", "tab", "space", "pageup", "pagedown", "shift+tab",
                        "shift+down", "shift+up", "backspace", "delete", "enter", "return"]
            return free.contains(n) ? nil : "key:" + n
        case .open(let s): return "open:" + s.lowercased()
        default: return nil
        }
    }

    /// The names of the snapshot's elements that contain the words (a waitfor's "already there").
    static func namesMatching(_ label: String, in s: ScreenSnapshot) -> Set<String> {
        let want = collapse(label).lowercased()
        guard !want.isEmpty else { return [] }
        return Set(s.elements.compactMap { e -> String? in
            let t = collapse(e.title).lowercased()
            return t.contains(want) ? t : nil
        })
    }

    /// The field a typing action writes into: #N, or the focused element for a bare `type`.
    static func typeTarget(_ a: Action, _ s: ScreenSnapshot) -> UIElement? {
        switch a {
        case .typeInto(let n, _): return s.element(n)
        case .type: return s.elements.first { $0.focused }
        default: return nil
        }
    }

    /// Did the typing land in its field? true: read back or seen in the app's facts; false: read
    /// back and missing, or the focused field's text doesn't have it; nil: can't tell.
    static func typingLanded(_ a: Action, _ r: ActionResult, pid: pid_t, before: [String]) -> Bool? {
        let text: String
        switch a {
        case .type(let s), .typeInto(_, let s): text = s
        default: return nil
        }
        // A bare type into a one-line field that still held old text: the words land after it
        // ("cat videosjazz piano"), even though the read-back finds them. Not landed right.
        if case .type = a, !FocusCheck.isTextArea(before), let old = FocusCheck.focusedValue(before),
           !TextMatch.norm(old).isEmpty, let facts = factsProvider?(pid), let now = FocusCheck.focusedValue(facts) {
            let n = TextMatch.norm(now), w = TextMatch.norm(text)
            if n != w, n.hasPrefix(TextMatch.norm(old)), n.contains(w) { return false }
        }
        if r.verified == true { return true }
        if r.verified == false { return false }
        let want = TextMatch.norm(text)
        guard !want.isEmpty, let facts = factsProvider?(pid), let v = FocusCheck.focusedValue(facts) else { return nil }
        return TextMatch.norm(v).contains(String(want.prefix(60)))
    }

    /// A command that changes something on screen (not say/done/next/wait/look).
    static func isActing(_ c: PlannerCommand) -> Bool {
        switch c {
        case .elementClick, .labeledClick: return true
        case .waitFor: return false
        case .action(let a):
            switch a {
            case .say, .done, .wait, .look: return false
            default: return true
            }
        }
    }

    static func isTyping(_ c: PlannerCommand) -> Bool {
        if case .action(let a) = c {
            switch a {
            case .type, .typeInto: return true
            default: return false
            }
        }
        return false
    }

    static func isEnterKey(_ c: PlannerCommand) -> Bool {
        if case .action(.key(let k)) = c {
            let n = k.lowercased().trimmingCharacters(in: .whitespaces)
            return n == "enter" || n == "return"
        }
        return false
    }

    /// "thought find the trash in the dock" / "Thought: …": the clicker's tiny plan (≤ 15 words kept).
    static func thought(_ line: String) -> String? {
        let l = line.lowercased()
        guard l.hasPrefix("thought:") || l.hasPrefix("thought ") || l.hasPrefix("thought-") else { return nil }
        let rest = line.dropFirst("thought".count).trimmingCharacters(in: CharacterSet(charactersIn: " :-"))
        let words = rest.split(separator: " ").prefix(15)
        return words.isEmpty ? nil : words.joined(separator: " ")
    }

    /// "click 500 300", "doubleclick …", "rightclick …", "click #4": a pointer line.
    static func isClickLine(_ line: String) -> Bool {
        let l = line.lowercased()
        return ["click", "doubleclick", "double-click", "double click", "rightclick", "right-click", "right click", "tap"]
            .contains { l.hasPrefix($0) }
    }

    static func claimsDone(_ text: String) -> Bool {
        return doneClaim.matches(text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "’", with: "'"))
    }

    static func reportsFailure(_ text: String) -> Bool {
        return failureReport.matches(text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "’", with: "'"))
    }

    /// A model line safe for the log: text typed into a password field is hidden.
    static func redacted(_ line: String, _ s: ScreenSnapshot) -> String {
        guard case .command(.action(let a)) = CommandParser.parse(line) else { return line }
        switch a {
        case .typeInto(let n, _) where s.element(n)?.isSecure == true: return "type #\(n) [hidden]"
        case .type where s.elements.contains(where: { $0.focused && $0.isSecure }): return "type [hidden]"
        default: return line
        }
    }

    /// The run's summary when the model wrote a bare `done`: what it did, in plain words
    /// ("Opened TextEdit, then typed “I am Ali”"), not command lines.
    /// One or two actions read well; a chain of them, or a command line, doesn't ("Typed “…”, then
    /// pressed ⇥, then clicked"): then the request itself, which is what got done.
    func runSummary() -> String {
        guard !doneParts.isEmpty else { return "Done" }
        let did = AgentRun.joinSummary(doneParts)
        let plain = doneParts.count <= 2 && !did.contains("Running “")
        return plain ? did : "Done: \(PlannerPrompt.oneLine(config.text))"
    }

    /// The person a messaging request names: "text mom I'm late" -> "mom", "send a message to
    /// John saying hi" -> "john". nil when it names nobody ("reply to this", "text me").
    static func recipient(_ request: String) -> String? {
        let c = SpokenCommand(request)
        guard let g = recipientRx.groups(SpokenCommand(text: c.lower)), let name = g.first, !name.isEmpty else { return nil }
        let vague: Set<String> = ["me", "the", "a", "an", "this", "that", "him", "her", "them", "everyone", "back", "it", "my",
                                  "someone", "somebody", "all"]
        return vague.contains(name) ? nil : name
    }

    private static let recipientRx = Rx(#"^(?:text|imessage|message|msg|tell|ping|dm|reply to|write to|send\s+(?:a\s+|an\s+)?(?:text|message|imessage|dm|whatsapp)\s+to)\s+(?:my\s+)?([a-z][a-z'-]*)(?:[\s,.!?].*)?$"#)

    /// The open chat and the person the request names, when `action` would send a message in a
    /// chat app (Return, a typed line ending in a new line, a Send button) and that person is
    /// neither in the chat's title nor in a To field. nil otherwise.
    static func wrongChat(_ action: Action, _ s: ScreenSnapshot, request: String) -> (open: String, wanted: String)? {
        guard Safety.isMessageApp(s), !Safety.isEmailApp(s), let who = recipient(request) else { return nil }
        let sends: Bool
        switch action {
        case .key(let k):
            let keys = KeyCombo.parts(k)
            sends = keys == ["enter"] || keys == ["cmd", "enter"]
        case .type(let t), .typeInto(_, let t):
            sends = t.hasSuffix("\n")
        case .press(let n):
            sends = s.element(n).map { $0.title.lowercased().contains("send") } ?? false
        case .click(.global(let x, let y), _, _):
            sends = Safety.element(at: CGPoint(x: x, y: y), in: s).map { $0.title.lowercased().contains("send") } ?? false
        default:
            sends = false
        }
        guard sends else { return nil }
        let title = s.windowTitle ?? ""
        if title.lowercased().contains(who) { return nil }
        // A new message: the person is in its To field.
        let toFields = s.elements.filter { e in
            let t = e.title.lowercased()
            return t.hasPrefix("to") || t.contains("recipient")
        }
        if toFields.contains(where: { ($0.value ?? "").lowercased().contains(who) }) { return nil }
        return (title.isEmpty ? "this chat" : title, who)
    }

    /// Lines that point at the screen as it was read: an element number or a picture point.
    static func pointsAtScreen(_ a: Action) -> Bool {
        switch a {
        case .press, .typeInto, .click, .scroll(_, _, .some): return true
        default: return false
        }
    }

    /// An action after which the element list and picture are out of date: Return, a ⌘
    /// shortcut other than editing ones (⌘N, ⌘T, ⇧⌘N, ⌘F, ⌘[ …), typed text that ends in a
    /// new line, pressing or clicking anything but a text field or a checkbox-like control
    /// (a button, link, row, tab, menu or pop-up opens, creates or navigates). Not Esc: it
    /// only closes what is on top, and the window's own elements stay.
    static func changesScreen(_ a: Action, _ s: ScreenSnapshot) -> Bool {
        switch a {
        case .key(let k):
            let keys = KeyCombo.parts(k)
            if keys == ["enter"] || keys == ["cmd", "enter"] { return true }
            guard keys.contains("cmd") else { return false }
            return !TurnState.keyKeepsFocus(k) && !editingShortcuts.contains(keys)
        case .type(let t), .typeInto(_, let t):
            return t.hasSuffix("\n")
        case .press(let n):
            return s.element(n).map { !keepsScreen($0.role) } ?? true
        case .click(let p, _, _):
            if case .global(let x, let y) = p, let e = Safety.element(at: CGPoint(x: x, y: y), in: s) { return !keepsScreen(e.role) }
            return true
        default:
            return false
        }
    }

    /// ⌘ shortcuts that edit or format in place (the elements stay the same).
    static let editingShortcuts: [Set<String>] = [
        ["cmd", "b"], ["cmd", "i"], ["cmd", "u"], ["cmd", "="], ["cmd", "-"], ["cmd", "0"], ["cmd", "left"],
        ["cmd", "right"], ["cmd", "up"], ["cmd", "down"], ["cmd", "shift", "left"], ["cmd", "shift", "right"],
    ]

    /// Controls whose press leaves the screen as it is: text fields (focus), checkboxes,
    /// switches, sliders, steppers.
    static func keepsScreen(_ role: String) -> Bool {
        let r = role.lowercased()
        if Safety.isTextInput(r) || PlannerPrompt.isTextInput(r) { return true }
        return ["checkbox", "switch", "toggle", "slider", "stepper", "colorwell", "incrementor"].contains { r.contains($0) }
    }

    static func expectsChange(_ a: Action) -> Bool {
        switch a {
        case .press, .click, .drag, .draw, .mouse(.up, _): return true
        case .key(let k): return k == "enter" || k.hasPrefix("cmd+")
        default: return false
        }
    }

    /// Actions after which keys and presses reach a different app.
    static func changesApp(_ a: Action) -> Bool {
        switch a {
        case .open, .switchTo, .quit: return true
        case .key(let k):
            let keys = KeyCombo.parts(k)
            return keys == ["cmd", "tab"] || keys == ["cmd", "shift", "tab"]
        default: return false
        }
    }

    /// A cheap fingerprint of what's on screen: window, elements, values, focus.
    static func signature(_ s: ScreenSnapshot) -> Int {
        var h = Hasher()
        h.combine(s.appName)
        h.combine(s.windowTitle ?? "")
        h.combine(s.elements.count)
        for e in s.elements {
            h.combine(e.role)
            h.combine(e.title)
            h.combine(e.value ?? "")
            h.combine(e.focused)
            h.combine(e.enabled)
        }
        return h.finalize()
    }
}
