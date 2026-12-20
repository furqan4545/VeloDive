// Loudness math on 16 kHz mono Float32 samples (Accelerate / vDSP, no allocations).

import Accelerate
import Foundation

enum AudioAnalysis {
    static let sampleRate = 16_000.0

    /// The silence gate: below this, no 30 ms window counts as speech and the model is not run.
    /// Adapted from Freefall (MIT): src/freefall/audio/utterance.py (heard_speech, -55 dBFS).
    static let speechGateDB = -55.0

    /// RMS level in dBFS of `count` samples starting at `base` (-120 for digital silence).
    static func rmsDB(_ base: UnsafePointer<Float>, count: Int) -> Double {
        guard count > 0 else { return -120 }
        var meanSquare: Float = 0
        vDSP_measqv(base, 1, &meanSquare, vDSP_Length(count))
        return meanSquare > 1e-12 ? 10 * log10(Double(meanSquare)) : -120
    }

    /// The loudest 30 ms window of a recording, in dBFS. -120 for empty or silent input.
    static func loudestWindowDB(_ samples: [Float], windowMillis: Double = 30) -> Double {
        let window = max(1, Int(sampleRate * windowMillis / 1000))
        guard !samples.isEmpty else { return -120 }
        return samples.withUnsafeBufferPointer { buf -> Double in
            guard let base = buf.baseAddress else { return -120 }
            var loudest = -120.0
            var start = 0
            while start < buf.count {
                let n = min(window, buf.count - start)
                loudest = max(loudest, rmsDB(base + start, count: n))
                start += window
            }
            return loudest
        }
    }

    /// True when at least one 30 ms window is above the speech gate (-55 dBFS).
    static func hasSpeech(_ samples: [Float]) -> Bool {
        return loudestWindowDB(samples) > speechGateDB
    }

    /// Maps an RMS level to the 0...1 meter value the HUD draws (-50 dBFS -> 0, -10 dBFS -> 1).
    static func meterLevel(db: Double) -> Float {
        return Float(min(1, max(0, (db + 50) / 40)))
    }

    /// A copy with NaN / infinity replaced by 0 (the engine rejects non-finite input),
    /// or nil when every sample is already finite (the common case: no copy).
    static func finiteCopyIfNeeded(_ samples: [Float]) -> [Float]? {
        guard samples.contains(where: { !$0.isFinite }) else { return nil }
        return samples.map { $0.isFinite ? max(-1, min(1, $0)) : 0 }
    }
}
