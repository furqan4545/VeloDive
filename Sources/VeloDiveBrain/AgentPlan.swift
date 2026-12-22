// Plan-then-act inside a run (the plan, prompts and window watch are in TaskPlan.swift).
//
//  1. startPlanning: ONE short call to the planner (config.planner: Settings.plannerModelID, the
//     biggest capable installed model by default, else the active vision model) with the whole
//     screen's picture (or the element list when it can't see). A leading "open X" runs meanwhile.
//  2. Every clicker turn gets the plan with ✓/●/○ and "Now: step N"; its `next` / `done` (GUI-Owl's
//     terminate, UI-TARS' finished) finishes that step only (advancePlanStep).
//  3. planGate, before every clicker turn: the interruption detector (no model) compares the screen
//     with the one the last turn acted on: a new window (any app, system prompts, banners), a new
//     sheet/dialog in the app, a failed action, the clicker asking or stuck, another app in front;
//     plus 3 turns without progress on a step. Any of these sends the CURRENT picture and the run's
//     context to the planner, which writes the steps that are left (or asks the user, or stops).
// Main queue only, like the rest of the run.

import Foundation
import AppKit
import VeloDiveShared

extension AgentRun {
    /// Turns this run may take: maxTurns per plan step (at most 30), or maxTurns without a plan.
    /// Never lower than turnFloor: a re-plan that shortens the plan doesn't cut the turns the run
    /// already has (at most 40 in all).
    var maxTurnsNow: Int {
        guard let p = plan else { return max(config.maxTurns, min(60, turnFloor)) }
        return min(60, max(min(30, max(config.maxTurns, config.maxTurns * max(1, p.steps.count))), turnFloor))
    }

    // MARK: - The first plan

    /// The leading instant open for the planner. A web address names the default browser it opens in:
    /// without it qwen4 planned "Open Safari (click the Safari icon in the Dock)" while YouTube was
    /// already opening in Microsoft Edge.
    static func beingDoneLine(_ a: Action) -> String {
        let line = AgentRun.commandLine(a)
        guard case .open(let target) = a else { return line }
        let low = target.lowercased()
        guard low.hasPrefix("http://") || low.hasPrefix("https://"), let url = URL(string: target),
              let app = NSWorkspace.shared.urlForApplication(toOpen: url) else { return line }
        let browser = app.deletingPathExtension().lastPathComponent
        return "\(line) in \(browser), the default browser (it opens there by itself; don't open another browser)"
    }

    func startPlanning(leadOpen: Action?) {
        guard plan == nil, !planPending, let client = config.planner, PlanGate.canPlan(client.model),
              PlanGate.wants(config.text) else { return }
        planPending = true
        self.leadOpen = leadOpen
        let name = client.model.name
        TaskPlan.postRole("planning", model: name)
        emit(.thinking("Planning with \(name)"))
        // The screen before anything runs: the interruption detector's first baseline. Never
        // VeloDive itself (its own window can be in front for a moment): live, that made "Claude came
        // to the front" re-plans (~2.6 s each) before any action, 16 of 47 re-plans in a day.
        let nowFront = NSWorkspace.shared.frontmostApplication
        stepFrontPID = nowFront.map { $0.processIdentifier == getpid() ? 0 : $0.processIdentifier } ?? 0
        stepWindows = Set(WindowWatch.list().map { $0.id })
        // Plan on the screen the person was looking at when they spoke: understanding can take half
        // a minute on Muse Glimmer, and they may have switched apps meanwhile. Live, 20 Dec: "play
        // 90s Tokyo" with that video in YouTube's suggestions in Edge; by planning time Claude was in
        // front, and the plan became open Edge, go to YouTube, search, play the first result.
        let spoken = spokenFront.flatMap { $0.isTerminated ? nil : $0 }
        let front = spoken ?? (nowFront?.processIdentifier == getpid() ? nil : nowFront)
        let switched = spoken != nil && spoken?.processIdentifier != nowFront?.processIdentifier
        let spokenPicture = switched ? spokenShot : nil
        let t0 = nowMillis()
        let ask: (ScreenSnapshot?, Screenshot?) -> Void = { [weak self] snap, shot in
            guard let self = self, !self.finished else { return }
            var user = PlanPrompt.first(request: self.config.text, snapshot: snap, picture: shot,
                                        beingDone: leadOpen.map { AgentRun.beingDoneLine($0) }, heard: self.heard)
            if spokenPicture != nil, let app = spoken?.localizedName {
                let now = nowFront?.localizedName.map { " (\($0) is in front now)" } ?? ""
                user = user.replacingOccurrences(of: "The picture is the whole screen right now",
                                                 with: "The picture is the whole screen as it was when the person spoke")
                user += "\nThe person was looking at \(app) when they spoke and has switched apps since\(now). "
                    + "Plan on that picture: \(app) is still open as shown. A step that needs \(app) in front says Switch to \(app)."
            }
            self.logPrompt("plan", user)
            let tAsk = nowMillis()
            self.planCall = PlanCall.ask(client, user: user, picture: shot, think: self.config.thinkFirst) { [weak self] reply, error in
                guard let self = self else { return }
                self.planCall = nil
                guard !self.finished else { return }
                if shot != nil { Log.info("plan: picture ready \(Int(tAsk - t0)) ms after the request", "brain") }
                self.firstPlanArrived(reply, error, name: name, t0: t0)
            }
        }
        if client.model.vision, pictureAllowed(), let app = front {
            // The whole screen in whole-screen mode (the app's window otherwise), plus the names
            // of what is in the app: "the 1st, 3rd and 5th" must become full names before anything
            // moves (live: after the 1st file went to the Trash the icons shifted, and the "3rd"
            // and "5th" deleted were the budget and the meeting notes, not memes).
            let bare = AgentRun.bareSnapshot(app)
            readScreen { [weak self] snap in
                guard let self = self, !self.finished else { return }
                let s = snap.pid == app.processIdentifier && !snap.elements.isEmpty ? snap : bare
                if let shot = spokenPicture {
                    ask(s, shot)
                } else {
                    self.takePlanPicture(app.processIdentifier) { shot in ask(s, shot) }
                }
            }
        } else {
            readScreen { snap in ask(snap, nil) }
        }
    }

