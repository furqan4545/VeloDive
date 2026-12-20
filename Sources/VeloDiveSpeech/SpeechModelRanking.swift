// Which speech model to use when several are on the Mac.
//
// Apple silicon (Metal): Parakeet 0.6B > Parakeet 110M > Whisper small / base / large-v3-turbo
// > Moonshine. Intel (CPU only): the smaller, faster models first (Parakeet 110M, Whisper base,
// Moonshine) and the big ones last. A Mac whose first language isn't English prefers a
// multilingual model. Apple's built-in recognizer only when nothing else can run.

import Foundation
import VeloDiveShared

enum SpeechModelRanking {
    static var isAppleSilicon: Bool {
        #if arch(arm64)
        return true
        #else
        return false        // x86_64, including Rosetta: transcribe.cpp runs on the CPU
        #endif
    }

    static var userSpeaksEnglishFirst: Bool {
        return (Locale.preferredLanguages.first ?? "en").lowercased().hasPrefix("en")
    }

    static func best(from models: [SpeechModelInfo]) -> SpeechModelInfo? {
        let runnable = models.filter { $0.runnable }
        let engineModels = runnable.filter { $0.format != .appleBuiltIn }
        if let top = engineModels.max(by: { score($0) < score($1) }) { return top }
        return runnable.first { $0.format == .appleBuiltIn }
    }

    /// Runnable first, best first; then the rest by name.
    static func sorted(_ models: [SpeechModelInfo]) -> [SpeechModelInfo] {
        return models.sorted { a, b in
            if a.runnable != b.runnable { return a.runnable }
            let sa = score(a), sb = score(b)
            if sa != sb { return sa > sb }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    static func score(_ m: SpeechModelInfo, appleSilicon: Bool = isAppleSilicon,
                      englishUser: Bool = userSpeaksEnglishFirst) -> Double {
        if m.format == .appleBuiltIn { return 0 }
        let file = (m.path as NSString).lastPathComponent
        let traits = ModelNaming.traits(text: m.name + " " + file, probe: nil)
        let size = traits.size ?? ""
        var s: Double
        switch (m.family, appleSilicon) {
        case ("parakeet", true):
            s = ["0.6b": 100, "1.1b": 95, "110m": 90, "120m": 88][size] ?? 85
        case ("parakeet", false):
            s = ["110m": 100, "120m": 98, "0.6b": 70, "1.1b": 50][size] ?? 65
        case ("whisper", true):
            s = ["small": 80, "base": 78, "turbo": 76, "medium": 70, "large": 65, "tiny": 60][size] ?? 62
        case ("whisper", false):
            s = ["base": 92, "tiny": 85, "small": 80, "turbo": 45, "medium": 40, "large": 30][size] ?? 60
        case ("moonshine", true):
            s = size == "base" ? 55 : 52
        case ("moonshine", false):
            s = size == "base" ? 90 : 88
        case ("cohere", true):
            // The user's choice (20 Dec 2026): Cohere Transcribe 2 Nano first on Apple silicon
            // (1.59% WER on LibriSpeech, 14 languages); the full Cohere Transcribe 2 next.
            let lowerName = (m.name + " " + file).lowercased()
            s = lowerName.contains("nano") ? 104 : 102
        case ("cohere", false):
            // Its decoder writes token by token: slow on an Intel processor.
            s = 45
        case ("canary", _):
            s = appleSilicon ? 70 : 50
        default:
            s = 40
        }
        if !englishUser && m.englishOnly != true { s += 40 }     // their language beats English-only
        if englishUser && m.englishOnly == true { s += 2 }       // e.g. base.en over base
        if m.note?.contains("macOS may ask") == true { s -= 5 }  // avoid a privacy prompt if we can
        // Tie-break on precision: more bits on Apple silicon (accuracy), fewer on Intel (speed).
        let bits = Double(ModelNaming.quantBits(file))
        s += appleSilicon ? bits / 100 : -bits / 100
        return s
    }
}
