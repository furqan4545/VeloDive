// Hands-free listening: the mic stays open (ContinuousListening from VeloDiveSpeech) and every
// finished phrase becomes a request, with no key to hold.
//
//   sound  → nothing shows yet: typing, taps and a TV start a phrase too
//          → while it goes on, a look every 0.4 s: the person's voice, with words in it? Only then
//            "Listening" shows (handsFreeLook), so what is thrown away below is never seen
//   phrase → transcribed on the same engine, one at a time (push to talk goes first)
//          → wake word, when one is set: required, then stripped ("VeloDive" alone = listen for
//            the next phrase without it)
//            (a bare "yes" / "no" / "stop" to the question on screen needs no wake word)
//          → dropped: nothing, fillers ("um", "okay"), speech-model hallucinations, one stray word
//          → a run is going: "stop" / "cancel" / "wait" stops it, "yes" / "no" answers its
//            question (a filler alone doesn't), anything else stops it and goes to the brain
//            with it: the rest of the sentence or a correction joins it, something else
//            replaces it, talk not meant for VeloDive lets it go on (CutOff.swift)
//          → otherwise: run it.
//
// Holding the talk key pauses the listener. ⌃⌥H, the menu, Settings, the CLI, or saying
// "stop listening" / "hands-free off" turn it off. Transcripts are never logged, only counts.
//
// The listener has no error callback: a mic that can't start, or stops for good later, only
// shows as isRunning turning false. A watch timer checks it 0.3 s after starting and then every
// second, turns hands-free off and says so in plain words. The same timer starts listening once
// Microphone access is allowed when hands-free was on at launch.

import AppKit
import VeloDiveShared

extension VeloDiveAppController {
    // MARK: - On and off

    /// ⌃⌥H and the menu item. "On" means the mic is actually open, so a wish that couldn't
    /// start yet (no mic access) is retried rather than flipped off.
    func toggleHandsFree(source: String) {
        let on = !store.handsFreeListening
        Log.info("hands-free \(on ? "on" : "off") from \(source)", "handsfree")
        setHandsFree(on, announce: true)
    }

    /// Writes the wish (persisted) and applies it now. The Settings observer applies it again
    /// a turn later, which is a no-op.
    func setHandsFree(_ on: Bool, announce: Bool) {
        if settings.handsFree != on { settings.handsFree = on }
        applyHandsFree(announce: announce)
    }

    /// Makes the listener match Settings.handsFree. Safe to call any number of times.
    func applyHandsFree(announce: Bool = false) {
        store.handsFreeAvailable = deps.makeListener != nil
        if settings.handsFree {
            startHandsFree(announce: announce)
        } else {
            stopHandsFree(announce: announce)
        }
    }

    /// At launch: back on if it was on, but only when the mic is already allowed (no prompt).
    /// If it isn't yet, the watch starts listening as soon as access is allowed.
    func restoreHandsFree() {
        store.handsFreeAvailable = deps.makeListener != nil
        guard settings.handsFree, store.handsFreeAvailable else { return }
        guard deps.permissions.state(.microphone) == .granted else {
            Log.info("hands-free was on, but the mic isn't allowed yet: waiting for access", "handsfree")
            startHandsFreeWatch()
            return
        }
        startHandsFree(announce: false)
    }

    private func startHandsFree(announce: Bool) {
        if let l = listener, l.isRunning {
            store.handsFreeListening = true
            startHandsFreeWatch()
            return
        }
        guard let make = deps.makeListener else {
            settings.handsFree = false
            if announce {
                showProblem(Problem("Hands-free listening isn't available in this version of VeloDive.",
                                    fix: "Hold \(store.talkKeyName) to talk instead."))
            }
            return
        }
        switch deps.permissions.state(.microphone) {
        case .denied:
            settings.handsFree = false
            showProblem(ProblemText.micDenied())
            return
        case .notDetermined:
            // Asked in context: the user just turned it on. Once: turning it on also writes the
            // setting, whose observer applies it again a turn later.
            guard !handsFreeAskingForMic else { return }
            handsFreeAskingForMic = true
            deps.permissions.request(.microphone) { [weak self] state in
                guard let self = self else { return }
                self.handsFreeAskingForMic = false
                if state == .granted {
                    self.prepareRecorderIfAllowed()
                    if self.settings.handsFree { self.startHandsFree(announce: true) }
                } else {
                    self.settings.handsFree = false
                    self.showProblem(ProblemText.micDenied())
                }
            }
            showProblem(ProblemText.handsFreeMicAsking())
            return
        case .granted:
            break
        }

        let l = listener ?? make()
        listener = l
        l.onLevel = { [weak self] level in self?.handsFreeLevel(level) }
        l.onSpeechStart = { [weak self] in
            self?.deps.agent.prepare()
            self?.handsFreeSpeechStarted()
        }
        l.onSoFar = { [weak self] samples, whole in self?.handsFreeLook(samples, whole: whole) }
        l.onUtterance = { [weak self] samples in self?.handsFreeUtterance(samples) }
        do {
            try l.start()
        } catch {
            Log.error("hands-free couldn't start: \(error.localizedDescription)", "handsfree")
            settings.handsFree = false
            store.handsFreeListening = false
            showProblem(ProblemText.micFailed(error))
            return
        }
        // The talk key is held right now (it owns the mic), or VeloDive is speaking (the mic would
        // hear its voice; speakingChanged resumes it when the line ends).
        if recording || isSpeaking { l.pause() }
        store.handsFreeListening = true
        handsFreeStartedAt = nowMillis()
        startHandsFreeWatch()
        refreshStatus()
        statusMenu?.refresh()
        Log.info("hands-free listening on (wake word \(settings.wakeWord.isEmpty ? "off" : "on"))", "handsfree")
        if announce {
            let wake = settings.wakeWord.trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = wake.isEmpty ? "Just say what you want. \(KeyCombo.handsFree.display) turns it off."
                                      : "Start with “\(wake)”. \(KeyCombo.handsFree.display) turns it off."
            announceHandsFree(.notice("Hands-free listening is on", detail: detail, glyph: .mic))
        }
    }

