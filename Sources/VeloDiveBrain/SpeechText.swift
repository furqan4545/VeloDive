// Cleans up what speech-to-text hands us ("Hey VeloDive, can you open Safari, please?") into a
// short command ("open Safari") before the instant grammar looks at it. Case is kept so that
// "type Hello World" types what was said; matching uses the lowercased copy.

import Foundation
import VeloDiveShared

struct SpokenCommand {
    /// Cleaned text with the user's casing ("open Safari").
    let text: String
    /// Lowercased copy used for matching ("open safari").
    let lower: String
    /// The whole utterance as heard, when this is one (nil for a part of a compound).
    /// "type …" takes its text from here: cleaning is for matching only and would drop
    /// trailing words and punctuation the user wanted typed ("type see you now").
    let raw: String?

    init(_ raw: String) {
        let cleaned = SpeechText.clean(raw)
        text = cleaned
        lower = cleaned.lowercased()
        self.raw = raw
    }

    init(text: String) {
        self.text = text
        lower = text.lowercased()
        raw = nil
    }

    /// The cased remainder of `text` after dropping the first `prefixCount` characters of
    /// `lower` (lowercasing rarely changes length; fall back to lower if it does).
    func payload(afterPrefixOf count: Int) -> String {
        let source = text.count == lower.count ? text : lower
        guard count <= source.count else { return "" }
        return String(source.dropFirst(count)).trimmingCharacters(in: .whitespaces)
    }
}

enum SpeechText {
    /// Wake words and politeness that never change what the user wants.
    private static let leadingFillers: [String] = [
        // The name as speech-to-text writes it: "VeloDive", "Velo dive", "Velo-Dive", "Vello dive".
        "hey velodive", "hey velo dive", "hey velo-dive", "hey vello dive", "hey, velodive", "hey, velo dive",
        "ok velodive", "okay velodive", "ok velo dive", "okay velo dive", "hi velodive", "hi velo dive",
        "velodive", "velo dive", "velo-dive", "vello dive",
        "hey siri", // people slip; harmless to drop
        "um", "uh", "erm", "hmm", "so", "okay", "ok", "alright", "all right", "hey",
        "can you please", "could you please", "would you please", "will you please",
        "can you", "could you", "would you", "will you", "would you mind",
        "i want you to", "i'd like you to", "i need you to", "i want to", "i'd like to", "i need to",
        "go ahead and", "please", "just", "quickly", "let's", "lets",
    ]
    private static let trailingFillers: [String] = [
        "please", "for me", "thanks", "thank you", "right now", "now", "quickly", "real quick",
    ]

    /// Hesitations speech-to-text writes anywhere in a sentence ("open safari and uh search").
    private static let midFillers = try! NSRegularExpression(pattern: #"(?:^|(?<=\s))(?:uh+|um+|uhm+|erm+)[,.]?(?=\s|$)\s*"#,
                                                                 options: [.caseInsensitive])
    /// "open, notes", "go to, youtube": a pause right after the command verb.
    private static let verbComma = try! NSRegularExpression(
        pattern: #"^(open|launch|start|quit|close|switch to|go to|search for|search|play|turn on|turn off|show me|find)\s*,\s+"#,
        options: [.caseInsensitive])

