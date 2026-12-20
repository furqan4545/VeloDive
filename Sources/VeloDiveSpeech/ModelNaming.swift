// Reads what a speech model is from its file / folder name (and, when available, from the
// metadata-only probe): family, size, English-only, a human name, quantization.

import Foundation

struct ModelTraits {
    var family: String          // "parakeet" | "whisper" | "moonshine" | "canary" | ...
    var size: String?           // "0.6b", "110m", "1.1b", "tiny", "base", "small", "medium", "large", "turbo"
    var englishOnly: Bool?
    var name: String            // "Parakeet 0.6B unified (English)"
}

enum ModelNaming {
    /// Words that mark a speech-to-text model in a file, folder or repo name.
    private static let familyWords: [(word: String, family: String)] = [
        ("cohere-transcribe", "cohere"), ("cohere_transcribe", "cohere"),
        ("parakeet", "parakeet"), ("whisper", "whisper"), ("moonshine", "moonshine"),
        ("canary", "canary"), ("sensevoice", "sensevoice"), ("sense-voice", "sensevoice"),
        ("nemotron-speech", "nemotron"), ("fastconformer", "fastconformer"), ("fast-conformer", "fastconformer"),
        ("zipformer", "zipformer"), ("paraformer", "paraformer"), ("wav2vec", "wav2vec2"),
        ("voxtral", "voxtral"), ("qwen3-asr", "qwen3_asr"), ("qwen3_asr", "qwen3_asr"),
        ("granite-speech", "granite"), ("gigaam", "gigaam"),
    ]
    /// Whole tokens that also mark speech-to-text ("nemo-asr-...", "conformer-ctc-stt").
    private static let asrTokens: Set<String> = ["asr", "stt", "conformer"]

    /// Not speech-to-text, or not a real model: voice activity, diarization, turn taking,
    /// language ID, and whisper.cpp's tiny test fixtures.
    private static let auxiliaryWords = ["for-tests", "silero", "pyannote", "diariz", "smart-turn", "smart_turn",
                                         "turn-detector", "speaker-", "segmentation", "langid", "punct"]
    private static let auxiliaryTokens: Set<String> = ["vad", "lid", "tts"]

    static func tokens(_ s: String) -> [String] {
        return s.lowercased().components(separatedBy: CharacterSet(charactersIn: "-_./ ")).filter { !$0.isEmpty }
    }

    /// The family named in `text`, or nil when it doesn't look like speech-to-text.
    static func family(in text: String) -> String? {
        let lower = text.lowercased()
        for (word, family) in familyWords where lower.contains(word) { return family }
        if !asrTokens.isDisjoint(with: tokens(lower)) { return "asr" }
        return nil
    }

    static func isAuxiliary(_ text: String) -> Bool {
        let lower = text.lowercased()
        if auxiliaryWords.contains(where: { lower.contains($0) }) { return true }
        return !auxiliaryTokens.isDisjoint(with: tokens(lower))
    }

    /// Family, size, language and a human name. `text` = file name plus any useful context
    /// (repo name, parent folder); `probe` = the metadata-only read, when there was one.
    static func traits(text: String, probe: ModelProbe?) -> ModelTraits {
        let lower = (text + " " + (probe.map { "\($0.variant) \($0.name)" } ?? "")).lowercased()
        var family = probe.map { normalizedArch($0.arch) } ?? ""
        if family.isEmpty || family == "unknown" {
            family = Self.family(in: lower) ?? (lower.contains("ggml") ? "whisper" : "unknown")
        }
        let size = sizeClass(family: family, lower: lower)
        let english = probe?.englishOnly ?? englishOnlyFromName(family: family, lower: lower)
        let name = displayName(family: family, size: size, lower: lower, englishOnly: english,
                               probe: probe, fallback: text)
        return ModelTraits(family: family, size: size, englishOnly: english, name: name)
    }

    /// Bits per weight hinted by the file name (higher = more accurate, slower). Legacy
    /// whisper.cpp files without a suffix are f16.
    static func quantBits(_ fileName: String) -> Int {
        let l = fileName.lowercased()
        if l.contains("f32") { return 32 }
        if l.contains("f16") || l.contains("bf16") { return 16 }
        for b in [8, 6, 5, 4, 3, 2] where l.contains("q\(b)") { return b }
        return 16
    }

    // MARK: - Private

