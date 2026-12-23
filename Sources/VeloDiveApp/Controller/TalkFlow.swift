// Talk key down → record; up → check → transcribe → answer a confirmation or run a request.
// Talking while a request runs cancels it (barge-in). Esc twice stops everything.
//
// Speed: recorder.start() is the very first thing on key down (budget < 80 ms, the engine
// was prepared at launch). Stale-callback guard: `talkGeneration` drops transcriptions that
// newer speech or a stop replaced. It changes only then — never on key down — so a Right
// Option tap or ⌥ shortcut can't silently drop a command that is still being transcribed.

import AppKit
import VeloDiveShared

extension VeloDiveAppController {
    /// Seconds before an un-released talk key stops on its own.
    private static let maxRecordSeconds: TimeInterval = 60
    /// Modifier keys held alone (fn + ⌃): wait this long before showing the HUD or cancelling a
    /// run, so a normal shortcut (⌃fn←, ⌃-click) never flashes anything. Recording starts at once.
    private static let modifiersSettle: TimeInterval = 0.15

    /// The key the user is holding right now, for hints ("Let go of ⌃⌥Space to send").
    private var pressedTalkKeyName: String {
        switch talkSource {
        case .combo?, .modifiers?: return talkKeys?.talkCombo.display ?? store.talkKeyName
        case nil: return store.talkKeyName
        }
    }

    // MARK: - Key down