    private func firstPlanArrived(_ reply: PlanCall.Reply?, _ error: String?, name: String, t0: Double) {
        planPending = false
        defer {
            let waiting = planWaiters
            planWaiters = []
            waiting.forEach { $0() }
        }
        guard let r = reply, let answer = r.answer else {
            Log.info("plan: none from \(name) after \(Int(nowMillis() - t0)) ms (\(error ?? "no numbered steps in “\(forLog(PlannerPrompt.clip(PlannerPrompt.oneLine(reply?.raw ?? ""), 200)))”")); "
                     + "the clicker works on the whole request", "brain")
            return
        }
        emit(.timing("planning", r.millis))
        switch answer {
        case .steps(let steps):
            let p = TaskPlan(steps: steps, plannerName: name)
            if let lead = leadOpen, steps.count > 1, AgentRun.isOpenStep(steps[0], lead) { p.markFirstDone() }
            plan = p
            p.remember("Planned: " + steps.enumerated().map { "\($0.offset + 1). \(TaskPlan.goal($0.element))" }.joined(separator: "; "))
            Log.info("plan by \(name): \(steps.count) steps in \(Int(r.millis)) ms (first token \(Int(r.firstTokenMillis)) ms, "
                     + "\(r.outputTokens) tokens, \(Int(nowMillis() - t0)) ms from the request):\n\(forLog(p.checklist(markNow: false)))", "brain")
            p.post()
        case .ask(let q):
            Log.info("plan: \(name) asks the user first: \(forLog(q))", "brain")
            askUser(q)
        case .stop(let why), .done(let why):
            Log.info("plan: \(name) answered “\(forLog(why))” instead of steps; the clicker works on the whole request", "brain")
        }
    }

    /// Runs `k` once the first planning call is answered (at once when none is on its way).
    func whenPlanReady(_ k: @escaping () -> Void) {
        if planPending { planWaiters.append(k) } else { k() }
    }

    /// "Open TextEdit (…)" while the instant path is opening TextEdit: that step is done.
    static func isOpenStep(_ step: String, _ action: Action) -> Bool {
        let target: String
        switch action {
        case .open(let s), .switchTo(let s): target = s
        default: return false
        }
        let goal = TaskPlan.goal(step).lowercased()
        guard ["open ", "launch ", "start ", "switch to ", "go to ", "bring "].contains(where: { goal.hasPrefix($0) }) else { return false }
        let words = PlannerPrompt.words(target.replacingOccurrences(of: ".com", with: "")).filter { $0.count >= 3 }
        return !words.isEmpty && words.allSatisfy { goal.contains($0) }
    }