    private func stopHandsFree(announce: Bool) {
        let wasOn = store.handsFreeListening || listener?.isRunning == true
        stopHandsFreeWatch()
        listener?.stop()
        store.handsFreeListening = false
        resetHandsFreeWork()
        endHandsFreeListeningUI()
        handsFreeWakeArmedUntil = 0
        refreshStatus()
        statusMenu?.refresh()
        guard wasOn else { return }
        Log.info("hands-free listening off", "handsfree")
        if announce { announceHandsFree(.notice("Hands-free listening is off", detail: nil)) }
    }

    // MARK: - Watching the mic

    /// First check 0.3 s after starting (a mic that can't open fails within a moment, or after
    /// a few retries ~2 s), then every second while hands-free is wished on.
    private func startHandsFreeWatch() {
        guard handsFreeWatchTimer == nil else { return }
        let t = Timer(fire: Date().addingTimeInterval(0.3), interval: 1.0, repeats: true) { [weak self] timer in
            guard let self = self else { timer.invalidate(); return }
            self.handsFreeWatchTick()
        }
        RunLoop.main.add(t, forMode: .common)   // also while a menu is open
        handsFreeWatchTimer = t
    }

    func stopHandsFreeWatch() {
        handsFreeWatchTimer?.invalidate()
        handsFreeWatchTimer = nil
    }

    private func handsFreeWatchTick() {
        guard settings.handsFree else { stopHandsFreeWatch(); return }
        if store.handsFreeListening {
            if let l = listener, !l.isRunning { handsFreeMicStopped() }
        } else if !handsFreeAskingForMic, deps.permissions.state(.microphone) == .granted {
            // On at launch before Microphone access was allowed: it is now.
            Log.info("microphone allowed: hands-free listening starts", "handsfree")
            startHandsFree(announce: false)
        }
    }

