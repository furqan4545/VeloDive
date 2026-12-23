// Running a request through the agent and turning its events into HUD states, plus the
// confirmation flow: HUD Confirm/Cancel, Esc to cancel, or "yes"/"no" by voice or typed. A
// confirmation that times out (15 s) is a NO, and so is one superseded by a stop, a new request
// or a problem that replaces it on screen. (No keyboard Confirm: see ConfirmKeys.)

import AppKit
import VeloDiveShared

enum RequestOrigin: Equatable {
    case voice
    case typed
    case cli(id: String)
}

extension VeloDiveAppController {
    static let confirmationSeconds: Double = 15

    /// Runs `text` with the user's act mode. `observer` sees every event of this run, even
    /// after it was superseded (the CLI channel uses it to finish its record).
    func runRequest(_ text: String, origin: RequestOrigin, dryRun: Bool = false,
                    observer: ((AgentEvent) -> Void)? = nil) {
        if pendingConfirmation != nil { answerConfirmation(false, by: "a new request", silent: true) }
        stopSpeaking()          // a new request cuts off whatever VeloDive is still saying
        checkCloudModelConnected()   // signed out elsewhere (velodive-cli): local models take over
        currentOrigin = origin
        runID += 1
        let id = runID
        currentHeard = text
        currentStep = "Working on it"
        lastSaid = nil
        lastAsked = nil
        lastAnswer = nil
        lastAloud = nil
        nextAloud = nil
        currentFiles = nil
        openQuestion = nil      // this request is the answer, or something new
        lastFailure = nil
        trail = []
        // Hands-free: the person keeps working while VeloDive does the task, so it acts in the
        // background (pointer and keyboard stay theirs) and their typing and mouse never stop it;
        // only Stop (on the window, shown on hover), "stop" or Esc twice do (21 Dec 2026).
        currentRunMode = settings.handsFree ? .background : settings.actMode
        runStartedAt = nowMillis()
        aiViewFeed?.reset()   // never show the last run's picture
        planFeed?.reset()
        hud.setPlan(nil)      // the last request's ticks stayed above this one's steps
        roleFeed?.reset()
        aiViewFeed?.modelName = viewingModelShortName   // "GUI-Owl is viewing Safari"
        phase = .acting
        showHUD(.acting(step: "Working on it", heard: text))
        Log.info("run #\(id) (\(origin == .voice ? "voice" : origin == .typed ? "typed" : "cli"), \(currentRunMode.rawValue)\(dryRun ? ", dry run" : ""))", "run")
        deps.speaker?.holdPreparing(true)   // no "On it" line is made while a request runs
        if mayTalkBack { deps.speaker?.holdOutput(true) }   // replies start on a warm output
        acknowledgeRequest(text)      // "On it" out loud (Acknowledge.swift)

        // "Your runs" per model (Settings › AI Model): every run that asked a model, even one a
        // newer request replaced. Dry runs act on nothing, so they don't count.
        // Per job too ("As planner" / "As clicker"): the turn's model says which job it did.
        let stats: RunStatsRecorder? = dryRun ? nil : RunStatsRecorder(
            plannerName: plannerClient?.model.name, clickerName: settings.useVisionFallback ? visionClient?.model.name : nil,
            roleHint: { [weak self] in self?.roleFeed?.current?.role })
        deps.agent.run(text: text, mode: currentRunMode, dryRun: dryRun) { [weak self] event in
            observer?(event)
            if let run = stats?.observe(event), let me = self {
                me.store.addRun(run.1, model: run.0, defaults: me.settings.defaults)
                for r in stats?.roleRuns ?? [] {
                    me.store.addRoleRun(r.stats, role: r.role, model: r.model, defaults: me.settings.defaults)
                }
            }
            guard let self = self, id == self.runID else { return }
            self.acknowledgementSees(event)
            self.handle(event)
        }
    }

