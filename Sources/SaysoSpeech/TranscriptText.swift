// Turns raw recognizer output into the text the agent acts on.

import Foundation

enum TranscriptText {
    /// Bracketed groups that may be non-speech tags: [BLANK_AUDIO], [Music], (upbeat music),
    /// (laughs), *coughs*. Adapted from Freefall (MIT): src/freefall/audio/utterance.py:35-43,
    /// narrowed: only groups of 1-4 words made of letters are candidates, and isNoiseTag
    /// decides. Dictated text in brackets stays: "(555) 123-4567", "(draft)", "5*3*2".
    private static let groups: NSRegularExpression = {
        let word = #"[A-Za-z][A-Za-z'_-]*"#
        let words = #"\s*\#(word)(?:\s+\#(word)){0,3}\s*"#
        let pattern = #"\[(\#(words))\]|\((\#(words))\)|\*(\#(words))\*"#
        return try! NSRegularExpression(pattern: pattern)   // constant pattern: cannot fail
    }()

    /// Model special tokens and music symbols: <|endoftext|>, <|nospeech|>, <unk>, </s>, ♪.
    /// Other <...> text (dictated HTML like <div>) is kept.
    private static let tokens: NSRegularExpression = {
        let pattern = #"<\|[^|<>]{1,40}\|>|</?(?:unk|s|pad|blank|eos|bos|sil|noise|nospeech)>|[♪♫]+"#
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    /// Words that mark a bracketed group as a sound, not speech: "(upbeat music)",
    /// "[keyboard clicking]", "*clears throat*".
    private static let soundWords: Set<String> = [
        "music", "musical", "song", "singing", "humming", "whistling", "instrumental",
        "laugh", "laughs", "laughing", "laughter", "chuckle", "chuckles", "chuckling",
        "giggle", "giggles", "giggling", "applause", "clapping", "cheering",
        "silence", "silent", "pause", "inaudible", "indistinct", "unintelligible", "mumbling", "mumbles",
        "cough", "coughs", "coughing", "sigh", "sighs", "sighing", "sniff", "sniffs", "sniffing",
        "sneeze", "sneezes", "sneezing", "breath", "breathes", "breathing", "gasp", "gasps",
        "groan", "groans", "yawn", "yawns", "throat", "crying", "sobbing",
        "noise", "noises", "static", "beep", "beeps", "beeping", "typing", "clicking", "click",
        "clicks", "tapping", "knocking", "ringing", "buzzing", "chirping", "barking", "footsteps",
        "wind", "rain", "thunder", "blank_audio", "no_speech",
    ]

    /// Tags that are whole phrases rather than one sound word.
    private static let soundPhrases: Set<String> = [
        "blank audio", "no speech", "foreign language", "speaking foreign language",
        "speaking in foreign language", "speaks foreign language", "background noise",
        "background music", "sound", "sound effect", "sound effects",
    ]

    /// What Whisper says on near-silence. Dropped only when the recording was quiet.
    private static let silenceFillers: Set<String> = [
        "thank you", "thanks for watching", "thank you for watching", "thank you so much for watching",
        "you", "bye",
    ]

    /// Trims, drops non-speech tags, collapses whitespace. Returns "" when nothing real was
    /// said: only tags or punctuation, or a known Whisper silence phrase on a quiet recording
    /// (`loudestDB` = loudest 30 ms window, dBFS).
    static func clean(_ raw: String, loudestDB: Double) -> String {
        let untagged = removeTags(raw)
        let collapsed = untagged.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard collapsed.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else {
            return ""
        }
        if loudestDB < -40 {
            let key = collapsed.lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'")).inverted)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            if silenceFillers.contains(key) { return "" }
        }
        return collapsed
    }

    /// Replaces model tokens and bracketed non-speech tags with a space; keeps everything else.
    static func removeTags(_ text: String) -> String {
        let ns = tokens.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                                 withTemplate: " ") as NSString
        var out = ""
        var last = 0
        for m in groups.matches(in: ns as String, range: NSRange(location: 0, length: ns.length)) {
            // Capture 1, 2 or 3 holds the inside of [...], (...) or *...*.
            guard let inner = (1...3).map({ m.range(at: $0) }).first(where: { $0.location != NSNotFound }),
                  isNoiseTag(ns.substring(with: inner), square: m.range(at: 1).location != NSNotFound) else { continue }
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last)) + " "
            last = m.range.location + m.range.length
        }
        return out + ns.substring(from: last)
    }

    /// A bracketed group is a sound tag when it is a known sound word or phrase, or written
    /// like a model tag: ALL CAPS ([BLANK_AUDIO], (MUSIC PLAYING)) or, in square brackets,
    /// with an underscore. Never when it holds digits (the regex already excludes them).
    private static func isNoiseTag(_ inner: String, square: Bool) -> Bool {
        let words = inner.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard !words.isEmpty else { return false }
        let lower = words.map { $0.lowercased() }
        if soundPhrases.contains(lower.joined(separator: " ")) { return true }
        if lower.contains(where: { soundWords.contains($0) }) { return true }
        let letters = inner.filter { $0.isLetter }
        let allCaps = letters.count >= 2 && letters == letters.uppercased()
        return allCaps && (square || inner.contains("_") || words.count > 1)
    }
}