    /// The listener gave up by itself: its mic didn't open, or stopped and couldn't be
    /// restarted. Hands-free turns off (menu, ⌃⌥H and Settings show it) and the problem says
    /// what to check; turning it on again tries again.
    private func handsFreeMicStopped() {
        let justStarted = nowMillis() - handsFreeStartedAt < 5_000
        Log.error("hands-free: the microphone \(justStarted ? "didn't start" : "stopped"); hands-free is off", "handsfree")
        stopHandsFreeWatch()
        listener?.stop()
        store.handsFreeListening = false
        resetHandsFreeWork()
        endHandsFreeListeningUI()
        handsFreeWakeArmedUntil = 0
        settings.handsFree = false
        refreshStatus()
        statusMenu?.refresh()
        let problem = deps.permissions.state(.microphone) == .granted
            ? ProblemText.handsFreeMicFailed(justStarted: justStarted)
            : ProblemText.micDenied()
        showHandsFreeProblemWhenFree(problem)
    }

    /// Shows `p` now, or once a run, a question or the talk key no longer owns the HUD (and a
    /// run's result on it has had its time; a short note like "Hands-free listening is on" is
    /// simply replaced). Dropped if hands-free was turned back on meanwhile.
    private func showHandsFreeProblemWhenFree(_ p: Problem, tries: Int = 0) {
        guard !store.handsFreeListening, tries < 60 else { return }
        var resultOnScreen = false
        if phase == .finished, hud.isVisible, let s = hud.view.state {
            switch s {
            case .done, .problem, .question: resultOnScreen = true
            default: break
            }
        }
        let busy = recording || deps.agent.isRunning || pendingConfirmation != nil
            || phase == .listening || phase == .transcribing || phase == .acting || phase == .confirming
            || resultOnScreen
        guard busy else {
            showProblem(p)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.showHandsFreeProblemWhenFree(p, tries: tries + 1)
        }
    }

    /// A short note, only when nothing else owns the HUD (a run's steps, a question, the key).
    private func announceHandsFree(_ state: HUDState) {
        guard !recording, phase == .idle || phase == .finished else { return }
        phase = .finished
        showHUD(state, hideAfter: 2.2)
    }

    func stopHandsFreeForQuit() {
        stopHandsFreeWatch()
        listener?.stop()
        resetHandsFreeWork()
        handsFreeQuietTimer?.invalidate(); handsFreeQuietTimer = nil
    }

    // MARK: - Push to talk and stops

    /// Holding the talk key: the listener drops audio meanwhile, phrases not yet transcribed are
    /// dropped (new speech replaces older speech), and the key's HUD takes over.
    func pauseHandsFreeForTalk() {
        guard let l = listener, l.isRunning else { return }
        l.pause()
        handsFreeQueue.removeAll()
        handsFreePhrase += 1
        handsFreeShowsListening = false
        handsFreeQuietTimer?.invalidate(); handsFreeQuietTimer = nil
    }

    func resumeHandsFreeAfterTalk() {
        // Not while VeloDive is speaking: the mic would hear its voice as a new request.
        guard !recording, !isSpeaking, !store.voiceTeaching, store.handsFreeListening, let l = listener, l.isRunning,
              l.isPaused else { return }
        l.resume()
    }

    /// Drops queued phrases and makes a transcription still running come back to nothing.
    func resetHandsFreeWork() {
        handsFreeGeneration += 1
        handsFreePhrase += 1
        handsFreeQueue.removeAll()
        handsFreeBusy = false
        handsFreeWatchdog?.invalidate(); handsFreeWatchdog = nil
        // Its answer is moot now, so a replaced engine it runs on can go.
        if handsFreeEngineInUse != nil {
            handsFreeEngineInUse = nil
            releaseRetiredEngines()
        }
    }

    // MARK: - Listening HUD

    private var canShowHandsFreeHUD: Bool {
        return !recording && (phase == .idle || phase == .finished || handsFreeShowsListening)
    }

    /// Any sound starts a phrase: typing, a tap on the desk, a TV. Nothing shows for it (23 Dec 2026, the
    /// user: "only show the window when I'm actually speaking"); handsFreeLook decides that.
    private func handsFreeSpeechStarted() {
        handsFreeSpeechAt = nowMillis()
        handsFreePhrase += 1
        handsFreePerhaps = false
    }

    /// The phrase so far, while it goes on: "Listening" shows once it is the person's voice (with Only Listen
    /// to My Voice on) and real words were understood in it, about a second after they start. Everything
    /// that is going to be thrown away stays out of sight. Whether the phrase is acted on is decided when it
    /// ends (handsFreeUtterance), as ever. `whole`: the sound still begins where the phrase does.
    private func handsFreeLook(_ soFar: [Float], whole: Bool) {
        // Each look needs new voiced sound: a quiet voice goes on, though the meter doesn't call it loud.
        if handsFreeShowsListening { handsFreeLastLoud = nowMillis() }
        let phrase = handsFreePhrase
        // A run's steps or its question stay on screen; what's said is handled when it ends.
        let wanted: () -> Bool = { [weak self] in
            guard let self = self else { return false }
            return self.store.handsFreeListening && !self.recording && phrase == self.handsFreePhrase
                && !self.handsFreeShowsListening && self.canShowHandsFreeHUD
                // Finished phrases and push to talk go first at the voice model.
                && !self.handsFreeBusy && self.handsFreeQueue.isEmpty && self.activeTranscription == nil
        }
        // One look at a time: they would queue up in front of the finished phrase. (An engine that was switched
        // off under one never answers it.)
        let t0 = nowMillis()
        guard wanted(), handsFreeLookAt == 0 || t0 - handsFreeLookAt > 20_000, t0 > handsFreeNoLookUntil,
              SpeechGate.check(soFar) == .speech else { return }
        handsFreeLookAt = t0
        voiceSoFar(soFar) { [weak self] voice in
            guard let self = self, self.handsFreeLookAt == t0 else { return }
            let sure = voice == .mine || (voice == .perhaps && self.handsFreePerhaps)
            if phrase == self.handsFreePhrase { self.handsFreePerhaps = voice != .other }
            guard sure, wanted(), let engine = self.engine else {
                self.handsFreeLookAt = 0
                return
            }
            let t1 = nowMillis()
            engine.transcribe(samples: soFar) { [weak self] result in
                guard let self = self else { return }
                if self.handsFreeLookAt == t0 { self.handsFreeLookAt = 0 }
                // A slow model has no time to spare for looks: the person's request comes first.
                let took = nowMillis() - t1
                if took > 800 { self.handsFreeNoLookUntil = nowMillis() + took * 10 }
                guard case .success(let raw) = result else { return }
                // "Stop", while VeloDive is reading something out: at once.
                if self.isSpeaking, phrase == self.handsFreePhrase, HandsFreeText.isStop(SpeechGate.cleanTranscript(raw, keepShortWords: true)) {
                    self.stopSpeaking()
                    self.readingStoppedAt = nowMillis()
                }
                guard wanted(), self.wordsForVeloDive(raw, whole: whole) else { return }
                // Talking over VeloDive: it stops and listens.
                if self.isSpeaking {
                    Log.info("hands-free: the person cut in; the voice stops", "handsfree")
                    self.stopSpeaking()
                }
                Log.info(String(format: "hands-free: your words, %.1f s in; the window shows (looked for %d ms)",
                                SpeechGate.seconds(soFar), Int(nowMillis() - t0)), "handsfree")
                self.showHandsFreeListening(hint: nowMillis() < self.handsFreeWakeArmedUntil
                                            ? "Say what you want" : "Hands-free · VeloDive acts when you pause")
            }
        }
    }

    /// Whether the words understood so far would be taken as a request if the phrase ended here: the same rules
    /// as handleHandsFreeTranscript, but one word isn't enough yet (a sentence goes on, a noise doesn't).
    private func wordsForVeloDive(_ raw: String, whole: Bool) -> Bool {
        var text = SpeechGate.cleanTranscript(raw)
        if isOwnVoice(text) { return false }
        let wake = settings.wakeWord.trimmingCharacters(in: .whitespacesAndNewlines)
        let needsName = !wake.isEmpty && nowMillis() >= handsFreeWakeArmedUntil
        // The name counts at the start of the phrase only, and an answer without it is short.
        if needsName, !whole { return false }
        if let rest = HandsFreeText.strippingWakeWord(wake.isEmpty ? "VeloDive" : wake, from: text) {
            if SpeechGate.normalize(rest).isEmpty { return !text.isEmpty }   // the name: "Say what you want" comes next
            text = rest
        } else if needsName {
            return false   // with a wake word, nothing shows until it is heard (a question on screen stays)
        }
        return SpeechGate.normalize(text).split(separator: " ").count >= 2 && whyIgnored(text) == nil
    }

    /// Words that are no request: nothing, fillers, speech-model hallucinations, one stray word, a yes/no to no
    /// question, "stop" with nothing to stop. nil = they are one.
    private func whyIgnored(_ request: String) -> String? {
        let words = SpeechGate.normalize(request).split(separator: " ").count
        if request.isEmpty || HandsFreeText.isFillerOnly(request) { return "nothing to do" }
        if words == 1 && !HandsFreeText.isOneWordCommand(request) && !questionIsFresh { return "one word" }
        if HandsFreeText.isStop(request) { return "nothing to stop" }
        if pendingConfirmation == nil && !questionIsFresh && HandsFreeText.isBareAnswer(request) {
            return "a yes or no with no question"
        }
        return nil
    }

    private func showHandsFreeListening(hint: String) {
        let now = nowMillis()
        if !handsFreeShowsListening { handsFreeListeningSince = now }
        handsFreeShowsListening = true
        handsFreeLastLoud = now
        showHUD(.listening(hint: hint))
        startQuietTimer()
    }

    private func handsFreeLevel(_ level: Float) {
        // The room's own level: follows quiet moments at once and loud ones slowly (~10 s), so
        // a café that is always above a fixed level doesn't keep "Listening" up for 25 s after
        // a sound the detector dropped. Loud = like the detector's start: ~10 dB over the room.
        if handsFreeAmbientLevel < 0 || level < handsFreeAmbientLevel {
            handsFreeAmbientLevel = level
        } else {
            handsFreeAmbientLevel += (level - handsFreeAmbientLevel) * 0.005
        }
        if level > max(0.2, handsFreeAmbientLevel + 0.24) { handsFreeVoiceAt = nowMillis() }
        guard handsFreeShowsListening else { return }
        if level > max(0.2, handsFreeAmbientLevel + 0.24) { handsFreeLastLoud = nowMillis() }   // 0.2 ≈ -42 dBFS
        hud.pushLevel(level)
    }

    /// A phrase ends after ~0.7 s of quiet and arrives at once. Still nothing 1.6 s after the
    /// last loud moment means the detector dropped it as noise: take "Listening" down.
    private func startQuietTimer() {
        handsFreeQuietTimer?.invalidate()
        handsFreeQuietTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] timer in
            guard let self = self, self.handsFreeShowsListening else {
                timer.invalidate()
                return
            }
            let now = nowMillis()
            let quiet = now - self.handsFreeLastLoud > 1_600 && now > self.handsFreeWakeArmedUntil
            if quiet || now - self.handsFreeListeningSince > 25_000 {
                self.endHandsFreeListeningUI()
            }
        }
    }

    /// Takes down hands-free "Listening" — only our own: a run, a question or the talk key own
    /// the HUD otherwise.
    func endHandsFreeListeningUI() {
        handsFreeQuietTimer?.invalidate(); handsFreeQuietTimer = nil
        guard handsFreeShowsListening else { return }
        handsFreeShowsListening = false
        guard !recording, phase == .idle || phase == .finished else { return }
        // With the status display off "Listening" doesn't show, but it took the question or the files off the screen.
        var gone = !settings.showHUD && !hud.isVisible
        if case .listening? = hud.view.state { gone = true }
        // Nothing came of it: a clarifying question that was on screen comes back.
        if gone, !restoreOpenQuestion() { hud.hide() }
    }

    // MARK: - Phrases → text

    private func handsFreeUtterance(_ samples: [Float]) {
        handsFreeUtteranceAt = nowMillis()
        handsFreePhrase += 1
        guard store.handsFreeListening, !recording else { return }
        handsFreeQuietTimer?.invalidate(); handsFreeQuietTimer = nil
        guard SpeechGate.check(samples) == .speech else {
            endHandsFreeListeningUI()
            return
        }
        // Only listen to my voice: another voice (YouTube, the TV) is dropped here, before it is
        // transcribed (VoiceOnly.swift). Off or not learned yet: every phrase goes on.
        let gen = handsFreeGeneration
        voiceAllows(samples) { [weak self] mine in
            guard let self = self, self.store.handsFreeListening, !self.recording, gen == self.handsFreeGeneration else { return }
            guard mine else {
                self.endHandsFreeListeningUI()
                return
            }
            self.handsFreeQueue.append(samples)
            if self.handsFreeQueue.count > 3 { self.handsFreeQueue.removeFirst(self.handsFreeQueue.count - 3) }
            self.pumpHandsFree()
        }
    }

    /// Transcribes the next waiting phrase when the engine is free. Push to talk goes first:
    /// transcriptionEnded() pumps again when its transcription is over.
    func pumpHandsFree() {
        guard !handsFreeBusy, !handsFreeQueue.isEmpty, !recording, activeTranscription == nil else { return }
        // Like push to talk: while another model loads, the one already loaded keeps working.
        let usable = store.engineState == .ready || store.engineState == .loading
        guard let engine = engine, usable else {
            // Still looking for models (hands-free comes back on at launch before the scan is
            // done): the same wait as a model that is loading, not "no voice model".
            if store.engineState == .loading || (store.engineState == .none && store.speechScan != .done) {
                scheduleHandsFreeRetry()
            } else {
                handsFreeQueue.removeAll()
                endHandsFreeListeningUI()
                if case .failed(let msg) = store.engineState {
                    handsFreeProblem(ProblemText.voiceModelFailed(msg))
                } else {
                    handsFreeProblem(ProblemText.noVoiceModel())
                }
            }
            return
        }
        let samples = handsFreeQueue.removeFirst()
        handsFreeBusy = true
        let gen = handsFreeGeneration
        handsFreeTranscribeToken += 1
        let token = handsFreeTranscribeToken
        handsFreeEngineInUse = (token, engine)   // a model switch now keeps this engine until it answers
        let t0 = nowMillis()
        let seconds = SpeechGate.seconds(samples)
        var ended = false
        let finish: (Result<String, Error>) -> Void = { [weak self] result in
            guard let self = self, !ended else { return }
            ended = true
            if self.handsFreeEngineInUse?.token == token {
                self.handsFreeEngineInUse = nil
                self.releaseRetiredEngines()
            }
            self.handsFreeLookAt = 0      // a look before it was answered, or cancelled by it
            // Push to talk or a stop replaced it (they already cleared `busy`).
            guard gen == self.handsFreeGeneration else { return }
            self.handsFreeBusy = false
            self.handsFreeWatchdog?.invalidate(); self.handsFreeWatchdog = nil
            defer { DispatchQueue.main.async { [weak self] in self?.pumpHandsFree() } }
            if self.recording {
                Log.info("hands-free phrase dropped: the talk key is held", "handsfree")
                return
            }
            switch result {
            case .success(let raw):
                Log.info("hands-free: \(String(format: "%.1f", seconds)) s of speech transcribed in \(Int(nowMillis() - t0)) ms", "handsfree")
                self.handleHandsFreeTranscript(raw)
            case .failure(let e):
                Log.error("hands-free transcription failed: \(e.localizedDescription)", "handsfree")
                self.endHandsFreeListeningUI()
                self.handsFreeProblem(ProblemText.transcribeFailed(e))
            }
        }
        // An engine unloaded under a transcription never answers: skip the phrase, don't stall.
        // (A look still being worked on goes first.)
        let limit = max(8, 4 + seconds * 1.5) + (handsFreeLookAt > 0 ? 8 : 0)
        handsFreeWatchdog?.invalidate()
        handsFreeWatchdog = Timer.scheduledTimer(withTimeInterval: limit, repeats: false) { _ in
            Log.error("hands-free: no transcription after \(Int(limit)) s; skipping that phrase", "handsfree")
            finish(.failure(VeloDiveError("The voice model didn't answer in \(Int(limit)) seconds.")))
        }
        engine.transcribe(samples: samples, completion: finish)
    }

    private func scheduleHandsFreeRetry() {
        guard !handsFreeRetryScheduled else { return }
        handsFreeRetryScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.handsFreeRetryScheduled = false
            self?.pumpHandsFree()
        }
    }

    /// At most one problem every 20 s (an open mic hears a lot), never over a run or a question.
    private func handsFreeProblem(_ p: Problem) {
        let now = nowMillis()
        guard now - handsFreeLastProblemAt > 20_000 else { return }
        guard !recording, phase != .acting, phase != .confirming, !deps.agent.isRunning else { return }
        handsFreeLastProblemAt = now
        showProblem(p)
    }

    // MARK: - Text → what happens

    func handleHandsFreeTranscript(_ raw: String) {
        var text = SpeechGate.cleanTranscript(raw, keepShortWords: true)
        let now = nowMillis()

        if isOwnVoice(text) {
            Log.info("hands-free: VeloDive's own voice; ignored", "handsfree")
            endHandsFreeListeningUI()
            return
        }

        // 1. The wake word, when one is set.
        let wake = settings.wakeWord.trimmingCharacters(in: .whitespacesAndNewlines)
        let armed = now < handsFreeWakeArmedUntil
        let questionOnScreen = pendingConfirmation != nil && phase == .confirming
        if !wake.isEmpty {
            if let rest = HandsFreeText.strippingWakeWord(wake, from: text) {
                if SpeechGate.normalize(rest).isEmpty {
                    // "VeloDive" on its own: the request comes next, without the word.
                    handsFreeWakeArmedUntil = now + 8_000
                    Log.info("hands-free: wake word heard; listening for the request", "handsfree")
                    if canShowHandsFreeHUD { showHandsFreeListening(hint: "Say what you want") }
                    return
                }
                text = rest
                handsFreeBypassUsed = false
            } else if !armed {
                // The question on screen says "Say yes or no": a bare answer or "stop" needs no
                // wake word (like a follow-up question from Siri). Anything else still does,
                // so talk nearby can't replace the question with a new request.
                // VeloDive's own clarifying question is open: a short answer needs no wake word
                // either ("Messages", "it's apple.com").
                // Only once in a row: an answer taken without the wake word that brings another
                // question back needs the wake word again (talk nearby can't keep a loop of
                // questions going).
                let shortAnswer = questionIsFresh && !handsFreeBypassUsed && SpeechGate.normalize(text).split(separator: " ").count <= 8
                let bareAnswer = questionOnScreen && (HandsFreeText.isBareAnswer(text) || HandsFreeText.isStop(text))
                guard bareAnswer || shortAnswer else {
                    Log.debug("hands-free: no wake word; ignored", "handsfree")
                    endHandsFreeListeningUI()
                    return
                }
                if shortAnswer && !bareAnswer { handsFreeBypassUsed = true }
            }
        }
        handsFreeWakeArmedUntil = 0

        // 1b. No wake word set: the name said first still only calls VeloDive ("Velo Dive, open
        //     Safari" -> "open Safari"), and the name on its own waits for the request.
        if wake.isEmpty, let rest = HandsFreeText.strippingWakeWord("VeloDive", from: text) {
            if SpeechGate.normalize(rest).isEmpty {
                Log.info("hands-free: the name alone; listening for the request", "handsfree")
                if canShowHandsFreeHUD { showHandsFreeListening(hint: "Say what you want") }
                return
            }
            text = rest
        }

        // 2. Turning it off by voice.
        if HandsFreeText.isTurnOff(text) {
            endHandsFreeListeningUI()
            setHandsFree(false, announce: true)
            return
        }

        // 3. A run is going: stop it, or answer its question.
        let running = deps.agent.isRunning || phase == .acting || phase == .confirming
        if running {
            if HandsFreeText.isStop(text) {
                Log.info("hands-free: stop", "handsfree")
                endHandsFreeListeningUI()
                stopEverything(reason: "Stopped")
                return
            }
            if pendingConfirmation != nil {
                // An open mic hears fillers, and speech models write "Okay." on near-silence:
                // "okay" / "yeah" / "right" alone don't confirm anything here (push to talk,
                // where the key is held on purpose, still takes them). The question stays.
                if HandsFreeText.isFillerOnly(text) {
                    Log.info("hands-free: a filler is not an answer; the question stays", "handsfree")
                    endHandsFreeListeningUI()
                    return
                }
                switch SpeechGate.confirmationAnswer(text) {
                case .yes: answerConfirmation(true, by: "voice (hands-free)"); return
                case .no: answerConfirmation(false, by: "voice (hands-free)"); return
                case .other: break
                }
            }
        }

        // 3b. "Stop" while it reads something out is about that; what is on the screen stays.
        if isSpeaking || now - readingStoppedAt < 3_000, HandsFreeText.isStop(text) {
            readingStoppedAt = 0
            Log.info("hands-free: stop reading", "handsfree")
            endHandsFreeListeningUI()
            stopSpeaking()
            return
        }

        // 4. Not a request (whyIgnored).
        let request = SpeechGate.cleanTranscript(text)
        // "Never mind" to the question or the files on the screen sets them aside, as with the talk key.
        if !running, questionIsOpen, SpeechGate.isStopUtterance(request) {
            Log.info("hands-free: the question was set aside", "handsfree")
            stopEverything(reason: "Stopped")
            return
        }
        if let why = whyIgnored(request) {
            Log.debug("hands-free: ignored (\(why))", "handsfree")
            endHandsFreeListeningUI()
            return
        }

        // 5. Run it. While a run is going, the brain decides whether these words continue,
        //    correct or replace it (Agent.run keeps it as the cut-off request).
        if running { Log.info("hands-free: more words while a request runs; the brain decides whether they continue, correct or replace it", "handsfree") }
        Log.info("hands-free: heard \(SpeechGate.normalize(request).split(separator: " ").count) words", "handsfree")
        handsFreeQuietTimer?.invalidate(); handsFreeQuietTimer = nil
        handsFreeShowsListening = false
        store.lastHeard = request
        handleRequestText(request, origin: .voice)
    }
}

