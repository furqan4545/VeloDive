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

    enum VoiceSoFar { case mine, perhaps, other }

    /// The same for a phrase that is still going on (only whether "Listening" shows hangs on it; not logged). A short
    /// piece has a lower bar than the whole phrase will have, so a voice that only passes that one is "perhaps":
    /// a similar voice on the TV would open the window and then be thrown away.
    func voiceSoFar(_ samples: [Float], _ done: @escaping (VoiceSoFar) -> Void) {
        guard settings.voiceOnlyMine, let voice = deps.voice, let print = settings.voicePrint else {
            done(.mine)
            return
        }
        let strictness = settings.voiceStrictness
        DispatchQueue.global(qos: .userInitiated).async {
            let v = voice.voiceprint(samples)
            DispatchQueue.main.async {
                guard let v = v else { done(.mine); return }      // can't tell: the phrase will be acted on too
                let match = VoicePrintMath.similarity(v, print)
                if match >= VoiceGateRule.threshold(strictness, seconds: 60) { done(.mine) }
                else { done(match >= VoiceGateRule.threshold(strictness, seconds: SpeechGate.seconds(samples)) ? .perhaps : .other) }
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
        teachLevel = 0
        teachHeard = ""
        deps.recorder.onLevel = { [weak self] level in self?.teachLevel = level }   // the read-along follows it
        store.voiceTeaching = true
        // Transcribe what's been read so far, about twice a second, so the read-along follows the
        // actual words (the listening model takes well under 0.2 s for 15 s of speech).
        teachTimer?.invalidate()
        teachTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: true) { [weak self] _ in self?.transcribeTeachingSoFar() }
        Log.info("voice: teaching started", "talk")
    }

    func finishTeachingVoice() {
        guard store.voiceTeaching else { return }
        teachTimer?.invalidate(); teachTimer = nil
        let samples = deps.recorder.stop()
        deps.recorder.onLevel = nil
        teachLevel = 0
        teachHeard = ""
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
        store.voiceTrainProgress = 0
        DispatchQueue.global(qos: .userInitiated).async {
            // One voiceprint per 4 s piece (each says something different), averaged.
            let piece = 64_000
            var print: [Float]? = nil
            var count = 0
            var start = 0
            let total = max(1, Int(ceil(Double(max(0, samples.count - 24_000 + 1)) / Double(piece))))
            var done = 0
            while start + 24_000 <= samples.count {
                defer {
                    done += 1
                    let f = Double(done) / Double(total)
                    DispatchQueue.main.async { [weak self] in self?.store.voiceTrainProgress = min(1, f) }
                }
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
                self.store.voiceTrainProgress = nil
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

    /// One live transcription of the reading so far (skipped while the last one is still running).
    private func transcribeTeachingSoFar() {
        guard store.voiceTeaching, !teachTranscribing, let engine = engine, engine.isLoaded else { return }
        let samples = deps.recorder.snapshot()
        guard samples.count >= 8_000 else { return }   // half a second
        teachTranscribing = true
        engine.transcribe(samples: samples) { [weak self] result in
            guard let self = self else { return }
            self.teachTranscribing = false
            guard self.store.voiceTeaching, case .success(let text) = result else { return }
            self.teachHeard = text
        }
    }

    func forgetVoice() {
        teachTimer?.invalidate(); teachTimer = nil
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