    // MARK: - Clicker turns

    /// The plan block for a VeloDive-lines clicker turn (PlannerPrompt.Turn.plan), or nil.
    func planBlock() -> String? {
        guard let p = plan, let step = p.currentStep else { return nil }
        return "Plan for the whole task (✓ done, ● now, ○ next):\n" + p.checklist()
            + "\nNow: step \(p.current + 1) of \(p.steps.count) — \(PlannerPrompt.oneLine(step).trimmingCharacters(in: CharacterSet(charactersIn: " ."))). Do only this step. "
            + (p.isLastStep ? "One action per reply. When the picture shows the whole request is done, reply with check ok and done only (no action)."
                            : "One action per reply. If the picture already shows this step is done (now or from before), reply with check ok and next only (no action) — never redo it.")
    }

    /// The instruction for a GUI-Owl / UI-TARS clicker turn: the current step, or the request.
    func clickerInstruction() -> String {
        guard let p = plan, let step = p.currentStep else { return config.text }
        return step
    }

    /// The step's text for checks that used to read the whole request ("done right after open").
    var stepOrRequest: String { return plan?.currentGoal ?? config.text }

    /// Before each clicker turn: interruptions and stuck steps go to the planner first.
    func planGate(_ snap: ScreenSnapshot, _ shot: Screenshot?, _ go: @escaping (Screenshot?) -> Void) {
        guard let p = plan, !p.finishedAll, let client = config.planner else { announceClicking(); go(shot); return }
        var reason = pendingReplan
        pendingReplan = nil
        let detected = detectInterruption(snap)
        if reason == nil { reason = detected }
        if reason == nil, p.stepNoProgress >= 3 {
            reason = "The clicking model made no progress on step \(p.current + 1) in \(p.stepNoProgress) turns."
        } else if reason == nil, p.stepTurns >= 6 {
            reason = "Step \(p.current + 1) has taken \(p.stepTurns) turns without being finished."
        }
        guard let why = reason, planCallsLeft > 0 else {
            announceClicking()
            p.stepTurns += 1
            go(shot)
            return
        }
        planCallsLeft -= 1
        replan(why, snap, shot, client) { [weak self] newShot in
            guard let self = self, !self.finished else { return }
            self.announceClicking()
            self.plan?.stepTurns += 1
            go(newShot ?? shot)
        }
    }

    func announceClicking() {
        guard !announcedClicking, let c = config.vision ?? config.planner else { return }
        announcedClicking = true
        TaskPlan.postRole("clicking", model: c.model.name)
    }

    /// The planner looks at the current screen with the run's context and rewrites the steps left.
    private func replan(_ why: String, _ snap: ScreenSnapshot, _ shot: Screenshot?, _ client: LLMClient,
                        _ go: @escaping (Screenshot?) -> Void) {
        guard let p = plan else { go(shot); return }
        let name = client.model.name
        let handlingPopUp = why.hasPrefix("A ") || why.contains("appeared") || why.contains("came to the front")
        Log.info("plan: interruption/re-plan — \(forLog(why)) — asking \(name) with the current screen", "brain")
        announcedClicking = false
        TaskPlan.postRole("planning", model: name, reason: handlingPopUp ? "Handling a pop-up" : "Re-planning")
        emit(.thinking(handlingPopUp ? "Pop-up appeared — asking \(name) what to do" : "Asking \(name) for a new plan"))
        let send: (Screenshot?) -> Void = { [weak self] picture in
            guard let self = self, !self.finished else { return }
            let last = self.history.suffix(3).map { $0 }
            let user = PlanPrompt.revise(request: self.config.text, plan: p, what: why, lastActions: last, snapshot: snap,
                                         picture: picture, heard: self.heard)
            self.logPrompt("re-plan", user)
            self.planCall = PlanCall.ask(client, user: user, picture: picture, think: self.config.thinkFirst) { [weak self] reply, error in
                guard let self = self else { return }
                self.planCall = nil
                guard !self.finished else { return }
                self.revisionArrived(reply, error, why: why, name: name, snap: snap) { go(picture) }
            }
        }
        if shot == nil, client.model.vision, pictureAllowed(), snap.pid > 0 {
            takePlanPicture(snap.pid) { send($0) }
        } else {
            send(shot)
        }
    }

