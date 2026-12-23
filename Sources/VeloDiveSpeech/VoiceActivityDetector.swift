// Energy voice-activity detection for hands-free listening: cuts a continuous 16 kHz mono
// stream into finished phrases. Pure logic (no audio device, no threads), so the same code
// runs live in HandsFreeListener and offline in tests on WAV files.
//
// How it decides, per 20 ms frame (RMS in dBFS):
//   - noise floor = a slow percentile (15th) of the last 8 s of frames, re-read every 200 ms;
//     -65 dBFS until 1 s of audio has been seen, clamped to -85...-30 dBFS;
//   - start threshold = max(floor x3 in amplitude (+9.5 dB), -50 dBFS); a phrase starts when
//     frames stay above it for 120 ms (gaps of up to 40 ms allowed), with 300 ms of pre-roll;
//   - during a phrase a frame counts as voiced above (start threshold - 3 dB) (hysteresis, so
//     soft word endings don't end it); 1 s without a voiced frame ends the phrase (700 ms cut
//     people off at a thinking pause, and the rest of the sentence became a second request);
//   - phrases with under 350 ms of speech or under 200 ms of voiced frames are dropped
//     (clicks, coughs, a door); phrases reaching 20 s are cut at the quietest frame of their
//     last 2 s and delivered, and listening continues with the rest;
//   - a phrase keeps at most 300 ms of the silence after its last voiced frame (shorter
//     input = faster transcription);
//   - while a phrase goes on, its newest 2.5 s are handed over (.soFar): first after 700 ms, then
//     every 400 ms, and only when there was new sound. So the app can tell whose voice it is, and
//     whether there are words, before the phrase is over (and soon when typing came before them);
//   - after reset(holdUntilQuietMillis:) no phrase starts until there has been that much quiet
//     (below the start threshold): speech already going when listening (re)starts, like the
//     end of a sentence said past a push-to-talk release, is not taken as a new phrase.
// Levels: one meter value (0...1) per 50 ms of audio, the same scale as push to talk.

import Accelerate
import Foundation

struct VADConfig {
    var sampleRate = 16_000
    var frameMillis = 20
    var startMillis = 120             // above the threshold this long = speech
    var startGapMillis = 40           // dips allowed while confirming a start
    var endSilenceMillis = 1_000      // no voiced frame this long = end of phrase
    var preRollMillis = 300
    var minSpeechMillis = 350         // detected start -> last voiced frame
    var minVoicedMillis = 200         // voiced frames inside the phrase
    var maxPhraseMillis = 20_000
    var cutSearchMillis = 2_000       // where to look for a quiet cut point at the max length
    var trailingKeepMillis = 300      // silence kept after the last voiced frame
    var floorRatio = 3.0              // amplitude ratio over the noise floor (+9.5 dB)
    var minStartDB = -50.0
    var hysteresisDB = 3.0
    var floorWindowMillis = 8_000
    var floorPercentile = 0.15
    var floorUpdateMillis = 200
    var floorWarmupMillis = 1_000     // history needed before the percentile is trusted
    var initialFloorDB = -65.0
    var floorMinDB = -85.0
    var floorMaxDB = -30.0
    var levelMillis = 50
    var firstLookMillis = 700         // speech this long: the phrase so far is handed over
    var lookMillis = 400              // and again this much later
    var lookNewVoicedMillis = 200     // new voiced frames a look needs
    var lookKeepMillis = 2_500        // at most this much of the phrase (its newest part)

    func samples(_ millis: Int) -> Int { return millis * sampleRate / 1000 }
}

enum VADEvent {
    /// Mic meter 0...1, one per 50 ms of audio.
    case level(Float)
    /// Speech confirmed (120 ms above the threshold). `sample` = first sample of the speech
    /// (absolute index in the stream, before pre-roll).
    case speechStart(sample: Int)
    /// The phrase that is going on, up to now (its last 2.5 s at most, pre-roll included).
    /// `whole`: nothing was cut off, so it still begins where the phrase does.
    case soFar(samples: [Float], whole: Bool)
    /// A finished phrase (pre-roll included). Indices are absolute stream positions.
    case utterance(samples: [Float], startSample: Int, endSample: Int, reason: VADEndReason)
    /// Speech that started but was too short to be a phrase.
    case dropped(speechMillis: Int, voicedMillis: Int)
}

