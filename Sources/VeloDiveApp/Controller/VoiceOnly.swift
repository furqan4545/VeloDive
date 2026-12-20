// Only listen to my voice (hands-free, Settings › General). Every hands-free phrase's voiceprint
// is compared with the person's before it is transcribed; other voices (YouTube, the TV, people
// in the room) are dropped there and never reach the AI. Off: hands-free acts on everything, as
// before. The voiceprint is learned from Teach VeloDive My Voice, and from talk-key phrases (a press
// is always the person) until it has `voiceLearnLimit` of them. It stays on this Mac (in VeloDive's
// settings). Logged: match scores and lengths; never what was said.

import Foundation
import VeloDiveShared

extension VeloDiveAppController {
    static let voiceLearnLimit = 10
    /// Teach VeloDive My Voice needs about this much speech (three sentences read out).
    static let voiceTeachMinimum = 5.0

    /// Whether a hands-free phrase is the person's: done(true) acts on it. Main queue in and out.
    /// Off, not learned yet, or a phrase too short to tell: it goes through (a "stop" must not be lost).
    func voiceAllows(_ samples: [Float], _ done: @escaping (Bool) -> Void) {
        guard settings.voiceOnlyMine, let voice = deps.voice, let print = settings.voicePrint else {
            done(true)
            return
        }
        let strictness = settings.voiceStrictness
        let seconds = SpeechGate.seconds(samples)
        DispatchQueue.global(qos: .userInitiated).async {
            let t0 = nowMillis()
            let v = voice.voiceprint(samples)
            let ms = Int(nowMillis() - t0)
            let problem = v == nil ? voice.problem : nil
            DispatchQueue.main.async { [weak self] in
                guard let v = v else {
                    Log.info(String(format: "voice: couldn't check a %.1f s phrase (%@); acting on it", seconds,
                                    problem ?? "too short"), "handsfree")
                    if let p = problem { self?.store.voiceNote = p }
                    done(true)
                    return
                }
                let match = VoicePrintMath.similarity(v, print)
                let need = VoiceGateRule.threshold(strictness, seconds: seconds)
                Log.info(String(format: "voice: %@ %.1f s phrase (match %.2f, needs %.2f, %@, %d ms)",
                                match >= need ? "your voice," : "ignored a", seconds, match, need,
                                strictness.rawValue, ms), "handsfree")
                done(match >= need)
            }
        }
    }

    /// A talk-key phrase teaches the voiceprint (only with Only my voice on, until it has
    /// `voiceLearnLimit` phrases). After 3, a phrase far from the voiceprint isn't added (someone
    /// else may have been talking right then).
    func learnVoiceFromTalk(_ samples: [Float]) {
        guard settings.voiceOnlyMine, let voice = deps.voice, settings.voicePrintCount < Self.voiceLearnLimit,
              SpeechGate.seconds(samples) >= 1.5 else { return }
        let current = settings.voicePrint
        let count = current == nil ? 0 : settings.voicePrintCount
        DispatchQueue.global(qos: .utility).async {
            guard let v = voice.voiceprint(samples) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.settings.voiceOnlyMine, self.settings.voicePrint == current else { return }
                if let p = current, count >= 3, VoicePrintMath.similarity(v, p) < 0.35 {
                    Log.info("voice: a talk-key phrase wasn't added to the voiceprint (too far from it)", "talk")
                    return
                }
                self.settings.voicePrint = VoicePrintMath.adding(v, to: current, count: count)
                self.settings.voicePrintCount = count + 1
                self.settings.voicePrintDate = Date()
                self.store.voiceNote = nil
                Log.info("voice: learned from a talk-key phrase (\(count + 1) of \(Self.voiceLearnLimit))", "talk")
            }
        }
    }

    // MARK: - Settings › Teach VeloDive My Voice

    func startTeachingVoice() {
        guard !store.voiceTeaching, !recording else { return }
        stopSpeaking()                   // VeloDive's own voice must not go into the voiceprint
        pauseHandsFreeForTalk()          // or hands-free would act on the sentences being read
        do {
            try deps.recorder.start()
        } catch {
            resumeHandsFreeAfterTalk()
            store.voiceNote = "The microphone didn't start: \(error.localizedDescription)"
            return
        }
        store.voiceNote = nil
        store.voiceTeaching = true
        Log.info("voice: teaching started", "talk")
    }

    func finishTeachingVoice() {
        guard store.voiceTeaching else { return }
        let samples = deps.recorder.stop()
        store.voiceTeaching = false
        resumeHandsFreeAfterTalk()
        let seconds = SpeechGate.seconds(samples)
        guard seconds >= Self.voiceTeachMinimum else {
            store.voiceNote = String(format: "That was %.0f seconds. Read all three sentences out loud, then click Stop and Save.", seconds)
            return
        }
        guard let voice = deps.voice else {
            store.voiceNote = "The voice check isn't in this copy of VeloDive."
            return
        }
        store.voiceNote = "Learning your voice…"
        DispatchQueue.global(qos: .userInitiated).async {
            // One voiceprint per 4 s piece (each says something different), averaged.
            let piece = 64_000
            var print: [Float]? = nil
            var count = 0
            var start = 0
            while start + 24_000 <= samples.count {
                let end = min(samples.count, start + piece)
                if let v = voice.voiceprint(Array(samples[start..<end])) {
                    print = VoicePrintMath.adding(v, to: print, count: count)
                    count += 1
                }
                start += piece
            }
            let problem = print == nil ? (voice.problem ?? "No voice was heard in the recording.") : nil
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                guard let p = print else {
                    self.store.voiceNote = problem
                    return
                }
                self.settings.voicePrint = p
                self.settings.voicePrintCount = count
                self.settings.voicePrintDate = Date()
                self.store.voiceNote = nil
                Log.info(String(format: "voice: learned from %.0f s of reading (%d pieces)", seconds, count), "talk")
            }
        }
    }

    func forgetVoice() {
        if store.voiceTeaching {
            _ = deps.recorder.stop()
            store.voiceTeaching = false
            resumeHandsFreeAfterTalk()
        }
        settings.voicePrint = nil
        store.voiceNote = nil
        Log.info("voice: voiceprint forgotten", "talk")
    }
}