    private func revisionArrived(_ reply: PlanCall.Reply?, _ error: String?, why: String, name: String,
                                 snap: ScreenSnapshot, _ go: @escaping () -> Void) {
        guard let p = plan else { go(); return }
        guard let r = reply, let answer = r.answer else {
            Log.info("plan: no usable revision from \(name) (\(error ?? "“\(forLog(PlannerPrompt.clip(PlannerPrompt.oneLine(reply?.raw ?? ""), 160)))”")); keeping the plan", "brain")
            go()
            return
        }
        emit(.timing("re-planning", r.millis))
        p.revisions += 1
        p.remember("Detected: \(why)")
        switch answer {
        case .steps(let rest):
            // The turns the run already has stay: at least one step's worth after this turn.
            turnFloor = max(turnFloor, maxTurnsNow, turnNumber + config.maxTurns)
            p.replaceRemaining(rest)
            // The step at this index is a new one now: its own end state, judged from this screen.
            stepConditionFor = p.current
            stepCondition = p.currentStep.flatMap { StepCondition.parse($0) ?? StepCondition.guess($0) }
            stepConditionAtStart = stepCondition.map { $0.satisfied(snap, turnFacts ?? lastFacts) }
            autoTickedTurn = -1
            p.remember("Revised: " + rest.map(TaskPlan.goal).joined(separator: "; "))
            Log.info("plan revised by \(name) in \(Int(r.millis)) ms (revision \(p.revisions)):\n\(forLog(p.checklist(markNow: false)))", "brain")
            p.post()
            // A fresh start for the step: the guards judge the new step, not the old one.
            repeatStreak = 0
            previousActed = []
            prefillTried = false
            lookOnlyTurns = 0
            feedback.append("The plan was updated (\(PlannerPrompt.clip(PlannerPrompt.oneLine(why), 120))). Now: step \(p.current + 1) — "
                            + PlannerPrompt.oneLine(p.currentStep ?? ""))
            go()
        case .ask(let q):
            Log.info("plan: \(name) says to ask the user: \(forLog(q))", "brain")
            history.append("say \(PlannerPrompt.clip(q, 80))")
            askUser(q)
        case .stop(let reason):
            Log.info("plan: \(name) says stop: \(forLog(reason))", "brain")
            finish(false, reason)
        case .done(let summary):
            Log.info("plan: \(name) says the request is complete: \(forLog(summary))", "brain")
            while !p.finishedAll { p.advance() }
            p.post()
            finish(true, summary)
        }
    }

    // MARK: - Steps finishing

    /// The clicker's `next` / `done` (or its trained finish action) ends the current step. true =
    /// the run goes on with the next step; false = no plan, or that was the last step (finish as before).
    func advancePlanStep(_ summary: String?) -> Bool {
        guard let p = plan, !p.finishedAll else { return false }
        let stepText = p.currentStep ?? ""
        if p.isLastStep { return false }      // the last step ends the run: finishClaim's checks decide
        stepAdvanced(p, stepText, summary)
        feedback.append("Step \(p.current) is done. Now step \(p.current + 1): \(PlannerPrompt.oneLine(p.currentStep ?? ""))")
        DispatchQueue.main.async { [weak self] in self?.nextTurn() }
        return true
    }

    /// Marks the current step done and resets what belongs to the old step.
    private func stepAdvanced(_ p: TaskPlan, _ stepText: String, _ summary: String?) {
        p.advance()
        p.remember("Step done: " + TaskPlan.goal(stepText))
        p.post()
        Log.info("plan: step \(p.current) done\(summary.map { " (\(forLog($0)))" } ?? ""); now step \(p.current + 1): \(forLog(p.currentStep ?? ""))", "brain")
        pendingDone = nil
        repeatStreak = 0
        previousActed = []
        prefillTried = false
        lookOnlyTurns = 0
        uselessTurns = 0
        refusedStreak = 0
        // Mistakes seen on the old step are about the old step (live: 12 stale "mistake seen" notes,
        // 6 of them false, crowded the model's memory).
        notes.removeAll { $0.hasPrefix("Mistake seen") }
        stepCondition = nil
        stepConditionAtStart = nil
        stepConditionFor = -1
    }

    /// The last step's claim was accepted by every check: mark it done for the HUD.
    func finishLastStep() {
        guard let p = plan, !p.finishedAll, p.isLastStep else { return }
        p.advance()
        p.post()
        Log.info("plan: all \(p.steps.count) steps done", "brain")
    }