enum VADEndReason: String {
    case silence      // 1 s of quiet
    case maxLength    // cut at 20 s
    case flush        // the stream ended (stop, pause, end of file)
}

final class VoiceActivityDetector {
    let config: VADConfig

    private let frameLen: Int
    private let levelLen: Int
    private let dbRatio: Double                  // floorRatio in dB

    // Stream position (absolute sample index of the next sample to arrive).
    private(set) var position = 0

    // Partial frame / level window carried between calls.
    private var frameCarry: [Float] = []
    private var levelCarry: [Float] = []

    // Recent audio for the pre-roll: `recent[0]` is absolute sample `recentStart`.
    private var recent: [Float] = []
    private var recentStart = 0
    private let recentKeep: Int

    // Noise floor.
    private var floorHistory: [Double]           // ring of frame dB values
    private var floorHistoryNext = 0
    private var floorHistoryCount = 0
    private var framesSinceFloorUpdate = 0
    private(set) var floorDB: Double

    // Start confirmation.
    private var candidateStart = -1              // absolute sample, -1 = none
    private var candidateAbove = 0               // frames above the threshold
    private var candidateGap = 0                 // frames below since the last above
    // Quiet frames still needed before a phrase may start (see reset(holdUntilQuietMillis:)).
    private var holdFrames = 0
    private var quietNeeded = 0

    // Current phrase.
    private(set) var inSpeech = false
    private var phrase: [Float] = []
    private var phraseStart = 0                  // absolute sample of phrase[0] (pre-roll incl.)
    private var speechStart = 0                  // detected start (no pre-roll)
    private var lastVoicedEnd = 0                // absolute sample after the last voiced frame
    private var voicedFrames = 0
    private var nextLook = 0                     // absolute sample at which .soFar is next due
    private var voicedAtLook = 0                 // voicedFrames at the last one
    private var phraseFrameDB: [Double] = []     // per frame of the phrase since speechStart frame grid

    init(config: VADConfig = VADConfig()) {
        self.config = config
        frameLen = config.samples(config.frameMillis)
        levelLen = config.samples(config.levelMillis)
        dbRatio = 20 * log10(config.floorRatio)
        recentKeep = config.samples(config.preRollMillis + config.startMillis + config.startGapMillis * 4 + 200)
        floorHistory = [Double](repeating: 0, count: max(1, config.floorWindowMillis / config.frameMillis))
        floorDB = config.initialFloorDB
        recent.reserveCapacity(recentKeep * 2 + 4096)
        phrase.reserveCapacity(config.samples(config.maxPhraseMillis + 1_000))
    }

    /// Threshold a frame must pass to start a phrase, in dBFS.
    var startThresholdDB: Double { return max(floorDB + dbRatio, config.minStartDB) }
    /// Threshold a frame must pass to count as voiced inside a phrase.
    var voicedThresholdDB: Double { return startThresholdDB - config.hysteresisDB }

    /// Forgets the phrase in progress and the pre-roll (after pause/resume). The noise floor
    /// is kept when `keepFloor` (it describes the room, not the phrase). With
    /// `holdUntilQuietMillis`, the next phrase can only start after that much quiet: a person
    /// still talking at this moment is finishing something said before, not starting a request.
    func reset(keepFloor: Bool, holdUntilQuietMillis: Int = 0) {
        frameCarry.removeAll(keepingCapacity: true)
        levelCarry.removeAll(keepingCapacity: true)
        recent.removeAll(keepingCapacity: true)
        recentStart = position
        candidateStart = -1; candidateAbove = 0; candidateGap = 0
        holdFrames = max(0, holdUntilQuietMillis / config.frameMillis)
        quietNeeded = holdFrames
        inSpeech = false
        phrase.removeAll(keepingCapacity: true)
        phraseFrameDB.removeAll(keepingCapacity: true)
        voicedFrames = 0
        if !keepFloor {
            floorHistoryNext = 0; floorHistoryCount = 0; framesSinceFloorUpdate = 0
            floorDB = config.initialFloorDB
        }
    }