    private func handle(_ event: AgentEvent) {
        switch event {
        case .started:
            break
        case .instant(let description):
            // No model works on an instant command: the role line from understanding goes.
            roleFeed?.reset()
            // Not a step of its own: the action that follows is ("Open Calculator", "Opening
            // Calculator" and "Opened Calculator" stood under each other).
            step(description)
        case .thinking(let detail):
            if detail.hasPrefix("Asking ") {
                // "Asking qwen4:35b-a3b": the role line says who and for which job; the step
                // line says what is happening.
                let note = roleNote(asking: String(detail.dropFirst("Asking ".count)))
                roleFeed?.set(note)
                step(note.role == .planner ? (note.reason == nil ? "Planning the steps" : "Deciding what to do") : "Looking at the screen")
            } else {
                step(detail.isEmpty ? "Thinking" : detail)
            }
        case .step(let action, let label):
            if case .say(let s) = action { lastSaid = VeloDiveAppController.lines(s) }
            // VeloDive may post a real (HID) click now; the HUD sits top-centre over the user's
            // apps and must not catch it. Until the result comes back it lets clicks through.
            hud.passesClicksThrough = VeloDiveAppController.mayClick(action)
            switch action {
            case .say, .wait, .look, .done: break
            default: showTrail(adding: label)
            }
            stepLabel = label
            step(label)
        case .result(let action, let result):
            hud.passesClicksThrough = false
            if !result.ok {
                lastFailure = result.message
                if trail.last == stepLabel { trail.removeLast() }     // it didn't happen
                // The log never holds a file's name.
                switch action {
                case .findFiles, .readFile: Log.info("step failed: looking for a file or reading it", "files")
                default: Log.info("step failed: \(String(describing: action).prefix { $0 != "(" }) (\(result.message.count) letters of why)", "run")
                }
            }
        case .needsConfirmation(let prompt, let reply):
            hud.passesClicksThrough = false
            askConfirmation(prompt, reply: reply)
        case .aloud(let text):
            nextAloud = text
        case .said(let text):
            (lastAloud, nextAloud) = (nextAloud, nil)
            lastSaid = VeloDiveAppController.lines(text)
            step(VeloDiveAppController.lines(text))
        case .asked(let question):
            (lastAloud, nextAloud) = (nextAloud, nil)
            lastAsked = VeloDiveAppController.lines(question)
            lastAnswer = nil
            lastSaid = lastAsked
            Log.info("a question for the user (\(question.count) letters)", "run")     // it may name a file
        case .answered(let text, let offer):
            (lastAloud, nextAloud) = (nextAloud, nil)
            // Kept apart all the way: the answer is shown like any reply, the offer is the question under it.
            lastSaid = VeloDiveAppController.lines(text)
            // One question, on one line: a new line in it would be read as the end of a sentence.
            let q = VeloDiveAppController.lines(offer).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            (lastAnswer, lastAsked) = q.isEmpty ? (nil, nil) : (lastSaid, q)
            Log.info("an answer (\(text.count) letters) and an offer (\(offer.count))", "run")
        case .files(let files, let more):
            currentFiles = FileList(files: files, more: more)
            FileIcons.prepare(files)       // there by the time the card opens
            Log.info("files to show: \(files.count), \(more) more", "files")
        case .timing(let label, let ms):
            Log.debug("\(label): \(Int(ms)) ms", "run")
        case .finished(let success, let summary):
            finishRun(success: success, summary: VeloDiveAppController.lines(summary))
        }
    }

    /// The brain gave no steps: the ones already done, ticked, above the one it is on.
    private func showTrail(adding next: String) {
        if planFeed?.current == nil, !trail.isEmpty {
            hud.setPlan(PlanProgress(steps: trail, current: trail.count, trail: true))
        }
        if trail.last != next { trail.append(next) }
    }

    /// The steps for the last card: the brain's own (all done when the request is), else what was
    /// done when that was more than one thing.
    private func stepsTaken(finished: Bool) -> PlanProgress? {
        if let p = planFeed?.current { return finished ? p.finished : p }
        return trail.count > 1 ? PlanProgress(steps: trail, current: trail.count, trail: true) : nil
    }

    /// The model writes a reply on one line, with \n where a new line goes.
    static func lines(_ s: String) -> String { s.replacingOccurrences(of: "\\n", with: "\n") }

    /// The job of a turn the agent sent to `name`: the Clicker's model clicks, the Planner's
    /// plans. One model for both: the Brain's last word (VeloDiveModelRole), else planning first.
    private func roleNote(asking name: String) -> ModelRoleNote {
        let s = store
        let display = ModelRoles.name(forModelNamed: name, models: [s.planner, s.vision].compactMap { $0 } + (s.llmReport?.models ?? []), catalog: s.modelCatalog)
        let isPlanner = plannerClient.map { ModelNames.sameTag($0.model.name, name) } ?? false
        let isClicker = visionClient.map { ModelNames.sameTag($0.model.name, name) } ?? false
        let current = roleFeed?.current
        let role: ModelRole
        if isClicker && !isPlanner { role = .clicker }
        else if isPlanner && !isClicker { role = .planner }
        else { role = current?.role ?? .planner }
        // Keep a reason the Brain gave for this same planning call ("Pop-up appeared").
        let reason = (current?.role == .planner && role == .planner && current?.model == display) ? current?.reason : nil
        return ModelRoleNote(role: role, model: display, reason: reason)
    }

    /// Actions the executor may carry out with a real pointer click at an element or point.
    static func mayClick(_ action: Action) -> Bool {
        switch action {
        case .click, .press, .typeInto, .scroll, .drag, .draw, .mouse: return true
        default: return false
        }
    }

    private func step(_ text: String) {
        currentStep = text
        refreshStatus()
        guard phase == .acting else { return }
        showHUD(.acting(step: text, heard: currentHeard))
    }

    private func finishRun(success: Bool, summary: String) {
        aiCursor?.runEnded()
        confirmationTimer?.invalidate(); confirmationTimer = nil
        pendingConfirmation = nil
        updateConfirmKeys()
        hud.passesClicksThrough = false
        phase = .finished
        currentStep = nil
        deps.speaker?.holdPreparing(false)
        Log.info("run finished: \(success ? "ok" : "failed")", "run")
        if let p = aiViewFeed?.current {
            Log.info("AI view: last picture showed \(p.appName ?? "the screen") \(Int(p.frame.width))×\(Int(p.frame.height)) pt", "hud")
        }
        aiViewFeed?.reset()
        let steps = stepsTaken(finished: success && (lastAsked == nil || lastAnswer != nil))
        planFeed?.reset()
        roleFeed?.reset()
        // Out loud too, when Speak replies is on (TalkBack.swift).
        speakRunResult(success: success, summary: summary)
        deps.speaker?.holdOutput(false)

        if success, let q = lastAsked {
            // The next request is the answer, said or typed in the box under the question.
            showOpen(.question(q, heard: currentHeard, steps: steps, files: currentFiles, answer: lastAnswer))
            return
        }
        if success {
            // The whole reply on screen (22 Dec 2026), with time to read it: ~3 words a second and
            // a few seconds over, longer while the voice is still saying it (HUDController.holdsOpen).
            // A long one has no timer: it opens at the reading size and stays until it is closed.
            let text = summary.isEmpty ? (lastSaid ?? "Done") : summary
            let card = HUDState.done(summary: text, heard: currentHeard, steps: steps, files: currentFiles)
            // With files under it the next words are probably about them ("open the second one").
            if card.files != nil { showOpen(card); return }
            let words = Double(text.split(whereSeparator: { $0.isWhitespace }).count)
            showHUD(card, hideAfter: min(40, max(10, words / 3 + 6)))
            return
        }
        var problem = Problem(summary.isEmpty ? "That didn't work." : summary,
                              fix: "Try saying it another way, or press \(KeyCombo.commandPanel.display) to type it.")
        if store.planner == nil, summary == noModelMessage || summary.hasPrefix("Muse Glimmer") || summary.hasPrefix("Kinglet isn't running") {
            // Other words wouldn't help: the message says what would.
            problem.fix = nil
            problem.actionTitle = "Open Settings"
            problem.action = .openSettings(.brain)
        } else if summary.hasPrefix("Muse Glimmer ") || summary.hasPrefix("Kinglet is starting") {
            problem.fix = nil
        } else if deps.permissions.state(.accessibility) != .granted {
            let ax = ProblemText.needsAccessibility()
            problem.fix = ax.message + " " + (ax.fix ?? "")
            problem.actionTitle = ax.actionTitle
            problem.action = ax.action
        } else if let f = lastFailure, f != summary {
            problem.fix = f
        }
        showProblem(problem, ofRun: true)
    }

    /// A card the person's next words belong to: it stays two minutes, or with a long text to read until it is
    /// closed, and comes back after a cough.
    private func showOpen(_ card: HUDState) {
        let long = card.reply.map(HUDView.needsReading) ?? false
        let seconds = long ? Double.infinity : VeloDiveAppController.questionSeconds, now = nowMillis()
        openQuestion = (card, now, now + seconds * 1000)
        showHUD(card, hideAfter: seconds)
    }

    // MARK: - Confirmation

    private func askConfirmation(_ prompt: String, reply: @escaping (Bool) -> Void) {
        if let previous = pendingConfirmation { previous(false) }   // one question at a time
        pendingConfirmation = reply
        confirmationPrompt = prompt
        confirmationShownAt = nowMillis()
        confirmationRemaining = VeloDiveAppController.confirmationSeconds
        phase = .confirming
        Log.info("asking for confirmation", "run")
        confirmKeys.disable()   // a fresh grace period for the new question
        updateConfirmKeys()
        showConfirmation()
        speakConfirmation(prompt)
        startConfirmationCountdown()
    }

    /// Esc cancels the pending question from any app, except while the Command panel is open:
    /// then Esc closes the panel and a typed "no" + Return reaches handleRequestText.
    func updateConfirmKeys() {
        let panelOpen = commandPanel?.isVisible == true
        if pendingConfirmation != nil && !panelOpen {
            if !confirmKeys.isEnabled {
                confirmKeys.enable(onCancel: { [weak self] in self?.answerConfirmation(false, by: "Esc") })
            }
        } else {
            confirmKeys.disable()
        }
    }

    private func showConfirmation() {
        showHUD(.confirming(prompt: confirmationPrompt, secondsLeft: Int(ceil(confirmationRemaining))))
    }

    private func startConfirmationCountdown() {
        confirmationTimer?.invalidate()
        confirmationTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            guard let self = self, self.pendingConfirmation != nil else { timer.invalidate(); return }
            self.confirmationRemaining -= 1
            if self.confirmationRemaining <= 0 {
                timer.invalidate()
                Log.info("confirmation timed out: no", "run")
                self.answerConfirmation(false, by: "timeout", silent: true)
                self.showProblem(ProblemText.confirmationTimedOut())
                return
            }
            if self.phase == .confirming { self.showConfirmation() }
        }
    }