    private static func normalizedArch(_ arch: String) -> String {
        let a = arch.lowercased()
        if a.isEmpty { return "" }
        // Cohere Transcribe's GGUF architecture is "cohere_v2" (2.0, 2.0 nano) or "cohere" (03-2026).
        // Only the probed architecture of a speech model gets here, so a Cohere LLM can't.
        if a.hasPrefix("cohere") { return "cohere" }
        for (word, family) in familyWords where a.contains(word) { return family }
        return a
    }

    private static func sizeClass(family: String, lower: String) -> String? {
        switch family {
        case "parakeet":
            if lower.contains("1.1b") { return "1.1b" }
            if lower.contains("0.6b") || lower.contains("600m") { return "0.6b" }
            if lower.contains("110m") { return "110m" }
            if lower.contains("120m") { return "120m" }
            return nil
        case "whisper":
            if lower.contains("turbo") { return "turbo" }
            for s in ["large", "medium", "small", "base", "tiny"] where lower.contains(s) { return s }
            return nil
        case "moonshine":
            for s in ["base", "tiny"] where lower.contains(s) { return s }
            return nil
        default:
            if let m = lower.range(of: #"\d+(\.\d+)?[mb]\b"#, options: .regularExpression) { return String(lower[m]) }
            return nil
        }
    }

    private static func englishOnlyFromName(family: String, lower: String) -> Bool? {
        let toks = Set(tokens(lower))
        switch family {
        case "whisper":
            return lower.contains(".en") || toks.contains("en") || lower.contains("distil")
        case "parakeet":
            if lower.contains("v3") || lower.contains("multilingual") { return false }
            return true      // v2, 110M, 1.1B and the unified-en models are English
        case "moonshine":
            let others: Set<String> = ["ar", "zh", "ja", "ko", "uk", "vi", "es"]
            return toks.isDisjoint(with: others)
        case "canary":
            return false
        case "cohere":
            return false
        default:
            if toks.contains("en") || lower.contains("english") { return true }
            return nil
        }
    }

    private static func displayName(family: String, size: String?, lower: String, englishOnly: Bool?,
                                    probe: ModelProbe?, fallback: String) -> String {
        let languages: String
        switch (family, englishOnly) {
        case (_, true?): languages = " (English)"
        case ("whisper", false?): languages = " (99 languages)"
        case ("parakeet", false?): languages = " (25 languages)"
        case ("cohere", false?): languages = lower.contains("arabic") ? " (Arabic and English)" : " (14 languages)"
        case (_, false?):
            if let n = probe?.languageCount, n > 1 { languages = " (\(n) languages)" } else { languages = " (multilingual)" }
        default: languages = ""
        }
        switch family {
        case "parakeet":
            var parts = ["Parakeet"]
            if let s = size { parts.append(s.uppercased()) }
            if lower.contains("unified") { parts.append("unified") }
            else if lower.contains("tdt_ctc") || lower.contains("tdt-ctc") { parts.append("TDT-CTC") }
            if lower.contains("v3") { parts.append("v3") } else if lower.contains("v2") { parts.append("v2") }
            return parts.joined(separator: " ") + languages
        case "whisper":
            var s: String
            switch size {
            case "turbo"?: s = "large-v3-turbo"
            case "large"?: s = lower.contains("v3") ? "large-v3" : (lower.contains("v2") ? "large-v2" : "large")
            case let x?: s = x
            case nil: s = ""
            }
            if englishOnly == true && !s.isEmpty && !s.hasPrefix("large") { s += ".en" }
            if lower.contains("distil") { s = "distil " + s }
            return ("Whisper " + s).trimmingCharacters(in: .whitespaces) + languages
        case "cohere":
            // cohere-transcribe-2.0-nano -> "Cohere Transcribe 2 Nano"; -2.0 -> "Cohere Transcribe 2";
            // -03-2026 -> "Cohere Transcribe (03-2026)".
            var s = "Cohere Transcribe"
            if lower.contains("2.0") || lower.contains("transcribe-2-") { s += " 2" }
            else if let d = lower.range(of: #"\d\d-20\d\d"#, options: .regularExpression) { s += " (\(lower[d]))" }
            if lower.contains("nano") { s += " Nano" }
            return s + languages
        case "moonshine":
            let s = size.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? ""
            return ("Moonshine " + s).trimmingCharacters(in: .whitespaces) + languages
        default:
            if let n = probe?.name, !n.isEmpty { return n + languages }
            let stem = (fallback as NSString).lastPathComponent
            return ((stem as NSString).deletingPathExtension) + languages
        }
    }
}