    /// Feeds audio; calls `emit` for each event, in order.
    func process(_ samples: [Float], emit: (VADEvent) -> Void) {
        guard !samples.isEmpty else { return }
        emitLevels(samples, emit: emit)
        frameCarry.append(contentsOf: samples)
        var offset = 0
        while frameCarry.count - offset >= frameLen {
            let frame = Array(frameCarry[offset..<(offset + frameLen)])
            offset += frameLen
            processFrame(frame, emit: emit)
        }
        if offset > 0 { frameCarry.removeFirst(offset) }
    }

    /// Ends the stream: a phrase in progress is delivered if it is long enough.
    func flush(emit: (VADEvent) -> Void) {
        if inSpeech { finishPhrase(reason: .flush, emit: emit) }
        candidateStart = -1; candidateAbove = 0; candidateGap = 0
    }

    // MARK: - Frames

    private func processFrame(_ frame: [Float], emit: (VADEvent) -> Void) {
        let frameStart = position
        position += frame.count
        let db = frame.withUnsafeBufferPointer { AudioAnalysis.rmsDB($0.baseAddress!, count: $0.count) }
        updateFloor(db)

        if inSpeech {
            phrase.append(contentsOf: frame)
            phraseFrameDB.append(db)
            if db > voicedThresholdDB {
                lastVoicedEnd = position
                voicedFrames += 1
            }
            if position - lastVoicedEnd >= config.samples(config.endSilenceMillis) {
                finishPhrase(reason: .silence, emit: emit)
            } else if phrase.count >= config.samples(config.maxPhraseMillis) {
                cutAtMaxLength(emit: emit)
            } else if position >= nextLook,
                      (voicedFrames - voicedAtLook) * config.frameMillis >= config.lookNewVoicedMillis {
                nextLook = position + config.samples(config.lookMillis)
                voicedAtLook = voicedFrames
                let keep = config.samples(config.lookKeepMillis)
                emit(.soFar(samples: Array(phrase.suffix(keep)), whole: phrase.count <= keep))
            }
            return
        }

        // Idle: keep the pre-roll, look for a start.
        recent.append(contentsOf: frame)
        if recent.count > recentKeep * 2 {
            let drop = recent.count - recentKeep
            recent.removeFirst(drop)
            recentStart += drop
        }
        if quietNeeded > 0 {
            // Holding after a reset: any frame loud enough to start a phrase restarts the wait.
            quietNeeded = db > startThresholdDB ? holdFrames : quietNeeded - 1
            return
        }
        if db > startThresholdDB {
            if candidateStart < 0 { candidateStart = frameStart }
            candidateAbove += 1
            candidateGap = 0
        } else if candidateStart >= 0 {
            candidateGap += 1
            if candidateGap * config.frameMillis > config.startGapMillis {
                candidateStart = -1; candidateAbove = 0; candidateGap = 0
            }
        }
        if candidateStart >= 0, candidateAbove * config.frameMillis >= config.startMillis {
            beginPhrase(emit: emit)
        }
    }

    private func beginPhrase(emit: (VADEvent) -> Void) {
        speechStart = candidateStart
        let wanted = max(0, speechStart - config.samples(config.preRollMillis))
        let from = max(wanted, recentStart)
        phrase.removeAll(keepingCapacity: true)
        phrase.append(contentsOf: recent[(from - recentStart)...])
        phraseStart = from
        // Frame dB for the frames since the detected start (used to pick a quiet cut point).
        phraseFrameDB.removeAll(keepingCapacity: true)
        voicedFrames = candidateAbove
        lastVoicedEnd = position
        nextLook = speechStart + config.samples(config.firstLookMillis)
        voicedAtLook = 0
        inSpeech = true
        candidateStart = -1; candidateAbove = 0; candidateGap = 0
        recent.removeAll(keepingCapacity: true)
        recentStart = position
        emit(.speechStart(sample: speechStart))
    }

