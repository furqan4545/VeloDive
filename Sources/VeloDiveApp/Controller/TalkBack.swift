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

    /// The longest answer about files that is read out.
    static let longestFileAnswer = 200

    /// What is said of an answer. One about files that is longer than that stays on the screen (23 Dec
    /// 2026, the user: "if the text is above a certain number of characters it should not read all of it. It should
    /// just say here's what I found"); the files' names are never read out. Everything else is said whole.
    /// `offer`: what VeloDive offers to do about the answer. It waits for a yes, so it is always heard, whole. It
    /// comes from the agent apart: cut out of the text, "Should I email Dr. Lee?" would become "Lee?".
    static func spokenPart(of text: String, aboutFiles: Bool, offer: String? = nil) -> String {
        let said = aboutFiles && text.count > longestFileAnswer ? "Here's what I found." : text
        // On a line of its own, as on the screen: a list needn't end in a full stop.
        return offer.map { said + "\n" + $0 } ?? said
    }

    /// The end of a run, out loud: the question, the answer, the result, or what went wrong. All of it, except long
    /// answers about files (23 Dec 2026, the user: "voice model should take full text regardless of any condition");
    /// the talk key or Esc stops it.
    func speakRunResult(success: Bool, summary: String) {
        guard mayTalkBack else { return }
        let aboutFiles = currentFiles != nil
        if success, let a = lastAnswer, let offer = lastAsked { speakReply(VeloDiveAppController.spokenPart(of: a, aboutFiles: true, offer: offer)); return }
        // Only a question: it waits for an answer, so it is said whole, however long.
        if success, let q = lastAsked, !q.isEmpty { speakReply(q); return }
        if success {
            let reply = summary.isEmpty ? (lastSaid ?? "Done.") : summary
            speakReply(VeloDiveAppController.spokenPart(of: reply, aboutFiles: aboutFiles))
            return
        }
        speakReply(summary.isEmpty ? "That didn't work." : summary)
    }
}