    /// Talking to answer: hold the clock so the answer can't time out mid-sentence.
    func pauseConfirmationCountdown() {
        confirmationTimer?.invalidate()
        confirmationTimer = nil
    }

    /// Back to the question after an utterance that wasn't an answer (or was silence).
    func resumeConfirmation() {
        guard pendingConfirmation != nil else {
            // The question closed meanwhile (timed out or stopped): don't leave the answer's
            // "Listening"/"Transcribing" up with nothing behind it.
            if !recording && (phase == .listening || phase == .transcribing) {
                phase = .idle
                hud.hide(animated: false)
            }
            return
        }
        confirmationRemaining = max(confirmationRemaining, 5)
        phase = .confirming
        showConfirmation()
        startConfirmationCountdown()
    }

    /// Answers the pending question once. `by` is for the log ("button", "voice", "Esc"…).
    func answerConfirmation(_ yes: Bool, by: String, silent: Bool = false) {
        guard let reply = pendingConfirmation else { return }
        // A click within 0.3 s of the question appearing wasn't a decision.
        if yes, by == "button", nowMillis() - confirmationShownAt < 300 { return }
        pendingConfirmation = nil
        confirmationTimer?.invalidate(); confirmationTimer = nil
        replyAfterAcknowledgement = nil     // the question waiting behind "On it" is answered already
        updateConfirmKeys()
        // The click or key that answered must not count as "user took over" in foreground mode.
        ignoreUserInputUntil = nowMillis() + 800
        Log.info("confirmation answered \(yes ? "yes" : "no") by \(by)", "run")
        if !silent {
            phase = .acting
            showHUD(.acting(step: yes ? "Confirmed" : "Cancelled", heard: currentHeard))
        }
        reply(yes)
    }
}
