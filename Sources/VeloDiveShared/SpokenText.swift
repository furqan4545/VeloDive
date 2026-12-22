// What VeloDive's voice is given to read (22 Dec 2026). Caramel-2 reads words well and digits badly:
// "You owe $2,600.00 — the $2,400.00 total plus 10 days late (January 15 to January 25)" came out as
// "You owe dollar sixty two or it day for the total class". The same sentence in words is read
// perfectly, so money, dates, times, percentages and numbers are written out first, and long
// sentences are cut at their dashes (the voice starts sooner on short ones). Only for the voice:
// the screen shows the reply as it was written.
//
// Text only, so velodive-cli can check it (velodive-cli spoken "<text>").

import Foundation
import UniformTypeIdentifiers

public enum SpokenText {
    /// English replies with the digits and signs written as words. Other languages keep their digits
    /// (English number words inside them would be worse).
    public static func forVoice(_ text: String) -> String {
        var t = text.replacingOccurrences(of: "\r\n", with: "\n")
        guard looksEnglish(t) else { return t }
        t = plainMarks(t)
        t = replace(t, #"([$€£])\s?(\d[\d,]*)(?:\.(\d{1,2}))?(?:\s?(thousand|million|billion|trillion|[kKmMbB])\b)?"#, money)
        t = replace(t, #"\b(January|February|March|April|May|June|July|August|September|October|November|December|Jan|Feb|Mar|Apr|Jun|Jul|Aug|Sept|Sep|Oct|Nov|Dec)\b\.?\s(\d{1,2})(?:st|nd|rd|th)?\b(?!:)(?:,?\s((?:19|20)\d{2})\b)?"#, date)
        t = replace(t, #"\b(\d{1,2}):(\d{2})(?:\s?([AaPp])\.?[Mm]\b\.?)?"#, time)
        t = replace(t, #"\b(\d{1,2})\s?([AaPp])\.?[Mm]\b\.?"#) { "\(words($0[1])) \($0[2].uppercased()) M" }
        t = replace(t, #"(\d[\d,]*(?:\.\d+)?)\s?%"#) { "\(words($0[1])) percent" }
        t = replace(t, #"\b(\d{1,3})(?:st|nd|rd|th)\b"#) { ordinal(Int($0[1]) ?? 0) }
        t = replace(t, #"\b(\d+(?:\.\d+){2,})\b"#) { $0[1].split(separator: ".").map { words(String($0)) }.joined(separator: " point ") }
        t = replace(t, #"(?<=\d)\s?[–-]\s?(?=\d)"#) { _ in " to " }
        t = replace(t, #"(?<![\w.])[-−](?=\d)"#) { _ in "minus " }
        t = replace(t, #"(?<![A-Za-z\d.,])((?:19|20)\d{2})(?![\d,.]\d|\w)"#) { year(Int($0[1]) ?? 0) }
        t = replace(t, #"(\d[\d,]*(?:\.\d+)?)"#) { words($0[1]) }
        t = t.replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\s+([.,!?;:])"#, with: "$1", options: .regularExpression)
        t = t.replacingOccurrences(of: #",\s*([.!?])"#, with: "$1", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Pieces

    /// Signs the voice stumbles on: dashes end the sentence, brackets become commas, list marks,
    /// quotes and Markdown stars go.
    private static func plainMarks(_ s: String) -> String {
        // Hidden direction marks (web pages put them round shortcuts), a shortcut in brackets, key signs.
        var t = s.replacingOccurrences(of: #"[\u200E\u200F\u202A-\u202E\u2066-\u2069]"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\s*\([⌘⌥⌃⇧]+[^()]{0,12}\)"#, with: "", options: .regularExpression)
        for (sign, name) in ["⌘": "Command ", "⌥": "Option ", "⌃": "Control ", "⇧": "Shift "] { t = t.replacingOccurrences(of: sign, with: name) }
        t = replace(t, #"(?<![\w./@:-])([\w-]*[A-Za-z][\w-]*)\.([A-Za-z][A-Za-z0-9]{1,4})(?![\w/@:-]|\.\w)"#, fileName)
        t = replace(t, #"(?m)^\s*(?:[-*•]|\d{1,2}[.)])\s+"#) { _ in "" }
        t = replace(t, #"(?m)([^\s.!?:;,])[ \t]*\n+"#) { "\($0[1]). " }
        t = t.replacingOccurrences(of: "\n", with: " ")
        t = t.replacingOccurrences(of: #"[*_`#“”"]+"#, with: "", options: .regularExpression)
        t = replace(t, #"\s+[—–]\s+(\S)"#) { ". " + $0[1].uppercased() }
        t = t.replacingOccurrences(of: "—", with: ", ")
        t = t.replacingOccurrences(of: #"\s*\(\s*"#, with: ", ", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\s*\)"#, with: ",", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\s&\s"#, with: " and ", options: .regularExpression)
        t = replace(t, #"(\d)\s?[×x]\s?(\d)"#) { "\($0[1]) times \($0[2])" }
        return t
    }

    /// "phone.pdf" was read as "phone bitf": the name, then its ending in capitals, as in "PDF files".
    /// Only endings the Mac knows as a kind of file, so web addresses stay whole.
    private static func fileName(_ g: [String]) -> String {
        guard g[2].lowercased() != "com", isFileEnding(g[2].lowercased()) else { return g[0] }
        return "\(g[1].replacingOccurrences(of: "_", with: " ")) \(g[2].uppercased())"
    }

    private static func isFileEnding(_ e: String) -> Bool {
        if #available(macOS 11.0, *) { return UTType(filenameExtension: e).map { !$0.isDynamic } ?? false }
        return ["pdf", "txt", "rtf", "doc", "docx", "xls", "xlsx", "csv", "ppt", "pptx", "pages", "numbers", "key", "md", "html",
                "png", "jpg", "jpeg", "heic", "gif", "svg", "mov", "mp4", "mp3", "wav", "m4a", "zip", "dmg", "app", "json"].contains(e)
    }

    private static func money(_ g: [String]) -> String {
        let unit = ["$": ("dollar", "cent"), "€": ("euro", "cent"), "£": ("pound", "penny")][g[1]] ?? ("dollar", "cent")
        let whole = Int(g[2].replacingOccurrences(of: ",", with: "")) ?? 0
        let scales = ["k": "thousand", "m": "million", "b": "billion"]
        if !g[4].isEmpty {
            let scale = scales[g[4].lowercased()] ?? g[4].lowercased()
            return words(g[2] + (g[3].isEmpty ? "" : "." + g[3])) + " \(scale) \(unit.0)s"
        }
        let cents = Int(g[3].count == 1 ? g[3] + "0" : g[3]) ?? 0
        let main = "\(spell(whole)) \(unit.0)\(whole == 1 ? "" : "s")"
        guard cents > 0 else { return main }
        let small = cents == 1 ? unit.1 : (unit.1 == "penny" ? "pence" : "cents")
        return whole == 0 ? "\(spell(cents)) \(small)" : "\(main) and \(spell(cents)) \(small)"
    }

    private static let months = ["Jan": "January", "Feb": "February", "Mar": "March", "Apr": "April", "Jun": "June", "Jul": "July",
                                 "Aug": "August", "Sept": "September", "Sep": "September", "Oct": "October", "Nov": "November", "Dec": "December"]
    private static func date(_ g: [String]) -> String {
        guard let d = Int(g[2]), (1...31).contains(d) else { return g[0] }
        return "\(months[g[1]] ?? g[1]) \(ordinal(d))" + (g[3].isEmpty ? "" : ", \(year(Int(g[3]) ?? 0))")
    }

    private static func time(_ g: [String]) -> String {
        guard let h = Int(g[1]), let m = Int(g[2]), h < 25, m < 60 else { return "\(words(g[1])) \(words(g[2]))" }
        let half = g[3].isEmpty ? "" : " \(g[3].uppercased()) M"
        if m == 0 { return spell(h) + (half.isEmpty ? " o'clock" : half) }
        return "\(spell(h)) \(m < 10 ? "oh " : "")\(spell(m))\(half)"
    }

    /// 1999 -> nineteen ninety-nine, 2005 -> two thousand five, 2026 -> twenty twenty-six.
    private static func year(_ y: Int) -> String {
        let a = y / 100, b = y % 100
        if (2000...2009).contains(y) { return spell(y) }
        if b == 0 { return "\(spell(a)) hundred" }
        return "\(spell(a)) \(b < 10 ? "oh " : "")\(spell(b))"
    }

    /// "2,400" "3.14" "0042" "8005551234": written out; long runs and leading zeros digit by digit.
    private static func words(_ digits: String) -> String {
        let clean = digits.replacingOccurrences(of: ",", with: "")
        let parts = clean.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        let whole = parts[0]
        let byDigit = (whole.count > 1 && whole.hasPrefix("0")) || (whole.count >= 7 && !digits.contains(","))
        var out = byDigit ? whole.map { spell(Int(String($0)) ?? 0) }.joined(separator: " ") : spell(Int(whole) ?? 0)
        if parts.count > 1, !parts[1].isEmpty {
            out += " point " + parts[1].map { spell(Int(String($0)) ?? 0) }.joined(separator: " ")
        }
        return out + (digits.hasSuffix(",") ? "," : "")
    }

    private static let speller: NumberFormatter = {
        let f = NumberFormatter(); f.locale = Locale(identifier: "en_US"); f.numberStyle = .spellOut; return f
    }()
    private static func spell(_ n: Int) -> String { speller.string(from: NSNumber(value: n)) ?? String(n) }

    static func ordinal(_ n: Int) -> String {
        let irregular = ["one": "first", "two": "second", "three": "third", "five": "fifth", "eight": "eighth",
                         "nine": "ninth", "twelve": "twelfth"]
        let s = spell(n)
        let cut = s.lastIndex(where: { $0 == "-" || $0 == " " }).map { s.index(after: $0) } ?? s.startIndex
        let last = String(s[cut...])
        let end = irregular[last] ?? (last.hasSuffix("y") ? String(last.dropLast()) + "ieth" : last + "th")
        return String(s[..<cut]) + end
    }

    /// Latin letters, and either common English words or too short to tell.
    static func looksEnglish(_ s: String) -> Bool {
        let letters = s.unicodeScalars.filter { $0.properties.isAlphabetic }
        guard !letters.isEmpty else { return true }
        let ascii = letters.filter { $0.isASCII }.count
        guard Double(ascii) / Double(letters.count) > 0.97 else { return false }
        let w = s.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "'" }).map(String.init)
        guard w.count >= 8 else { return true }
        let common: Set<String> = ["the", "a", "an", "is", "are", "you", "your", "to", "of", "and", "in", "on", "it", "for",
                                   "that", "with", "was", "at", "i", "this", "from", "by", "not", "have", "be"]
        return w.contains(where: common.contains)
    }

    /// Replaces each match with what `make` returns for its groups ("" for a group that didn't match).
    private static func replace(_ s: String, _ pattern: String, _ make: ([String]) -> String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return s }
        let ns = s as NSString
        var out = "", at = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: at, length: m.range.location - at))
            let groups = (0..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? "" : ns.substring(with: m.range(at: $0)) }
            let made = make(groups)
            if let last = out.last, last.isLetter, let first = made.first, first.isLetter, groups[0].first?.isNumber == true { out += " " }
            out += made
            at = m.range.location + m.range.length
        }
        return out + ns.substring(from: at)
    }
}