/// Pure text checks for hands-free phrases (normalized with SpeechGate: lowercase words only).
enum HandsFreeText {
    private static let fillers: Set<String> = [
        "um", "umm", "uh", "uhh", "uhm", "hmm", "hm", "mm", "mmm", "mhm", "ah", "ahh", "oh", "er", "erm",
        "eh", "okay", "ok", "so", "like", "well", "yeah", "right", "alright", "huh", "whoa", "wow", "hey",
    ]

    /// Commands that make sense as one word. Destructive ones ("quit", "close", "delete") are
    /// left out on purpose: an open mic hears stray words.
    private static let oneWordCommands: Set<String> = [
        "stop", "cancel", "wait", "undo", "redo", "copy", "paste", "cut", "save", "mute", "unmute",
        "play", "pause", "resume", "next", "previous", "back", "forward", "refresh", "reload",
        "screenshot", "enter", "return", "escape", "louder", "quieter", "minimize",
    ]

    private static let stopPhrases: Set<String> = [
        "stop", "cancel", "wait", "abort", "stop it", "stop that", "cancel it", "cancel that",
        "never mind", "nevermind", "forget it", "hold on", "hang on", "wait wait", "stop stop",
        "stop stop stop", "no stop", "please stop", "stop please", "wait a second", "wait a minute",
        "stop reading", "stop talking", "stop speaking", "stop reading that", "stop reading please", "be quiet", "enough", "that s enough", "that's enough", "shut up",
    ]