    /// Code ticks a step off: the step's checkable end state (StepCondition) was false when the
    /// step began and is true now, after an action. The model needs no "check ok | next" turn
    /// (live: 10 of 30 turns were only that). true = the step moved on (not the last step).
    func autoStepCheck(_ snap: ScreenSnapshot, _ facts: [String]) -> Bool {
        guard let p = plan, !p.finishedAll, let step = p.currentStep else { return false }
        if stepConditionFor != p.current {
            stepConditionFor = p.current
            stepCondition = StepCondition.parse(step) ?? StepCondition.guess(step)
            stepConditionAtStart = stepCondition.map { $0.satisfied(snap, facts) }
            if let c = stepCondition {
                Log.info("plan: step \(p.current + 1) end state “\(self.forLog(c.description))”: \(stepConditionAtStart == true ? "already true" : "not yet")", "brain")
            }
            // Already done when the step begins, and the end state IS the step (a guessed "Open Safari"
            // → Safari in front, "Type X into the box" → the box holds X): tick it off now instead of
            // a "next" turn. Live: "type cat videos" was already done by the step before. A planner's
            // [check: app Preview] that happens to be true (another file open) only marks atStart.
            guard let c = stepCondition, stepConditionAtStart == true, c.kind == .app || c.kind == .field, !p.isLastStep,
                  StepCondition.guess(step) == c else { return false }
            Log.info("plan: step \(p.current + 1) is already done — \(self.forLog(c.description))", "brain")
            autoTickedTurn = turnNumber
            autoTickedStep = p.current
            stepAdvanced(p, step, "already done: \(c.description)")
            feedback.append("Step \(p.current) was already done (VeloDive checked: \(c.description)). Now step \(p.current + 1): "
                            + PlannerPrompt.oneLine(p.currentStep ?? ""))
            stepConditionFor = p.current
            stepCondition = p.currentStep.flatMap { StepCondition.parse($0) ?? StepCondition.guess($0) }
            stepConditionAtStart = stepCondition.map { $0.satisfied(snap, facts) }
            return true
        }
        guard let c = stepCondition, stepConditionAtStart == false, lastActed != nil, !p.isLastStep,
              c.satisfied(snap, facts) else { return false }
        Log.info("plan: step \(p.current + 1) ticked off by code — \(forLog(c.description))", "brain")
        autoTickedTurn = turnNumber
        autoTickedStep = p.current
        let stepText = step
        stepAdvanced(p, stepText, "VeloDive checked: \(c.description)")
        feedback.append("Step \(p.current) is done (VeloDive checked: \(c.description)). Now step \(p.current + 1): "
                        + PlannerPrompt.oneLine(p.currentStep ?? ""))
        // The new step's end state is judged from this screen on.
        stepConditionFor = p.current
        stepCondition = p.currentStep.flatMap { StepCondition.parse($0) ?? StepCondition.guess($0) }
        stepConditionAtStart = stepCondition.map { $0.satisfied(snap, facts) }
        return true
    }

    /// The previous clicker turn's effect on the step (checkProgress): no change → one more turn without progress.
    func notePlanProgress(changed: Bool, screenChanged: Bool?) {
        guard let p = plan, !p.finishedAll, p.stepTurns > 0 else { return }
        if (changed || screenChanged == true) && repeatStreak == 0 {
            p.stepNoProgress = 0
        } else {
            p.stepNoProgress += 1
        }
    }

    /// The clicker said something instead of acting (a question, "I can't"): the planner decides
    /// first, once per step. true = handled (the next turn starts after the planner).
    func routeSaidToPlanner(_ text: String) -> Bool {
        // An answer the step asked for ends the run as before; a question or "I can't" goes to the planner.
        let t = text.trimmingCharacters(in: .whitespaces)
        guard t.hasSuffix("?") || AgentRun.reportsFailure(t) else { return false }
        guard let p = plan, !p.finishedAll, planCallsLeft > 0, !p.stepHandled.contains("said") else { return false }
        p.stepHandled.insert("said")
        history.append("say \(PlannerPrompt.clip(text, 80))")
        pendingReplan = "The clicking model stopped and said: “\(PlannerPrompt.clip(PlannerPrompt.oneLine(text), 160))”"
        DispatchQueue.main.async { [weak self] in self?.nextTurn() }
        return true
    }

    // MARK: - The interruption detector (no model, ~1-3 ms)