    private func finishPhrase(reason: VADEndReason, emit: (VADEvent) -> Void) {
        inSpeech = false
        let speechMs = (lastVoicedEnd - speechStart) * 1000 / config.sampleRate
        let voicedMs = voicedFrames * config.frameMillis
        let end = min(position, lastVoicedEnd + config.samples(config.trailingKeepMillis))
        let keep = max(0, min(phrase.count, end - phraseStart))
        if speechMs >= config.minSpeechMillis && voicedMs >= config.minVoicedMillis {
            emit(.utterance(samples: Array(phrase[0..<keep]), startSample: phraseStart,
                            endSample: phraseStart + keep, reason: reason))
        } else {
            emit(.dropped(speechMillis: speechMs, voicedMillis: voicedMs))
        }
        // The tail after the kept part becomes pre-roll for the next phrase.
        if keep < phrase.count {
            recent.removeAll(keepingCapacity: true)
            recent.append(contentsOf: phrase[keep...])
            recentStart = phraseStart + keep
        } else {
            recentStart = position
        }
        phrase.removeAll(keepingCapacity: true)
        phraseFrameDB.removeAll(keepingCapacity: true)
        voicedFrames = 0
    }

    /// The phrase hit the maximum length while the person is still talking: cut it at the
    /// quietest frame of its last 2 s (between words, not mid-word), deliver the first part,
    /// and keep going with the rest as a new phrase.
    private func cutAtMaxLength(emit: (VADEvent) -> Void) {
        let searchFrames = min(phraseFrameDB.count, config.cutSearchMillis / config.frameMillis)
        var cutFrameFromEnd = 0
        if searchFrames > 0 {
            var quietest = Double.infinity
            for i in 0..<searchFrames {
                let idx = phraseFrameDB.count - 1 - i
                if phraseFrameDB[idx] < quietest { quietest = phraseFrameDB[idx]; cutFrameFromEnd = i + 1 }
            }
        }
        // Cut after the quietest frame's start: everything before it is delivered.
        let cut = max(1, phrase.count - cutFrameFromEnd * frameLen)
        let first = Array(phrase[0..<cut])
        let rest = Array(phrase[cut...])
        let restDB = Array(phraseFrameDB.suffix(cutFrameFromEnd))
        emit(.utterance(samples: first, startSample: phraseStart, endSample: phraseStart + cut, reason: .maxLength))
        phraseStart += cut
        speechStart = phraseStart
        phrase.removeAll(keepingCapacity: true)
        phrase.append(contentsOf: rest)
        phraseFrameDB = restDB
        voicedFrames = restDB.filter { $0 > voicedThresholdDB }.count
        if lastVoicedEnd < phraseStart { lastVoicedEnd = phraseStart }
        nextLook = phraseStart + config.samples(config.firstLookMillis)
        voicedAtLook = 0
        emit(.speechStart(sample: speechStart))
    }

    // MARK: - Noise floor

    private func updateFloor(_ db: Double) {
        floorHistory[floorHistoryNext] = db
        floorHistoryNext = (floorHistoryNext + 1) % floorHistory.count
        floorHistoryCount = min(floorHistoryCount + 1, floorHistory.count)
        framesSinceFloorUpdate += 1
        guard framesSinceFloorUpdate * config.frameMillis >= config.floorUpdateMillis else { return }
        framesSinceFloorUpdate = 0
        guard floorHistoryCount * config.frameMillis >= config.floorWarmupMillis else { return }
        var values = Array(floorHistory[0..<floorHistoryCount])
        values.sort()
        let idx = min(values.count - 1, max(0, Int(Double(values.count) * config.floorPercentile)))
        floorDB = min(config.floorMaxDB, max(config.floorMinDB, values[idx]))
    }

    // MARK: - Levels

    private func emitLevels(_ chunk: [Float], emit: (VADEvent) -> Void) {
        levelCarry.append(contentsOf: chunk)
        guard levelCarry.count >= levelLen else { return }
        var start = 0
        levelCarry.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            while buf.count - start >= levelLen {
                emit(.level(AudioAnalysis.meterLevel(db: AudioAnalysis.rmsDB(base + start, count: levelLen))))
                start += levelLen
            }
        }
        levelCarry.removeFirst(start)
    }
}