    private static let offPhrases: Set<String> = [
        "stop listening", "stop listening please", "please stop listening",
        "hands free off", "handsfree off", "hands free mode off", "turn off hands free",
        "turn hands free off", "turn off hands free mode", "turn off handsfree", "disable hands free",
        "stop hands free", "stop hands free mode", "exit hands free", "end hands free",
    ]

    private static let onPhrases: Set<String> = [
        "hands free on", "handsfree on", "hands free mode on", "turn on hands free", "turn hands free on",
        "turn on hands free mode", "turn on handsfree", "enable hands free", "start hands free",
        "start hands free mode", "start listening",
    ]

    private static let answerWords: Set<String> = [
        "yes", "yeah", "yep", "yup", "no", "nope", "nah", "sure", "ok", "okay", "confirm", "confirmed",
        "correct", "absolutely", "please", "thanks", "thank", "you", "not", "never", "do", "it", "go",
        "ahead", "of", "course", "right", "sounds", "good", "fine", "great",
    ]

    /// Only answer words ("yes", "no thanks", "go ahead"): an answer to a question that isn't there.
    static func isBareAnswer(_ text: String) -> Bool {
        let words = SpeechGate.normalize(text).split(separator: " ")
        return !words.isEmpty && words.count <= 4 && words.allSatisfy { answerWords.contains(String($0)) }
    }