    func talkDown(_ source: TalkKeys.Source) {
        guard !recording else { return }
        // Keys held alone may still turn out to be a shortcut (⌃fn←): nothing visible or audible
        // happens until they settle. With the mic allowed, recording starts at once (so no
        // word is lost) and the rest waits in beginListeningUI; without it, everything waits.
        if source == .modifiers, deps.permissions.state(.microphone) != .granted {
            deferredTalkDown?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.deferredTalkDown = nil
                self?.talkDownNow(source, settled: true)
            }
            deferredTalkDown = work
            DispatchQueue.main.asyncAfter(deadline: .now() + VeloDiveAppController.modifiersSettle, execute: work)
            return
        }
        talkDownNow(source, settled: source != .modifiers)
    }

    private func talkDownNow(_ source: TalkKeys.Source, settled: Bool) {
        guard !recording else { return }
        if settled { stopSpeaking() }          // talking over VeloDive cuts it off

        // A question is on screen and the mic can't answer it: keep the question (it still
        // takes Confirm/Cancel and Esc) rather than covering it with a mic problem.
        if phase == .confirming, pendingConfirmation != nil, deps.permissions.state(.microphone) != .granted {
            NSSound.beep()
            return
        }

        switch deps.permissions.state(.microphone) {
        case .denied:
            showProblem(ProblemText.micDenied())
            return
        case .notDetermined:
            deps.permissions.request(.microphone) { [weak self] state in
                if state == .granted { self?.prepareRecorderIfAllowed() }
            }
            showProblem(ProblemText.micAsking())
            return
        case .granted:
            break
        }

        // Teach VeloDive My Voice has the mic (Settings): the talk key waits until it's saved.
        if store.voiceTeaching {
            Log.info("talk key ignored: Teach VeloDive My Voice is recording", "talk")
            return
        }
        // Mic first.
        let t0 = nowMillis()
        do {
            try deps.recorder.start()
        } catch {
            Log.error("recorder.start failed: \(error.localizedDescription)", "talk")
            showProblem(ProblemText.micFailed(error))
            return
        }
        recording = true
        deps.agent.prepare()      // after the mic: what the app in front offers, for a short command
        talkSource = source
        bargedIn = false
        pauseHandsFreeForTalk()   // the key owns the mic while held
        Log.info("mic on in \(String(format: "%.1f", nowMillis() - t0)) ms (\(source == .combo ? "combo" : "modifier keys"))", "talk")

        answeringConfirmation = phase == .confirming && pendingConfirmation != nil
        if answeringConfirmation { pauseConfirmationCountdown() }
        let isRunning = phase == .acting || deps.agent.isRunning
        bargeInPending = !answeringConfirmation && isRunning
        loudWindows = 0

        deps.recorder.onLevel = { [weak self] level in
            guard let self = self else { return }
            self.hud.pushLevel(level)
            // Keys held alone: cut in on the running request only once the person speaks
            // (150 ms above -34 dBFS), never for a shortcut held over it.
            guard self.talkSource == .modifiers, self.bargeInPending, self.hudDelayTimer == nil else { return }
            self.loudWindows = level >= 0.4 ? self.loudWindows + 1 : 0
            if self.loudWindows >= 3 { self.bargeIn() }
        }
        maxRecordTimer?.invalidate()
        maxRecordTimer = Timer.scheduledTimer(withTimeInterval: VeloDiveAppController.maxRecordSeconds, repeats: false) { [weak self] _ in
            Log.info("talk key held for \(Int(VeloDiveAppController.maxRecordSeconds)) s; stopping", "talk")
            self?.talkUp(source)
        }
        warmPlannerIfNeeded()

        if source == .modifiers {
            hudDelayTimer?.invalidate()
            hudDelayTimer = Timer.scheduledTimer(withTimeInterval: VeloDiveAppController.modifiersSettle, repeats: false) { [weak self] _ in
                self?.beginListeningUI()
            }
        } else {
            beginListeningUI()
        }
    }

    /// The visible half of key down: cancel a running request (barge-in) and show "Listening".
    /// Keys held alone cut in only once speech is heard (onLevel), so a shortcut held over a
    /// running request leaves it alone.
    private func beginListeningUI() {
        hudDelayTimer = nil
        guard recording else { return }
        if talkSource == .modifiers { stopSpeaking() }   // now it's surely talk
        if bargeInPending, talkSource != .modifiers { bargeIn() }
        phase = .listening
        let hint = answeringConfirmation ? "Say “yes” or “no”, then let go" : "Let go of \(pressedTalkKeyName) to send"
        showHUD(.listening(hint: hint))
    }

    /// Talking over a running request stops it, and anything still being transcribed (a
    /// spoken answer to its question is moot now).
    private func bargeIn() {
        guard bargeInPending else { return }
        bargeInPending = false
        bargedIn = true
        Log.info("barge-in: stopping the running request; what you say next may continue, correct or replace it", "talk")
        talkGeneration += 1
        heldTranscription = nil
        heldText = nil
        pendingSamples = nil
        cancelRun(forNewWords: true)
    }

    // MARK: - Key up

    func talkUp(_ source: TalkKeys.Source) {
        deferredTalkDown?.cancel(); deferredTalkDown = nil
        guard recording else { return }
        let quickTap = hudDelayTimer != nil   // modifier keys let go before they settled
        hudDelayTimer?.invalidate(); hudDelayTimer = nil
        maxRecordTimer?.invalidate(); maxRecordTimer = nil
        if quickTap {
            // A quick tap of the modifier keys is almost always an accident: nothing visible
            // happened yet, so drop it without a word (and leave any running request alone).
            talkCancelled()
            return
        }

        let samples = deps.recorder.stop()
        recording = false
        deps.recorder.onLevel = nil
        resumeHandsFreeAfterTalk()
        let seconds = SpeechGate.seconds(samples)

        let verdict = SpeechGate.check(samples)
        guard verdict == .speech else {
            Log.info("ignored \(String(format: "%.2f", seconds)) s of audio (\(verdict == .tooShort ? "too short" : "silent"))", "talk")
            let detail = verdict == .tooShort ? "Hold \(pressedTalkKeyName) while you speak."
                                              : "It was very quiet. Speak a little closer to the mic."
            endPressWithoutSpeech(notice: ("Didn’t catch that", detail))
            return
        }
        // Keys held alone over a running request: real words came, so they cut in now (if the
        // level check hadn't already).
        if bargeInPending, source == .modifiers { bargeIn() }
        learnVoiceFromTalk(samples)      // Only listen to my voice learns from presses (VoiceOnly.swift)
        let answering = answeringConfirmation
        answeringConfirmation = false
        bargedIn = false
        // New speech replaces anything said earlier that is still being transcribed
        // (hands-free phrases included).
        resetHandsFreeWork()
        talkGeneration += 1
        // The press before this one was still on its way when this one began: its words go in
        // front of these instead of being lost.
        let earlier = answering ? nil : heldText?.trimmingCharacters(in: .whitespacesAndNewlines)
        talkPrefix = (earlier?.isEmpty == false) ? (talkGeneration, earlier!) : nil
        if talkPrefix != nil { Log.info("talk: the last press's words go in front of this one", "talk") }
        heldTranscription = nil
        heldText = nil
        pendingSamples = nil
        transcribe(samples, generation: talkGeneration, answering: answering)
    }

    /// The held modifier keys turned out to be part of a shortcut: drop the audio quietly.
    func talkCancelled() {
        deferredTalkDown?.cancel(); deferredTalkDown = nil
        guard recording, talkSource == .modifiers else { return }
        hudDelayTimer?.invalidate(); hudDelayTimer = nil
        maxRecordTimer?.invalidate(); maxRecordTimer = nil
        _ = deps.recorder.stop()
        recording = false
        deps.recorder.onLevel = nil
        resumeHandsFreeAfterTalk()
        Log.debug("the held keys were a shortcut; recording dropped", "talk")
        endPressWithoutSpeech(notice: nil)
    }

    /// A press that brought no new speech (a tap, silence, a ⌥ shortcut) gives the screen back
    /// to what was there before it: the question, an earlier command still being transcribed,
    /// or — when this press already stopped a running request — a "Stopped" note.
    private func endPressWithoutSpeech(notice: (String, String)?) {
        let answering = answeringConfirmation
        answeringConfirmation = false
        bargeInPending = false
        let stoppedARun = bargedIn
        bargedIn = false
        if answering {
            resumeConfirmation()
            return
        }
        if let deliver = heldTranscription {
            heldTranscription = nil
            heldText = nil
            deliver()
            return
        }
        if transcriptionStillRunning {
            phase = .transcribing
            showHUD(.transcribing(detail: pendingSamples != nil ? "Loading the voice model…" : nil))
            return
        }
        if !stoppedARun, deps.agent.isRunning, pendingConfirmation == nil {
            // Keys held alone over a running request that brought no words never cut in:
            // the request is still going, so its steps show again.
            phase = .acting
            showHUD(.acting(step: currentStep ?? "Working on it", heard: currentHeard))
            return
        }
        if stoppedARun {
            // The press brought no words: the request it cut off stays stopped for good.
            deps.agent.cancel()
            phase = .finished
            showHUD(.notice("Stopped", detail: nil), hideAfter: 1.4)
            return
        }
        // A clarifying question was on screen: the press brought nothing, so it comes back.
        if restoreOpenQuestion() { return }
        if let n = notice {
            phase = .finished
            showHUD(.notice(n.0, detail: n.1), hideAfter: 1.8)
        } else if phase == .listening || hudShowsLeftoverListening {
            phase = .idle
            hud.hide(animated: false)
        }
    }

    /// Hands-free's "Listening" still on screen with nothing behind it: the key press took it
    /// over (and stopped its level bars and quiet timer), then turned out to be a tap.
    private var hudShowsLeftoverListening: Bool {
        guard phase == .idle || phase == .finished, case .listening? = hud.view.state else { return false }
        return hud.isVisible
    }

    /// An earlier utterance of the current generation is still on its way to text.
    private var transcriptionStillRunning: Bool {
        if let a = activeTranscription, a.generation == talkGeneration { return true }
        if let p = pendingSamples, p.generation == talkGeneration { return true }
        return false
    }

    // MARK: - Transcription

    /// `answering`: this utterance answers the pending question (captured per utterance, so a
    /// later press can't change what an earlier one meant). While a newer press is being
    /// recorded, the HUD belongs to that press: nothing here changes it then.
    func transcribe(_ samples: [Float], generation gen: Int, answering: Bool) {
        // While another model loads, the engine already loaded keeps working (it is unloaded
        // only after this transcription ends; see retireEngine).
        let usable = store.engineState == .ready || store.engineState == .loading
        guard let engine = engine, usable else {
            if store.engineState == .loading {
                pendingSamples = (samples, gen, answering)
                if !recording {
                    phase = .transcribing
                    showHUD(.transcribing(detail: "Loading the voice model…"))
                }
                return
            }
            if answering {
                // Can't hear the answer without a voice model: put the question back.
                resumeConfirmation()
                return
            }
            if case .failed(let msg) = store.engineState {
                showProblem(ProblemText.voiceModelFailed(msg))
            } else {
                showProblem(ProblemText.noVoiceModel())
            }
            return
        }
        if engineModel?.format == .appleBuiltIn {
            switch deps.permissions.state(.speechRecognition) {
            case .granted: break
            case .notDetermined:
                // Ask in context; keep the audio and transcribe it once allowed.
                if !recording {
                    phase = .transcribing
                    showHUD(.transcribing(detail: "Waiting for Speech Recognition permission…"))
                }
                deps.permissions.request(.speechRecognition) { [weak self] state in
                    guard let self = self, gen == self.talkGeneration else { return }
                    if state == .granted { self.transcribe(samples, generation: gen, answering: answering) }
                    else if answering { self.resumeConfirmation() }
                    else { self.showProblem(ProblemText.needsSpeechRecognition()) }
                }
                return
            case .denied:
                if answering { resumeConfirmation(); return }
                showProblem(ProblemText.needsSpeechRecognition())
                return
            }
        }

        if !recording {
            phase = .transcribing
            showHUD(.transcribing(detail: nil))
        }
        transcriptionToken += 1
        let token = transcriptionToken
        activeTranscription = (token, gen, engine)
        let t0 = nowMillis()
        let seconds = SpeechGate.seconds(samples)
        // The engine's answer, or the watchdog's: whichever comes first, exactly once.
        var ended = false
        let finish: (Result<String, Error>) -> Void = { [weak self] result in
            guard let self = self, !ended else { return }
            ended = true
            let ms = nowMillis() - t0
            self.transcriptionEnded(token)
            guard gen == self.talkGeneration else { return }   // newer speech or a stop replaced it
            let deliver: () -> Void = { [weak self] in
                guard let self = self, gen == self.talkGeneration else { return }
                self.deliverTranscription(result, answering: answering, seconds: seconds, ms: ms)
            }
            if self.recording {
                self.heldTranscription = deliver
                if case .success(let raw) = result { self.heldText = raw }
            } else {
                deliver()
            }
        }
        // Engines answer within seconds (Apple Speech has its own 6 s limit), but one that is
        // unloaded or wedged never calls back: don't leave "Transcribing" up forever. Armed
        // before the call, so an engine that answers at once also disarms it.
        let limit = max(20, 10 + seconds * 1.5)
        transcribeWatchdog?.invalidate()
        transcribeWatchdog = Timer.scheduledTimer(withTimeInterval: limit, repeats: false) { _ in
            Log.error("no transcription after \(Int(limit)) s; giving up on it", "talk")
            finish(.failure(VeloDiveError("The voice model didn't answer in \(Int(limit)) seconds.")))
        }
        engine.transcribe(samples: samples, completion: finish)
    }

    /// The latest transcription is over (answered, or given up on): stop its watchdog and
    /// unload engines that were replaced while it ran on them.
    func transcriptionEnded(_ token: Int) {
        guard let a = activeTranscription, a.token == token else { return }
        activeTranscription = nil
        handsFreeLookAt = 0      // a hands-free look before it was answered, or cancelled by it
        transcribeWatchdog?.invalidate(); transcribeWatchdog = nil
        releaseRetiredEngines()
        // Hands-free phrases wait while push to talk transcribes (one transcription at a time).
        DispatchQueue.main.async { [weak self] in self?.pumpHandsFree() }
    }

    /// Unloads replaced engines that no transcription (push to talk or hands-free) still runs
    /// on: an engine drops the answer of a transcription it is unloaded under.
    func releaseRetiredEngines() {
        guard !retiredEngines.isEmpty else { return }
        var keep: [SpeechEngine] = []
        for e in retiredEngines {
            if activeTranscription?.engine === e || handsFreeEngineInUse?.engine === e {
                keep.append(e)
            } else {
                e.unload()
            }
        }
        retiredEngines = keep
    }

    private func deliverTranscription(_ result: Result<String, Error>, answering: Bool, seconds: Double, ms: Double) {
        switch result {
        case .success(let raw):
            Log.info("transcribed \(String(format: "%.1f", seconds)) s of audio in \(Int(ms)) ms", "talk")
            var text = raw
            if let p = talkPrefix, p.generation == talkGeneration { text = p.text + " " + raw }
            talkPrefix = nil
            handleTranscript(text, answering: answering)
        case .failure(let e):
            Log.error("transcription failed: \(e.localizedDescription)", "talk")
            // showProblem answers a pending question with no: it can't stay armed behind a
            // problem message.
            if answering && pendingConfirmation != nil {
                showProblem(ProblemText.answerNotHeard(e))
            } else {
                showProblem(ProblemText.transcribeFailed(e))
            }
        }
    }

    func flushPendingSamples() {
        guard let p = pendingSamples else { return }
        pendingSamples = nil
        guard p.generation == talkGeneration else { return }
        transcribe(p.samples, generation: p.generation, answering: p.answering)
    }

    /// What was said decides what happens next. Transcripts are never logged (they can hold
    /// anything the user dictates); only their length.
    func handleTranscript(_ raw: String, answering: Bool) {
        // "Okay." / "Yes." answering VeloDive's question is a real answer, not a speech-model slip.
        let text = SpeechGate.cleanTranscript(raw, keepShortWords: answering || questionIsOpen)
        Log.info("heard \(text.split(separator: " ").count) words", "talk")
        if !text.isEmpty { store.lastHeard = text }

        if answering {
            let answer = SpeechGate.confirmationAnswer(text)
            guard pendingConfirmation != nil else {
                // The question closed while the answer was being transcribed (it timed out or
                // was stopped). A yes/no to nothing is dropped; anything else is a new request.
                if answer == .other && !text.isEmpty {
                    handleRequestText(text, origin: .voice)
                } else if !recording && (phase == .transcribing || phase == .listening) {
                    phase = .idle
                    hud.hide(animated: false)
                }
                return
            }
            switch answer {
            case .yes: answerConfirmation(true, by: "voice")
            case .no: answerConfirmation(false, by: "voice")
            case .other:
                if text.isEmpty { resumeConfirmation(); return }
                // Not an answer: that's a new request. The pending action is NOT done.
                answerConfirmation(false, by: "a new request")
                handleRequestText(text, origin: .voice)
            }
            return
        }
        guard !text.isEmpty else {
            // A request this press cut off stays stopped for good (no words came to build on it).
            if !deps.agent.isRunning { deps.agent.cancel() }
            phase = .finished
            // A cough the listening model made nothing of: the question or the files it covered come back.
            if restoreOpenQuestion() { return }
            showHUD(.notice("Didn’t catch that", detail: "Try again, a little slower."), hideAfter: 1.8)
            return
        }
        handleRequestText(text, origin: .voice)
    }

    /// Shared by voice, the Command panel and the CLI channel.
    func handleRequestText(_ text: String, origin: RequestOrigin) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // "Hands-free on" / "stop listening", said or typed.
        if HandsFreeText.isTurnOn(trimmed) || HandsFreeText.isTurnOff(trimmed) {
            if pendingConfirmation != nil { answerConfirmation(false, by: "a new request", silent: true) }
            setHandsFree(HandsFreeText.isTurnOn(trimmed), announce: true)
            return
        }
        if pendingConfirmation != nil, phase == .confirming {
            switch SpeechGate.confirmationAnswer(trimmed) {
            case .yes: answerConfirmation(true, by: "typed answer"); return
            case .no: answerConfirmation(false, by: "typed answer"); return
            case .other: answerConfirmation(false, by: "a new request")
            }
        }
        if SpeechGate.isStopUtterance(trimmed) {
            stopEverything(reason: "Stopped")
            return
        }
        runRequest(trimmed, origin: origin)
    }

    // MARK: - Stopping

    /// Esc twice: stop recording, transcription, the run and any question. Always works.
    func handleKill() {
        let busy = recording || phase == .listening || phase == .transcribing || phase == .acting
            || phase == .confirming || deps.agent.isRunning || handsFreeShowsListening || handsFreeBusy || isSpeaking
        guard busy else { return }
        Log.info("Esc twice: stopping everything", "talk")
        stopEverything(reason: "Stopped")
    }

    /// Foreground mode: real mouse/keyboard input from the user takes over and stops the run.
    /// The person used the mouse or keyboard for real. It never stops a run (21 Dec 2026, the user:
    /// "it's stopping the work"): in foreground mode the next real click or key waits until they
    /// pause (YieldingExecutor); in the background their input doesn't meet VeloDive's at all.
    func handleUserInput() {
        UserActivity.touched()
    }

    /// A foreground step is waiting for the person to pause the mouse and keyboard.
    public func waitingForUser(_ waiting: Bool) {
        guard phase == .acting else { return }
        if waiting {
            showHUD(.acting(step: "Waiting for you to pause the mouse…", heard: currentHeard))
        } else if let step = currentStep {
            showHUD(.acting(step: step, heard: currentHeard))
        }
    }

    func stopEverything(reason: String) {
        aiCursor?.runEnded()
        stopSpeaking()
        talkGeneration += 1
        heldTranscription = nil
        heldText = nil
        talkPrefix = nil
        hudDelayTimer?.invalidate(); hudDelayTimer = nil
        maxRecordTimer?.invalidate(); maxRecordTimer = nil
        // Hands-free stays on; what it heard before the stop is dropped.
        resetHandsFreeWork()
        handsFreeShowsListening = false
        handsFreeQuietTimer?.invalidate(); handsFreeQuietTimer = nil
        handsFreeWakeArmedUntil = 0
        if recording {
            _ = deps.recorder.stop()
            recording = false
            deps.recorder.onLevel = nil
            resumeHandsFreeAfterTalk()
        }
        answeringConfirmation = false
        bargeInPending = false
        bargedIn = false
        pendingSamples = nil
        openQuestion = nil      // "never mind" sets it aside too: a cough doesn't bring it back
        cancelRun()
        phase = .finished
        showHUD(.notice(reason, detail: nil), hideAfter: 1.4)
    }

    /// Cancels the agent run and answers any pending question with no.
    /// `forNewWords`: the person started talking over the run (talk key): what they say next may
    /// continue, correct or replace it (CutOff.swift). Otherwise a stop on purpose.
    func cancelRun(forNewWords: Bool = false) {
        // First: late events from the cancelled run are ignored, including the "finished" its
        // agent sends at once when the question below is answered no.
        runID += 1
        if pendingConfirmation != nil { answerConfirmation(false, by: "stop", silent: true) }
        if forNewWords { deps.agent.cancelForNewWords() } else { deps.agent.cancel() }
        ackWaiting = nil
        deps.speaker?.holdPreparing(false)
        deps.speaker?.holdOutput(false)
        currentStep = nil
        hud.passesClicksThrough = false
        aiViewFeed?.reset()
        planFeed?.reset()
    }

    // MARK: - HUD helpers

    /// Shows a HUD state, honouring Settings › "Show what VeloDive is doing". Confirmations and
    /// problems always show: they need the user.
    func showHUD(_ s: HUDState, hideAfter: TimeInterval? = nil) {
        #if DEBUG
        if let trace = hudTrace { trace(s); return }
        #endif
        // "This" and "it" mean a file while its card is up. Listening, transcribing and the steps are on the way to
        // the person's words about it, or work on them, so it still counts then; what a request ends with decides.
        if s.isFinal, phase == .finished || phase == .idle { deps.agent.filesOnShow(s.isOpen) }
        let essential: Bool
        switch s {
        // Questions and problems always show (Settings › General › Status says so), and files: they are the answer,
        // and only its first words are said out loud.
        case .confirming, .problem: essential = true
        default: essential = s.isOpen
        }
        guard settings.showHUD || essential else {
            // Status display off: the next press or step means the question was answered or
            // set aside, so it doesn't linger over the answer's run.
            if hud.isVisible, let st = hud.view.state {
                switch st {
                case .confirming where pendingConfirmation == nil: hud.hide()   // answered: don't leave it up
                default: if st.isOpen { hud.hide() }
                }
            }
            return
        }
        wireHUDActionsOnce()
        pointingSees(s)
        hud.show(s, hideAfter: hideAfter)
    }

    /// `ofRun`: how a request ended; its words may name a file, so the log doesn't get them.
    func showProblem(_ p: Problem, ofRun: Bool = false) {
        // A question must never stay armed (Esc, voice, a typed answer) behind something else
        // on screen: a problem that replaces it ends the run, which answers it with no.
        if pendingConfirmation != nil {
            Log.info("a problem replaced the question: answering no", "run")
            cancelRun()
        } else if !deps.agent.isRunning {
            // A request the talk key cut off whose words never came (the voice model failed,
            // no permission): it stays stopped for good, never resumed later.
            deps.agent.cancel()
        }
        phase = .finished
        Log.info(ofRun ? "problem shown: the request didn't work" : "problem shown: \(p.message)", "app")
        showHUD(.problem(p), hideAfter: 8)
    }

    private func wireHUDActionsOnce() {
        guard hud.view.onStop == nil else { return }
        hud.view.onStop = { [weak self] in self?.stopEverything(reason: "Stopped") }
        hud.view.onConfirm = { [weak self] in self?.answerConfirmation(true, by: "button") }
        hud.view.onCancel = { [weak self] in self?.answerConfirmation(false, by: "button") }
        hud.view.onProblemAction = { [weak self] action in
            guard let self = self else { return }
            self.hud.hide()
            switch action {
            case .openPermission(let p): self.requestPermission(p)
            case .openSettings(let pane): self.showSettings(pane: pane)
            }
        }
        hud.view.onClick = { [weak self] in
            // A click on a long reply is someone reading it: Close (or Esc) closes that one.
            guard let self = self, let s = self.hud.view.state, s.isFinal, !self.hud.view.isReading else { return }
            if s.isOpen { return }     // a click next to the answer box or a file isn't "go away"
            self.hud.hide()
        }
        hud.view.onCloseQuestion = { [weak self] in
            self?.openQuestion = nil      // set aside: a cough doesn't bring it back
            self?.hud.hide()
        }
        hud.view.onAnswer = { [weak self] text in
            Log.info("question answered in the window", "talk")
            self?.ignoreUserInputUntil = nowMillis() + 800      // that Return isn't "the person took over"
            self?.handleRequestText(text, origin: .typed)
        }
        wireFilePicks()
        hud.holdsOpen = { [weak self] in self?.isSpeaking ?? false }
        // Right-click › Hide This Window: off until turned on again in Settings › General
        // (questions and problems still show).
        hud.onHideWindow = { [weak self] in
            guard let self = self else { return }
            self.settings.showHUD = false
            if let s = self.hud.view.state {
                switch s {
                case .confirming where self.pendingConfirmation != nil: break
                case .problem, .question: break
                default:
                    self.openQuestion = nil      // files under a result: set aside, like Close
                    self.hud.hide()
                }
            }
        }
        hud.onOpenSettings = { [weak self] in self?.showSettings(pane: .general) }
    }
}
