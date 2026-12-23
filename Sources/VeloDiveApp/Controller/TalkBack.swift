// Talking back (KokoroSpeaker in VeloDiveSpeech, the Kokoro voice): VeloDive says its questions,
// answers and short results out loud when Settings › General › Replies › Speak replies out loud
// is on (the default once the voice is installed in ~/models/Kokoro-82M-GGUF).
//
// The mic must not hear VeloDive, or its own voice would come back as a new request: while it speaks,
// hands-free listens through a microphone that leaves out what the Mac plays (HandsFreeListener). The
// person's own words, the talk key, Esc twice, "stop" and a new request cut it off. Requests from velodive-cli are never spoken (tests run quietly).

import AppKit
import VeloDiveShared

extension VeloDiveAppController {
    /// The setting is on and the voice is installed.
    var talkBackOn: Bool { settings.talkBack && (deps.speaker?.available ?? false) }

    /// At launch: whether the voice is installed (Settings shows it), load it in the background,
    /// and keep hands-free off VeloDive's own voice.
    func setUpTalkBack() {
        guard let sp = deps.speaker else { return }
        sp.onSpeakingChanged = { [weak self] on in self?.speakingChanged(on) }
        talkBackSettingChanged()
        moveOnFromOldVoice()
    }

    /// Settings › Replies (or the setup window's voice step) changed.
    func talkBackSettingChanged() {
        store.talkBackAvailable = deps.speaker?.available ?? false
        store.naturalVoicePossible = naturalVoicePossible
        store.replyVoice = talkBackOn ? settings.talkBackVoice : nil
        if talkBackOn {
            deps.speaker?.warmUp()
            prepareAcknowledgements()      // "On it" ready to play at once (Acknowledge.swift)
        } else {
            stopSpeaking()
            deps.speaker?.cancelPreparing()
        }
    }

    /// The setup window's voice step: this voice speaks from now on.
    func useReplyVoice(_ voice: String) {
        guard deps.speaker?.available == true else { return }
        settings.talkBackVoice = voice
        settings.talkBack = true
        talkBackSettingChanged()
        Log.info("voice: replies in \(voice)", "talk")
    }

    /// How loud VeloDive's voice is right now, 0...1 (the setup window's waveform).
    var voiceLevel: Float { deps.speaker?.outputLevel ?? 0 }

    /// Plays a short line in `voice` (the first line waits for the voice to load).
    func playVoiceSample(_ voice: String) {
        guard let sp = deps.speaker, sp.available else { return }
        sp.speak("Hi, I'm Velo. This is how I'll sound when I talk back to you.", voice: voice)
        store.sampleVoice = voice       // after speak: it ends the line before it, which clears this
    }

    func speakReply(_ text: String) {
        guard talkBackOn, !store.voiceTeaching, let sp = deps.speaker else { return }
        // "On it" is still playing: the reply follows it instead of cutting it off mid-word.
        if acknowledging && sp.isSpeaking {
            replyAfterAcknowledgement = text
            return
        }
        acknowledging = false
        spoken = SpeechGate.normalize(text)
        sp.speak(SpokenText.forVoice(text), voice: settings.talkBackVoice)      // numbers in words
    }

    func stopSpeaking() {
        aloudID += 1
        acknowledging = false
        replyAfterAcknowledgement = nil
        deps.speaker?.stop()
        store.sampleVoice = nil     // also when its first sound hadn't come yet
    }

    /// Without Only Listen to My Voice nothing else tells VeloDive's own voice from the person's, should a bit of it get
    /// into the microphone: these words are the ones it is saying, or said just now.
    func isOwnVoice(_ text: String) -> Bool {
        guard !(settings.voiceOnlyMine && settings.voicePrint != nil), isSpeaking || nowMillis() - spokenUntil < 2_000 else { return false }
        // Heard back, "here is" may come out as "here's": three words in four are enough.
        let said = Set(spoken.split(separator: " ")), heard = SpeechGate.normalize(text).split(separator: " ")
        return heard.count > 1 && Double(heard.filter(said.contains).count) >= 0.75 * Double(heard.count)
    }

    var isSpeaking: Bool { deps.speaker?.isSpeaking ?? false }

    private func speakingChanged(_ on: Bool) {
        store.talking = on
        if !on { spokenUntil = nowMillis() }
        if !on { store.sampleVoice = nil }
        if on {
            Log.debug("voice: speaking; hands-free paused", "talk")
            // Hands-free's own "Listening" goes first (the pause below would leave it on screen).
            if handsFreeShowsListening { endHandsFreeListeningUI() }
            pauseHandsFreeForTalk()
            // The person can cut in: their words stop the voice (handsFreeLook). Not over "On it", which is a second long.
            // (Which of the two it is, is only known once this call is over.)
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.isSpeaking, !self.acknowledging, !self.recording, self.store.handsFreeListening, !self.store.voiceTeaching else { return }
                self.listener?.hearOverVoice()
            }
        } else {
            acknowledging = false
            // A reply that came while "On it" played: now, right after it.
            if replyAfterAcknowledgement != nil {
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, let r = self.replyAfterAcknowledgement else { return }
                    self.replyAfterAcknowledgement = nil
                    self.speakReply(r)
                }
            }
            // A moment for the speaker's last sound to die away, then listen again.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in self?.resumeHandsFreeAfterTalk() }
        }
    }

    /// This request's lines may be spoken: not velodive-cli's (unless --speak), and the setting is on.
    var mayTalkBack: Bool {
        if case .cli = currentOrigin, !cliSpeaks { return false }
        return talkBackOn
    }

    /// "Send the message to Sara?": the question out loud too (hands-free people may not be looking).
    func speakConfirmation(_ prompt: String) {
        guard mayTalkBack else { return }
        // A command with its paths is read on the screen, where the buttons are.
        speakReply(SpokenReply.isPlain(prompt) ? prompt : SpokenReply.lead(prompt))
    }

    /// The end of a run, out loud: the question, the answer, the result, or what went wrong. Short: a long reply, a list
    /// and file names stay on the screen, and the voice says in a sentence what they come to, unless the person
    /// asked to have it read to them (23 Dec 2026, the user: "speech response should be short, actionable, not
    /// reading file names, unless I ask it to read"; SpokenReply.swift). The talk key, a new request or Esc stops it.
    func speakRunResult(success: Bool, summary: String) {
        guard mayTalkBack else { return }
        // An offer waits for a yes, so it is always heard, whole. It comes from the agent apart: cut out of the
        // text, "Should I email Dr. Lee?" would become "Lee?".
        var text = summary.isEmpty ? (success ? lastSaid ?? "Done." : "That didn't work.") : summary, offer: String?
        if success, let q = lastAsked, !q.isEmpty {
            if let a = lastAnswer { (text, offer) = (a, q) } else { text = q }
        }
        // On a line of its own, as on the screen: a list needn't end in a full stop.
        let whole: (String) -> String = { s in offer.map { s + "\n" + $0 } ?? s }
        if let a = lastAloud, text == lastSaid || text == lastAsked { speakReply(whole(a)); return }
        if SpokenReply.isPlain(text) { speakReply(whole(text)); return }
        aloudID += 1
        let id = aloudID
        deps.agent.aloud(text, to: currentHeard ?? "") { [weak self] line in
            guard let self = self, id == self.aloudID, !self.recording, self.phase == .finished || self.phase == .idle else { return }
            self.speakReply(whole(line))
        }
    }
}