    /// Strips wake words, politeness, fillers, end punctuation and extra spaces. (For matching:
    /// text to type comes from the words as heard, see cleanLeading.)
    static func clean(_ raw: String) -> String {
        var s = normalized(raw)
        s = midFillers.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "")
        s = collapseSpaces(s)
        var changed = true
        var guardCount = 0
        while changed && guardCount < 12 {
            changed = false
            guardCount += 1
            let before = s
            s = trimEdges(s)
            for f in leadingFillers {
                if let rest = dropWordPrefix(f, from: s) { s = rest; break }
            }
            s = trimEdges(s)
            for f in trailingFillers {
                if let rest = dropWordSuffix(f, from: s) { s = rest; break }
            }
            if s != before { changed = true }
        }
        return verbComma.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length),
                                                  withTemplate: "$1 ")
    }

    /// The words without "uh" and "um", everything else kept. (Live 22 Dec 2026: "Uh, turn the volume
    /// down" went to the big model, 12 seconds instead of 0.3.)
    static func withoutHesitations(_ raw: String) -> String {
        let s = midFillers.stringByReplacingMatches(in: raw, range: NSRange(location: 0, length: (raw as NSString).length), withTemplate: "")
            .trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? raw : s
    }

    /// Curly quotes made straight, line breaks and tabs made spaces, runs of spaces collapsed.
    static func normalized(_ raw: String) -> String {
        let s = raw
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "\u{201C}", with: "\"")
            .replacingOccurrences(of: "\u{201D}", with: "\"")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
        return collapseSpaces(s)
    }

    /// Like `clean`, but only at the start (wake words, politeness, leading punctuation):
    /// the end is kept exactly, for text the user wants typed.
    static func cleanLeading(_ raw: String) -> String {
        var s = normalized(raw)
        let lead = CharacterSet(charactersIn: " .,!?;:…")
        var changed = true
        var guardCount = 0
        while changed && guardCount < 12 {
            changed = false
            guardCount += 1
            let before = s
            s = String(s.drop(while: { $0.unicodeScalars.allSatisfy(lead.contains) }))
            for f in leadingFillers {
                if let rest = dropWordPrefix(f, from: s) { s = rest; break }
            }
            if s != before { changed = true }
        }
        return s.trimmingCharacters(in: .whitespaces)
    }

    /// Trims spaces and edge punctuation that speech-to-text adds (".", "!", "?", ",").
    static func trimEdges(_ s: String) -> String {
        let edge = CharacterSet(charactersIn: " .,!?;:…")
        return s.trimmingCharacters(in: edge)
    }

    static func collapseSpaces(_ s: String) -> String {
        return s.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
    }

    /// If `s` starts with the words of `prefix` (case-insensitive, whole words), returns the rest.
    static func dropWordPrefix(_ prefix: String, from s: String) -> String? {
        let low = s.lowercased()
        guard low.hasPrefix(prefix) else { return nil }
        let rest = s.dropFirst(prefix.count)
        if rest.isEmpty { return "" }
        // "VeloDive, open…", "Okay. Open…", "VeloDive! Open…": a word, then a space or a mark.
        let marks = CharacterSet(charactersIn: " ,.!?;:")
        guard let first = rest.unicodeScalars.first, marks.contains(first) else { return nil }
        return String(rest).trimmingCharacters(in: marks)
    }

    /// If `s` ends with the words of `suffix` (whole words), returns the rest.
    static func dropWordSuffix(_ suffix: String, from s: String) -> String? {
        let low = s.lowercased()
        guard low.hasSuffix(suffix), s.count > suffix.count else { return nil }
        let rest = s.dropLast(suffix.count)
        guard let last = rest.last, last == " " || last == "," else { return nil }
        return String(rest).trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
    }

    // MARK: - Numbers

    private static let units: [String: Int] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7,
        "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13,
        "fourteen": 14, "fifteen": 15, "sixteen": 16, "seventeen": 17, "eighteen": 18,
        "nineteen": 19, "a": 1, "an": 1, "once": 1, "twice": 2, "thrice": 3,
    ]
    private static let tens: [String: Int] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70,
        "eighty": 80, "ninety": 90,
    ]
    static let ordinals: [String: Int] = [
        "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5, "sixth": 6, "seventh": 7,
        "eighth": 8, "ninth": 9, "tenth": 10, "last": 9, "1st": 1, "2nd": 2, "3rd": 3, "4th": 4,
        "5th": 5, "6th": 6, "7th": 7, "8th": 8, "9th": 9,
    ]

    /// "3", "three", "twenty five", "a couple", "a few", "5 times" -> Int. nil if not a number.
    static func number(_ text: String) -> Int? {
        var t = text.lowercased().trimmingCharacters(in: .whitespaces)
        for suffix in [" times", " time", " more", " lines", " line", " steps", " notches", " clicks"] {
            if t.hasSuffix(suffix) { t = String(t.dropLast(suffix.count)) }
        }
        t = t.trimmingCharacters(in: .whitespaces)
        if let n = Int(t) { return n }
        if t == "a couple" || t == "a couple of" || t == "couple" { return 2 }
        if t == "a few" || t == "few" { return 3 }
        let words = t.replacingOccurrences(of: "-", with: " ").split(separator: " ").map(String.init)
        guard !words.isEmpty, words.count <= 3 else { return nil }
        var total = 0
        for w in words {
            if w == "and" { continue }
            if let u = units[w] { total += u; continue }
            if let t10 = tens[w] { total += t10; continue }
            if w == "hundred" { total = max(total, 1) * 100; continue }
            return nil
        }
        return total
    }

    // MARK: - Web addresses

    private static let tlds: Set<String> = [
        "com", "org", "net", "io", "co", "ai", "dev", "app", "edu", "gov", "uk", "de", "fr", "jp",
        "us", "ca", "me", "tv", "info", "xyz", "so", "gg", "ly", "sh", "to", "fm", "in", "au", "nl",
        "es", "it", "ch", "se", "no", "br", "mx", "kr", "cn", "eu", "be", "at", "dk", "fi", "pl",
        "pt", "nz", "ie", "sg", "hk", "tw", "ru", "biz", "news", "page", "site", "online", "store",
        "tech", "cloud", "blog", "art", "design", "studio", "games", "live", "pro", "one", "ua",
    ]

    /// Turns a spoken or written web address into a URL string, or nil if it isn't one.
    /// Accepts "google dot com", "www.apple.com", "https://x.com/home", "Wikipedia.org.".
    static func webAddress(_ text: String) -> String? {
        var t = text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " .,!?"))
        guard !t.isEmpty, t.count < 300 else { return nil }
        // "google dot com", "bbc dot co dot uk", "w w w dot apple dot com"
        t = t.replacingOccurrences(of: "w w w ", with: "www ")
        t = t.replacingOccurrences(of: " dot ", with: ".")
        t = t.replacingOccurrences(of: " slash ", with: "/")
        t = t.replacingOccurrences(of: ". ", with: ".")       // "google. com"
        t = t.replacingOccurrences(of: " .", with: ".")
        if t.hasPrefix("http://") || t.hasPrefix("https://") {
            guard !t.contains(" "), URL(string: t)?.host != nil else { return nil }
            return t
        }
        guard !t.contains(" ") else { return nil }
        let hostPart = t.split(separator: "/", maxSplits: 1).first.map(String.init) ?? t
        let labels = hostPart.split(separator: ".").map(String.init)
        guard labels.count >= 2, let tld = labels.last, tlds.contains(tld) else { return nil }
        for l in labels {
            guard !l.isEmpty, l.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { return nil }
        }
        let url = "https://" + t
        return URL(string: url) == nil ? nil : url
    }
}