    /// Something new since the last clicker turn that the step didn't ask for, in one line, or nil.
    /// The baseline then moves to this screen, so the same window or dialog fires once.
    func detectInterruption(_ snap: ScreenSnapshot) -> String? {
        guard let p = plan else { return nil }
        let windows = WindowWatch.list()
        let dialog = AgentRun.dialogKey(snap)
        let beforeWindows = stepWindows
        let beforePID = stepFrontPID
        let beforeDialog = stepDialogKey
        let actedSince = actedSinceBaseline
        defer {
            stepWindows = Set(windows.map { $0.id })
            stepFrontPID = snap.pid
            stepDialogKey = dialog
            actedSinceBaseline = false
        }
        let step = (p.currentStep ?? "").lowercased()
        let request = config.text.lowercased()
        let lastLine = history.last?.lowercased() ?? ""
        let openedSomething = lastLine.hasPrefix("open ") || lastLine.hasPrefix("switch ")
        func expected(_ name: String) -> Bool {
            let n = name.lowercased().trimmingCharacters(in: .whitespaces)
            guard n.count >= 3 else { return false }
            return step.contains(n) || request.contains(n)
        }
        // (c) an action failed (refusals and the user's "no" end the run elsewhere).
        if let f = lastFailure {
            lastFailure = nil
            if !p.stepHandled.contains("fail") {
                p.stepHandled.insert("fail")
                return "An action failed: \(f)"
            }
        }
        // (a) a new window: system prompts and banners always; another app's window unless the step
        // or the request names that app or window, or the last action opened an app.
        if !beforeWindows.isEmpty {
            for w in windows where !beforeWindows.contains(w.id) {
                let label = w.name.isEmpty ? "" : " “\(PlannerPrompt.clip(w.name, 60))”"
                if WindowWatch.isSystemAgent(w) {
                    return "A system window\(label) from \(w.owner) appeared over the work."
                }
                if w.pid == snap.pid || w.pid == beforePID || openedSomething || expected(w.owner) || expected(w.name) { continue }
                return "A window\(label) from \(w.owner) appeared."
            }
        }
        // (b) a sheet, dialog or alert in the app that wasn't there, unless the step is about one.
        if let before = beforeDialog, !dialog.isEmpty, dialog != before, !AgentRun.stepExpectsDialog(step) {
            return "A dialog appeared in \(snap.appName.isEmpty ? "the app" : snap.appName): \(dialog)"
        }
        // (e) another app came to the front without an open/switch the step asked for. Not before
        // the clicker did anything (the baseline was the screen at planning time), never VeloDive, and
        // not when the clicker's own click or press brought it forward: that is the click's result,
        // told to the clicker ("✗ it landed in Claude …"), not a pop-up for the planner.
        // Our own step only when an action went in since the baseline moved (an app the user or an
        // alert brings forward during a wait is still reported).
        let ownStep = actedSince && (lastActed.map { $0.result.newTargetPID == snap.pid || AgentRun.isPointer($0.action) } ?? false)
        if beforePID > 0, beforePID != getpid(), snap.pid > 0, snap.pid != getpid(), snap.pid != beforePID,
           !openedSomething, !expected(snap.appName), !ownStep {
            return "\(snap.appName.isEmpty ? "Another app" : snap.appName) came to the front."
        }
        return nil
    }

    /// The texts of the open sheet / dialog / alert ("Do you want to keep this new document? | Delete | Cancel | Save").
    static func dialogKey(_ s: ScreenSnapshot) -> String {
        let kinds: Set<String> = ["sheet", "dialog", "alert", "system dialog", "systemdialog"]
        let titles = s.elements.filter { e in e.context.map { kinds.contains($0.lowercased()) } ?? false }
            .map { PlannerPrompt.clip(PlannerPrompt.oneLine($0.title), 60) }.filter { !$0.isEmpty }
        return titles.prefix(4).joined(separator: " | ")
    }

    static func stepExpectsDialog(_ step: String) -> Bool {
        let words = ["save", "dialog", "sheet", "panel", "print", "export", "rename", "choose", "font", "format",
                     "confirm", "delete", "erase", "empty", "alert", "popup", "pop-up", "share", "settings", "new document"]
        return words.contains { step.contains($0) }
    }

    /// The planner's picture: the turn's own capture path (the whole screen in whole-screen mode).
    func takePlanPicture(_ pid: pid_t, _ done: @escaping (Screenshot?) -> Void) {
        takeTurnPicture(pid, done)
    }
}
