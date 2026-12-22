// Talking back (KokoroSpeaker in VeloDiveSpeech, the Kokoro voice): VeloDive says its questions,
// answers and short results out loud when Settings › General › Replies › Speak replies out loud
// is on (the default once the voice is installed in ~/models/Kokoro-82M-GGUF).
//
// The mic must not hear VeloDive: hands-free pauses while it speaks and listens again just after,
// or its own voice would come back as a new request. The talk key, Esc twice, "stop" and a new
// request cut it off. Requests from velodive-cli are never spoken (tests run quietly).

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
        sp.speak(SpokenText.forVoice(text), voice: settings.talkBackVoice)      // numbers in words
    }

    func stopSpeaking() {
        acknowledging = false
        replyAfterAcknowledgement = nil
        deps.speaker?.stop()
        store.sampleVoice = nil     // also when its first sound hadn't come yet
    }

    var isSpeaking: Bool { deps.speaker?.isSpeaking ?? false }

    private func speakingChanged(_ on: Bool) {
        store.talking = on
        if !on { store.sampleVoice = nil }
        if on {
            Log.debug("voice: speaking; hands-free paused", "talk")
            // Hands-free's own "Listening" goes first (the pause below would leave it on screen).
            if handsFreeShowsListening { endHandsFreeListeningUI() }
            pauseHandsFreeForTalk()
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
        speakReply(prompt)
    }

    /// The end of a run, out loud: the question, the answer, a short result, or what went wrong.
    func speakRunResult(success: Bool, summary: String) {
        guard mayTalkBack else { return }
        if success, let q = lastAsked, !q.isEmpty { speakReply(q); return }
        if success {
            let reply = summary.isEmpty ? (lastSaid ?? "Done.") : summary
            speakReply(VeloDiveAppController.spokenPart(reply, onScreen: settings.showHUD))
            return
        }
        speakReply(VeloDiveAppController.firstSentence(summary.isEmpty ? "That didn't work." : summary))
    }

    /// What is said of a reply: all of it up to ~45 words, else its first sentences, and that the
    /// rest is on screen. Never a command line (live 22 Dec: "Running mkdir -p $HOME/Desktop/…" was
    /// spoken as gibberish at the end of the clean-up).
    static func spokenPart(_ reply: String, onScreen: Bool) -> String {
        let t = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        let commandLike = t.hasPrefix("Running ") || ["$HOME", "/Users/", "~/", "mkdir ", " && "].contains(where: t.contains)
        guard !t.isEmpty, !commandLike else { return "Done." }
        func count(_ s: String) -> Int { s.split(whereSeparator: { $0.isWhitespace }).count }
        guard count(t) > 45 else { return t }
        var said = "", rest = t[...]
        while let r = rest.range(of: #"[.!?:](\s+|$)|\n+"#, options: .regularExpression) {
            let next = String(rest[..<r.upperBound])
            if !said.isEmpty, count(said) + count(next) > 45 { break }
            said += next
            rest = rest[r.upperBound...]
            if count(said) >= 45 { break }
        }
        if said.isEmpty { said = t.split(whereSeparator: { $0.isWhitespace }).prefix(40).joined(separator: " ") + "." }
        said = said.trimmingCharacters(in: .whitespacesAndNewlines)
        return onScreen && !rest.isEmpty ? said + "\nThe rest is on your screen." : said
    }

    /// "Stopped because you said no: Send it? More text" -> its first sentence, at most 25 words.
    static func firstSentence(_ text: String) -> String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var cut = t
        if let r = t.range(of: #"[.!?](\s|$)"#, options: .regularExpression) { cut = String(t[..<r.upperBound]) }
        let words = cut.split(separator: " ")
        return words.count > 25 ? words.prefix(25).joined(separator: " ") + "…" : cut
    }
}