    static func isFillerOnly(_ text: String) -> Bool {
        let words = SpeechGate.normalize(text).split(separator: " ")
        return !words.isEmpty && words.allSatisfy { fillers.contains(String($0)) }
    }

    static func isOneWordCommand(_ text: String) -> Bool {
        return oneWordCommands.contains(SpeechGate.normalize(text))
    }

    static func isStop(_ text: String) -> Bool {
        let n = SpeechGate.normalize(text)
        return stopPhrases.contains(n) || SpeechGate.isStopUtterance(text)
    }

    static func isTurnOff(_ text: String) -> Bool { offPhrases.contains(SpeechGate.normalize(text)) }
    static func isTurnOn(_ text: String) -> Bool { onPhrases.contains(SpeechGate.normalize(text)) }

    private static let greetings: Set<String> = ["hey", "ok", "okay", "hi", "hello", "yo", "oh", "so", "um", "uh", "please"]

    /// The text after the wake word when the phrase starts with it ("VeloDive, open Safari" →
    /// "open Safari"; also "Velo dive, open…", "Hey VeloDive…", and one letter off for words of five
    /// letters or more), or nil when it doesn't. Keeps the rest's own spelling and case.
    static func strippingWakeWord(_ wake: String, from text: String) -> String? {
        let target = SpeechGate.normalize(wake).replacingOccurrences(of: " ", with: "")
        guard !target.isEmpty else { return text }
        // Letters speech-to-text may get wrong: one for names of 4-7 letters, two from 8
        // ("VeloDive" as "Vellodyve"). And spelling doesn't matter, sound does (21 Dec 2026, the
        // user: "vello, velo or veilo should trigger the word"): words that sound alike match.
        let tol = target.count >= 8 ? 2 : (target.count >= 4 ? 1 : 0)
        let targetSound = soundKey(target)
        let tokens = text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).map(String.init)
        guard !tokens.isEmpty else { return nil }
        for skip in [0, 1] {
            guard skip < tokens.count else { break }
            if skip == 1 && !greetings.contains(SpeechGate.normalize(tokens[0])) { continue }
            var joined = ""
            for k in skip..<min(tokens.count, skip + 4) {
                joined += SpeechGate.normalize(tokens[k]).replacingOccurrences(of: " ", with: "")
                let close = tol > 0 && joined.count >= target.count - tol
                    && editDistance(joined, target) <= tol
                // Sounds the same ("Vello", "Bello", "Veilo" for "velo"), or starts with it
                // ("VeloDive" for "velo").
                // (Sound alone would also take "fill" or "pull": it must be spelled close too.)
                let sounds = target.count >= 3 && soundKey(joined) == targetSound
                    && editDistance(joined, target) <= tol + 1
                let starts = k == skip && target.count >= 4 && joined.hasPrefix(target)
                if joined == target || close || sounds || starts {
                    let rest = tokens[(k + 1)...].joined(separator: " ")
                    let trim = CharacterSet(charactersIn: ",.;:!?-–—").union(.whitespacesAndNewlines)
                    return rest.trimmingCharacters(in: trim)
                }
                if joined.count > target.count + tol { break }
            }
        }
        return nil
    }

    /// How a word sounds, roughly: its first letter's sound group, then each new consonant
    /// group (b f p v · c g j k q s x z · d t · l · m n · r); vowels, h, w and y don't count, and
    /// a repeated group counts once. "velo", "vello", "bello", "veilo", "fellow" -> "14";
    /// "hello" -> "h4" (so a greeting isn't the wake word).
    static func soundKey(_ word: String) -> String {
        let s = word.lowercased().filter { $0.isLetter }
        guard let f = s.first else { return "" }
        func group(_ c: Character) -> Character? {
            switch c {
            case "b", "f", "p", "v": return "1"
            case "c", "g", "j", "k", "q", "s", "x", "z": return "2"
            case "d", "t": return "3"
            case "l": return "4"
            case "m", "n": return "5"
            case "r": return "6"
            default: return nil
            }
        }
        var out = String(group(f) ?? f)
        var last = group(f)
        for c in s.dropFirst() {
            let g = group(c)
            if let g = g, g != last { out.append(g) }
            last = g
        }
        return out
    }

    /// Levenshtein distance for short words.
    static func editDistance(_ a: String, _ b: String) -> Int {
        let x = Array(a), y = Array(b)
        if x.isEmpty { return y.count }
        if y.isEmpty { return x.count }
        var prev = Array(0...y.count)
        var cur = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            cur[0] = i
            for j in 1...y.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return prev[y.count]
    }
}
