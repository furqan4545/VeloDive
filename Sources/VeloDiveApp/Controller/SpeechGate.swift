// Pure checks on what the microphone heard and what the speech model wrote.
// No state, no UI: easy to test and fast enough to run on the main thread
// (a 5 s phrase is 80 000 samples; one pass is well under a millisecond).

import Foundation

enum SpeechGate {
    static let sampleRate = 16_000.0
    /// Shorter than this is a tap, not speech (brief: "Too short (<0.25 s) … ignore").
    static let minSeconds = 0.25
    /// The loudest 30 ms window must be louder than this to count as speech. Freefall used
    /// -55 dBFS and a normal -52 dBFS room passed it, so Whisper invented "Thank you." on
    /// silence (study voice.json). -48 dBFS still passes quiet speech on a laptop mic.
    static let speechFloorDB = -48.0

    static func seconds(_ samples: [Float]) -> Double {
        return Double(samples.count) / sampleRate
    }

    /// RMS level of the loudest 30 ms window, in dBFS (-120 for digital silence).
    static func loudestWindowDB(_ samples: [Float]) -> Double {
        let window = 480   // 30 ms at 16 kHz
        guard !samples.isEmpty else { return -120 }
        var loudest: Float = 0
        var i = 0
        while i < samples.count {
            let end = min(samples.count, i + window)
            var sum: Float = 0
            var j = i
            while j < end { let v = samples[j]; sum += v * v; j += 1 }
            loudest = max(loudest, sum / Float(end - i))
            i = end
        }
        return loudest > 0 ? 10 * log10(Double(loudest)) : -120
    }

    enum Verdict: Equatable { case speech, tooShort, silent }

    static func check(_ samples: [Float]) -> Verdict {
        if seconds(samples) < minSeconds { return .tooShort }
        if loudestWindowDB(samples) < speechFloorDB { return .silent }
        return .speech
    }

    /// Phrases speech models write on near-silence. A transcript that is only one of these
    /// is treated as "nothing heard", never as a request.
    private static let hallucinations: Set<String> = [
        "thank you", "thanks", "thank you very much", "thanks for watching", "thank you for watching",
        "you", "bye", "okay", "so", "um", "uh", "hmm", "subtitles by the amara org community",
        "please subscribe", "",
    ]

    /// Trims, removes [BLANK_AUDIO]-style tags and returns "" for known silence hallucinations.
    /// Pass `keepShortWords` when the utterance answers a confirmation ("Okay." is a real yes).
    static func cleanTranscript(_ raw: String, keepShortWords: Bool = false) -> String {
        var t = raw
        // Remove bracketed noise tags: [BLANK_AUDIO], (silence), [Music], *coughs*.
        for pattern in ["\\[[^\\]]*\\]", "\\([^\\)]*\\)", "\\*[^\\*]*\\*"] {
            t = t.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        t = t.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if normalize(t).isEmpty { return "" }
        if !keepShortWords && hallucinations.contains(normalize(t)) { return "" }
        return t
    }

    /// Lowercase words only: punctuation becomes spaces, apostrophes vanish ("Don't!" → "dont").
    static func normalize(_ text: String) -> String {
        let lowered = text.lowercased().replacingOccurrences(of: "’", with: "").replacingOccurrences(of: "'", with: "")
        let mapped = lowered.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(mapped).split(separator: " ").joined(separator: " ")
    }

    enum Answer: Equatable { case yes, no, other }

    /// Any one of these words makes the answer a no, wherever it is: "absolutely not",
    /// "of course not", "not sure", "I don't think so", "yes, cancel" (normalize() drops
    /// apostrophes, so "don't" is "dont").
    private static let noWords: Set<String> = [
        "no", "not", "nope", "nah", "never", "neither", "nor", "nothing", "negative",
        "dont", "doesnt", "didnt", "cant", "cannot", "wont", "wouldnt", "shouldnt", "couldnt",
        "isnt", "arent", "wasnt", "aint", "cancel", "stop", "abort", "wait",
    ]
    private static let noPhrases = ["do not", "never mind", "nevermind", "hold on", "hang on"]
    private static let yesPhrases = ["yes", "yeah", "yep", "yup", "ya", "sure", "ok", "okay", "confirm",
                                     "confirmed", "do it", "go ahead", "go for it", "proceed", "please do",
                                     "affirmative", "correct", "absolutely", "of course", "send it", "yes please"]

    /// Reads an utterance as the answer to a pending confirmation. Anything with a "no" word
    /// is a no (fail closed: "yes, cancel" and "absolutely not" are no); it is a yes only when
    /// a yes phrase is there and no negation is. Long sentences are a new request, not an answer.
    static func confirmationAnswer(_ text: String) -> Answer {
        let n = normalize(text)
        let words = n.split(separator: " ").map(String.init)
        guard !words.isEmpty, words.count <= 6 else { return .other }
        let padded = " \(n) "
        if words.contains(where: { noWords.contains($0) }) { return .no }
        if noPhrases.contains(where: { padded.contains(" \($0) ") }) { return .no }
        if yesPhrases.contains(where: { padded.contains(" \($0) ") }) { return .yes }
        return .other
    }

    /// The whole utterance is just "stop" / "cancel" / "never mind": stop, don't run it.
    /// ("stop the timer" stays a request.)
    static func isStopUtterance(_ text: String) -> Bool {
        let n = normalize(text)
        return ["stop", "cancel", "never mind", "nevermind", "nothing", "forget it", "stop it",
                "abort", "stop stop", "cancel that", "no stop"].contains(n)
    }
}
