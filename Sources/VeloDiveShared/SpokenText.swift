// What VeloDive's voice is given to read (22 Dec 2026). Voices read words well and digits badly; the first one,
// Caramel-2, said:
// "You owe $2,600.00 — the $2,400.00 total plus 10 days late (January 15 to January 25)" came out as
// "You owe dollar sixty two or it day for the total class". The same sentence in words is read
// perfectly, so money, dates, times, phone numbers and other numbers are written out first, and long
// sentences are cut at their dashes (the voice starts sooner on short ones). Only for the voice:
// the screen shows the reply as it was written.
//
// The order matters: what belongs together (an address, a phone number, a date, a sum) is written out as
// one thing before the rules for single numbers see its digits. scripts/check-spoken.py holds the cases.
//
// Text only, so velodive-cli can check it (velodive-cli spoken "<text>").

import Foundation
import NaturalLanguage
import UniformTypeIdentifiers

public enum SpokenText {
    /// English replies with the digits and signs written as words. Other languages keep their digits
    /// (English number words inside them would be worse).
    public static func forVoice(_ text: String) -> String {
        var t = text.replacingOccurrences(of: "\r\n", with: "\n")
        t = t.replacingOccurrences(of: #"[\u00A0\u2000-\u200A\u202F]"#, with: " ", options: .regularExpression)
        t = String(String.UnicodeScalarView(t.unicodeScalars.filter { !($0.properties.isEmojiPresentation || $0.value == 0xFE0F || $0.value == 0x200D) }))
        guard looksEnglish(t) else { return t.trimmingCharacters(in: .whitespacesAndNewlines) }
        t = links(t)
        t = sums(t)
        t = phones(t)
        t = numberDates(t)
        t = plainMarks(t)
        t = ranges(t)
        t = slashes(t)
        t = replace(t, #"(?<![\w.)%])[-−](?=[$€£]?\d)"#) { _ in "minus " }
        t = replace(t, #"(?:\b(US|CA?|AU?)\s?)?([$€£])\s?(\d{1,3}(?:,\d{3})+|\d+)(?:\.(\d+))?(?:\s?(thousand|million|billion|trillion|bn|mn|tn|[kKmMbB])\b)?"#, money)
        t = replace(t, #"\b(January|February|March|April|May|June|July|August|September|October|November|December|Jan|Feb|Mar|Apr|Jun|Jul|Aug|Sept|Sep|Oct|Nov|Dec)\b\.?\s(\d{1,2})(?:st|nd|rd|th)?\b(?!:)(?:,?\s((?:19|20)\d{2})\b)?(?:( to )(\d{1,2})(?:st|nd|rd|th)?\b(?!:|[.,]\d|\s?%|\s?[AaPp]\.?[Mm]\b)(?:,?\s((?:19|20)\d{2})\b)?)?"#, date)
        // "4:30 PM. Press Send": that full stop ends the sentence; the one in "4:30 p.m. on Friday" or
        // "7:30 p.m. Friday" doesn't.
        t = replace(t, #"\b(\d{1,2}):(\d{2})(?::\d{2}(?=\s?[AaPp]\.?[Mm]\b))?(?:\s?"# + half + ")?", time)
        t = replace(t, #"\b(\d{1,2})\s?"# + half) { "\(words($0[1])) \($0[2].uppercased()) M" }
        t = replace(t, #"(?<=\d):(?=\d)"#) { _ in " to " }
        t = replace(t, #"(\d[\d,]*(?:\.\d+)?)\s?%"#) { "\(words($0[1])) percent" }
        t = decades(t)
        t = replace(t, #"\b(\d{1,3}(?:,\d{3})+|\d{1,4})(?:st|nd|rd|th)\b"#) { ordinal(Int($0[1].replacingOccurrences(of: ",", with: "")) ?? 0) }
        t = replace(t, #"\bv(?=\d+\.\d)"#) { _ in "version " }
        t = replace(t, #"(?<![\d.])(\d+(?:\.\d+){2,})(?!\d)"#) { $0[1].split(separator: ".").map { words(String($0)) }.joined(separator: " point ") }
        t = codes(t)
        t = units(t)
        t = replace(t, #"(?<![A-Za-z\d.,])((?:19|20)\d{2})(?![\d,.]\d|\w)"#) { year(Int($0[1]) ?? 0) }
        t = replace(t, #"(\d{1,3}(?:,\d{3})+(?:\.\d+)?|\d+(?:\.\d+)?)"#) { words($0[1]) }
        t = t.replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\s+([.,!?;:])"#, with: "$1", options: .regularExpression)
        t = t.replacingOccurrences(of: #",\s*([.!?])"#, with: "$1", options: .regularExpression)
        t = t.replacingOccurrences(of: #"^[\s,;]+|[\s,;]+$"#, with: "", options: .regularExpression)
        return t
    }

    /// AM or PM after a time, with its full stops, but not the one that ends the sentence.
    private static let half = #"([AaPp])(?:[Mm]\b|\.\s?[Mm]\b(?:\.(?!\s+(?!(?:(?:Mon|Tues|Wednes|Thurs|Fri|Satur|Sun)day|(?:January|February|March|April|May|June|July|August|September|October|November|December) \d|[ECMP][SD]?T|GMT|UTC|CES?T|BST|KST|JST|IST)\b)[A-Z]|\s*$))?)"#

    // MARK: What the voice gets at a time

    /// A piece of a reply, and the quiet after it in seconds.
    public struct Piece: Equatable {
        public let text: String
        public let pause: Double
    }

    /// Full stops that don't end a sentence: "Dr. Smith", "e.g. Safari", "John F. Kennedy", "the U.S. Senate"
    /// (but "four thirty P M." does).
    private static let shortForm = #"(?<!\b(?:Dr|Mr|Ms|St|Sr|Jr|Mt|Lt|Mrs|Prof|Sen|Gov|Gen|Rep|Rev|Hon|Col|Sgt|Capt|Inc|Ltd|Ave|Dept|Vol|vol|Fig|fig|Est|est|approx|pp?|ch|sec|Mon|Tues?|Wed|Thu|Thurs|Fri|Sat|Jan|Feb|Mar|Apr|Jun|Jul|Aug|Sept?|Oct|Nov|Dec|e\.g|i\.e))(?<!(?<![AP] )\b[A-Z])"#

    /// The reply in sentences. The voice makes a whole piece before its first sound, so a long first
    /// sentence also ends at an early comma: "Moved four PDF files," is heard while the rest is made.
    public static func pieces(_ text: String) -> [Piece] {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Its own name came out as "Vala".
        t = replace(t, #"\bVelo(?:\s?(Dive))?\b"#) { $0[1].isEmpty ? "Vellow" : "Vellow Dive" }
        t = replace(t, #"(?i)\bvs\b\.?"#) { _ in "versus" }
        var said = cut(t, at: "(?:" + shortForm + #"[.!?…]["')\]]*\s+(?=["'(]?[A-ZÀ-Þ\d])|(?<=\b(?:[A-Z]|Inc|Ltd|Ave))\.\s+(?=(?:It|The|This|That|These|There|He|She|They|You|Your|We|If|Then)\b))"#)
        guard !said.isEmpty else { return [] }
        var early: String?
        if let first = said.first, first.count > 70,
           let comma = first.range(of: #"^.{20,60}?[,;:]\s+(?!(?:nineteen|twenty|two thousand)\b)(?=.{15})"#, options: .regularExpression) {
            early = first[comma].trimmingCharacters(in: .whitespaces)
            said[0] = String(first[comma.upperBound...])
        }
        let sentences = said.enumerated().map { i, s in
            // "Say yes or no." was read as "yes or number": an ending "no." is its short form.
            Piece(text: s.replacingOccurrences(of: #"\b([Nn][Oo])\.$"#, with: "$1", options: .regularExpression),
                  pause: i == said.count - 1 ? 0.05 : 0.3)
        }
        return (early.map { [Piece(text: $0, pause: 0.08)] } ?? []) + sentences
    }

    private static func cut(_ s: String, at pattern: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [s] }
        let ns = s as NSString
        var out: [String] = [], at = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out.append(ns.substring(with: NSRange(location: at, length: m.range.location + m.range.length - at)))
            at = m.range.location + m.range.length
        }
        out.append(ns.substring(from: at))
        return out.map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.contains { $0.isLetter || $0.isNumber } }
    }

    // MARK: Things made of several parts

    /// [text](address) is its text, a mail address is spelled the way people say it, a web address is its site.
    private static func links(_ s: String) -> String {
        var t = replace(s, #"!?\[([^\]\n]+)\]\((?:[^()\n]|\([^()\n]*\))*\)"#) { $0[1] }
        t = replace(t, #"(?m)^[ \t]*\|?[ \t:|-]*-{3,}[ \t:|-]*\n?"#) { $0[0].contains("|") ? "" : $0[0] }
        t = replace(t, #"(?m)^[ \t]*\|(.*?)\|?[ \t]*$"#) {
            $0[1].split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: ", ")
        }
        t = replace(t, #"\b([\w.+-]+)@([\w-]+(?:\.[\w-]+)+)"#) { g in
            var name = g[1]
            for (sign, word) in [".": " dot ", "_": " underscore ", "-": " dash ", "+": " plus "] { name = name.replacingOccurrences(of: sign, with: word) }
            return name + " at " + g[2].replacingOccurrences(of: ".", with: " dot ")
        }
        // "~/Documents/Taxes": the folders by name.
        t = replace(t, #"(?:\$HOME|~|/Users/[\w.-]+)/([^\s“”"]*[^\s“”".,!?;:)/])/?"#) { $0[1].replacingOccurrences(of: "/", with: " slash ") }
        let end = #"(?=[.,!?;:)\]"']*(?:\s|$))"#
        t = replace(t, #"(?i)\b(?:https?://(?:www\.)?|www\.)([\w-]+(?:\.[\w-]+)*)(?::\d+)?(?:[/?#]\S*?)?"# + end) { $0[1].replacingOccurrences(of: ".", with: " dot ") }
        t = replace(t, #"\b((?:[\w-]+\.)+)(com|org|net|io|dev|edu|gov|tv|uk|de|fr|jp|kr|eu)\b(?:/\S*?)?"# + end) {
            ($0[1] + $0[2]).replacingOccurrences(of: ".", with: " dot ")
        }
        return t
    }

    /// "7 * 8 = 56": only with its "=", since "5 - 3" alone is more often a range.
    private static func sums(_ s: String) -> String {
        let number = #"\d[\d,]*(?:\.\d+)?"#
        return replace(s, "(?<![\\w.])[-−]?\(number)(?:\\s?[-−+*/×÷x]\\s?\(number))+\\s?=\\s?[-−]?\(number)") { g in
            var t = replace(g[0], #"(^|=\s?)[-−]"#) { $0[1] + "minus " }
            for (signs, word) in ["-−": "minus", "+": "plus", "*×x": "times", "/÷": "divided by", "=": "equals"] {
                t = replace(t, "\\s?[\(signs.contains("-") ? "−-" : signs)]\\s?(?=\\d|minus)") { _ in " \(word) " }
            }
            return t
        }
    }

    /// Phone numbers digit by digit, with a short rest between their groups.
    private static func phones(_ s: String) -> String {
        replace(s, #"(?<![\w.,/$€£-])(?:\+(\d{1,3})[\s.-]?(?:\((\d{1,4})\)[\s.-]?|(\d{1,4})[\s.-])|\((\d{2,4})\)[\s.-]?|(\d{3})[\s.-])(\d{3,4})[\s.-](\d{4})(?![\w-]|[.,]\d)"#) { g in
            (g[1].isEmpty ? "" : "plus \(digits(g[1])), ") + "\(digits(g[2] + g[3] + g[4] + g[5])), \(digits(g[6])), \(digits(g[7]))"
        }
    }

    /// 2026-12-22, 12/22/2026 and a screenshot's "at 3.45.12 PM", the way people write them.
    private static func numberDates(_ s: String) -> String {
        func said(_ y: String, _ m: String, _ d: String) -> String? {
            guard let mm = Int(m), let dd = Int(d), (1...12).contains(mm), (1...31).contains(dd) else { return nil }
            return "\(monthNames[mm - 1]) \(dd)" + (y.isEmpty ? "" : ", \(y.count == 2 ? "20" + y : y)")
        }
        var t = replace(s, #"(?<![\w/.-])((?:19|20)\d{2})([-/.])(\d{1,2})\2(\d{1,2})(?![\w/-]|\.\d)"#) { said($0[1], $0[3], $0[4]) ?? $0[0] }
        t = replace(t, #"(?<![\w/.-])(\d{1,2})([-/.])(\d{1,2})\2((?:19|20)?\d{2})(?![\w/-]|\.\d)"#) { g in
            if g[2] == ".", g[4].count == 2 { return g[0] }        // 1.2.13 is a version
            return said(g[4], g[1], g[3]) ?? said(g[4], g[3], g[1]) ?? g[0]
        }
        t = replace(t, #"(?i)\b(on|by|due|until|since|before|after|from|(?:Mon|Tues|Wednes|Thurs|Fri|Satur|Sun)day,?)\s(\d{1,2})/(\d{1,2})(?![\w/]|\.\d)"#) { g in
            g[1].lowercased() == "by" && ["1/2", "1/3", "2/3", "1/4", "3/4"].contains("\(g[2])/\(g[3])") ? g[0] : said("", g[2], g[3]).map { "\(g[1]) \($0)" } ?? g[0] }
        return replace(t, #"\b(\d{1,2})\.(\d{2})(?:\.\d{2})?(?=\s?[AaPp]\.?[Mm]\b)"#) { "\($0[1]):\($0[2])" }
    }

    /// "12:30-1:30 PM", "5–6pm", "$25-$40", "10-15%": to. A longer run of dashes is a code.
    private static func ranges(_ s: String) -> String {
        let t = replace(s, #"(?<![\w-])\d+(?:-\d+){2,}(?![\w-])"#) { $0[0].split(separator: "-").map { digits(String($0)) }.joined(separator: ", ") }
        return replace(t, #"(?<=\d|\d[KkMm%]|\d\s?[AaPp][Mm]|[AaPp]\.[Mm]\.)\s?[–-]\s?(?=[$€£]?\d|Q\d)"#) { _ in " to " }
    }

    private static func slashes(_ s: String) -> String {
        var t = replace(s, #"(?i)(?<=\d|\d[kmbx]|\dbn|dollars|euros|pounds)\s?/\s?(month|mo|year|yr|week|wk|day|night|hour|hr|minute|min|second|sec|person|user|seat|unit|item|kg|lb)\b(?:\.(?!\s+(?-i:[A-Z\d])|\s*$))?"#, per)
        t = replace(t, #"\b24/7\b"#) { _ in "twenty-four seven" }
        t = replace(t, #"(?i)\band/or\b"#) { _ in "and or" }
        t = replace(t, #"(?i)(?<![\w/])w/o\b"#) { _ in "without" }
        t = replace(t, #"(?i)(?<![\w/])w/(?=\s|\w)\s?"#) { _ in "with " }
        t = replace(t, #"(?i)\bkm/h\b"#) { _ in "kilometers per hour" }
        t = replace(t, #"(?i)\bm/s\b"#) { _ in "meters per second" }
        t = replace(t, #"(?<![\w/.,])(50/50|20/20|9/11)(?![\w/])"#) { $0[1].replacingOccurrences(of: "/", with: " ") }
        t = replace(t, #"\b((?:19|20)\d{2})/(\d{2})\b(?!/)"#) { "\($0[1]) to \($0[2])" }
        let parts = ["1/2": "one half", "1/3": "one third", "2/3": "two thirds", "1/4": "one quarter", "3/4": "three quarters"]
        t = replace(t, #"(?<![\w/.,])(?:(\d+)\s)?(1/2|1/3|2/3|1/4|3/4)(?![\w/]|\.\d)"#) { g in
            let part = parts[g[2]] ?? g[2]
            return g[1].isEmpty ? part : "\(g[1]) and \(g[2] == "1/2" ? "a half" : part)"
        }
        return replace(t, #"(?<![\w/.,])(\d{1,4}(?:\.\d+)?)/(\d{1,4})(?![\w/]|\.\d)"#) { "\($0[1]) out of \($0[2])" }
    }

    /// The code from a text message, a PIN, 911: one digit at a time.
    private static func codes(_ s: String) -> String {
        let t = replace(s, #"(?i)\b((?:code|pin|passcode|password|zip|extension|ext\.?|dial|ending in|(?:order|ticket|account|tracking|confirmation|flight) number)(?:\s(?:is|number|code|in))*:?\s)(\d{3,})(?![\d,]|\.\d|\s?%)"#) { $0[1] + digits($0[2]) }
        return replace(t, #"(?i)\b((?:order|ticket|case|invoice|booking) )#(\d{4,})\b|\b((?:call|calling|phone|text) )(911|112|999)\b(?![.,]\d)"#) { g in
            g[1].isEmpty ? g[3] + digits(g[4]) : g[1] + "number " + digits(g[2])
        }
    }

    /// "the 1990s", "in the 70s".
    private static func decades(_ s: String) -> String {
        replace(s, #"(?:\b((?:18|19|20)\d)0|(?<=\b[Tt]he |\b[Mm]id |\b[Mm]id-|\b[Ee]arly |\b[Ll]ate |\b[Hh]er |\b[Hh]is |\b[Mm]y |\b[Yy]our |\b[Tt]heir |\b[Ll]ow |\b[Hh]igh |\b[Uu]pper )(\d)0)['’]?s\b"#) { g in
            let ten = (g[1].last.map(String.init) ?? g[2]), names = ["1": "tens", "2": "twenties", "3": "thirties", "4": "forties", "5": "fifties", "6": "sixties", "7": "seventies", "8": "eighties", "9": "nineties"]
            guard let name = names[ten] else { return g[1] == "200" ? "two thousands" : g[1].isEmpty ? g[0] : "\(spell(Int(g[1].dropLast()) ?? 0)) hundreds" }
            return g[1].isEmpty ? name : "\(spell(Int(g[1].dropLast()) ?? 0)) \(name)"
        }
    }

    /// Units and lengths of time behind a number: "16GB", "2h 46m", "3x", "20°C".
    private static func units(_ s: String) -> String {
        func many(_ n: String, _ unit: String) -> String { "\(n) \(unit)\(n == "1" ? "" : "s")" }
        var t = replace(s, #"\b(\d+)\s?h(?:rs?)?\s?(\d+)\s?m(?:ins?)?\b(?:\s?(\d+)\s?s(?:ecs?)?\b)?"#) {
            [many($0[1], "hour"), many($0[2], "minute")].joined(separator: " ") + ($0[3].isEmpty ? "" : " " + many($0[3], "second"))
        }
        t = replace(t, #"\b(\d+)\s?m(?:ins?)?\s?(\d+)\s?s(?:ecs?)?\b"#) { many($0[1], "minute") + " " + many($0[2], "second") }
        let names = ["h": "hour", "hr": "hour", "hrs": "hour", "min": "minute", "mins": "minute", "s": "second", "sec": "second", "secs": "second", "ms": "millisecond",
                     "KB": "kilobyte", "MB": "megabyte", "GB": "gigabyte", "TB": "terabyte", "GHz": "gigahertz", "MHz": "megahertz",
                     "mm": "millimeter", "cm": "centimeter", "km": "kilometer", "kg": "kilogram", "lb": "pound", "lbs": "pound", "oz": "ounce",
                     "tsp": "teaspoon", "tbsp": "tablespoon"]
        t = replace(t, #"(?<![\w.])(\d[\d,]*(?:\.\d+)?(?=\s?[A-Za-z])|half(?= )|thirds?(?= )|quarters?(?= ))\s?(hrs?|h|mins?|secs?|s|ms|KB|MB|GB|TB|GHz|MHz|mm|cm|km|kg|lbs?|oz|tsp|tbsp)\b(?![/'’])"#) { g in
            guard let name = names[g[2]] else { return g[0] }
            guard g[1].first?.isNumber == true else { return "\(g[1]) \(name)" }
            return name.hasSuffix("hertz") ? "\(g[1]) \(name)" : many(g[1], name)
        }
        t = replace(t, #"(?<=\d) m\b(?!\s?\d)"#) { _ in " meters" }
        t = replace(t, #"(?<=\d)\s?mph\b"#) { _ in " miles per hour" }
        t = replace(t, #"(?<=\d)\s?°(?:\s?([CF])\b)?"#) { " degrees" + ($0[1] == "C" ? " Celsius" : $0[1] == "F" ? " Fahrenheit" : "") }
        t = replace(t, #"(?<=\d)\s?x(?=\s|[.,!?]|$)"#) { _ in " times" }
        t = replace(t, #"(?<=\d)\+(?!\d)|(?<=\S)\s\+(?=\s)"#) { _ in " plus" }
        t = replace(t, #"(?<!\w)#(?=\d)"#) { _ in "number " }
        t = replace(t, #"(?<!\w)[~≈](?=\d)"#) { _ in "about " }
        return replace(t, #"\bNo\.\s?(?=\d)"#) { _ in "number " }
    }

    // MARK: Signs and numbers

    /// "$1,600/month" was read as "slash month".
    private static func per(_ g: [String]) -> String {
        let long = ["mo": "month", "yr": "year", "wk": "week", "hr": "hour", "min": "minute", "sec": "second", "kg": "kilo", "lb": "pound"]
        return " per " + (long[g[1].lowercased()] ?? g[1].lowercased())
    }

    /// Signs the voice stumbles on: dashes end the sentence, brackets become commas, list marks,
    /// quotes and Markdown stars go. Every line of a list is a sentence of its own.
    private static func plainMarks(_ s: String) -> String {
        // Hidden direction marks (web pages put them round shortcuts), a shortcut in brackets, key signs.
        var t = s.replacingOccurrences(of: #"[\u200E\u200F\u202A-\u202E\u2066-\u2069]"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\s*\([⌘⌥⌃⇧]+[^()]{0,12}\)"#, with: "", options: .regularExpression)
        for (sign, name) in ["⌘": "Command ", "⌥": "Option ", "⌃": "Control ", "⇧": "Shift "] { t = t.replacingOccurrences(of: sign, with: name) }
        t = replace(t, #"(?<![\w./@:-])([\w-]+(?:\.[\w-]+)*)\.([A-Za-z][A-Za-z0-9]{1,4})(?![\w/@:-]|\.\w)"#, fileName)
        t = replace(t, #"(?m)^[ \t]*[-*•][ \t]+"#) { _ in "" }
        // "42. That's 6 times 7." is an answer: a number that starts the reply stays, unless more numbered lines follow.
        let numbered = #"(?m)^[ \t]*\d{1,2}[.)][ \t]+"#
        if let re = try? NSRegularExpression(pattern: numbered), re.numberOfMatches(in: t, range: NSRange(location: 0, length: (t as NSString).length)) > 1 {
            t = replace(t, numbered) { _ in "" }
        } else {
            t = replace(t, #"(?<=\n)[ \t]*\d{1,2}[.)][ \t]+"#) { _ in "" }
        }
        t = replace(t, #"([^\s])[ \t]*\n\s*(\S)"#) { $0[1] + (".!?:;,".contains($0[1]) ? " " : ". ") + $0[2].uppercased() }
        t = t.replacingOccurrences(of: "\n", with: " ")
        t = t.replacingOccurrences(of: #"[*`“”"]+|(?<!\w)_+|_+(?!\w)"#, with: "", options: .regularExpression).replacingOccurrences(of: "_", with: " ")
        t = replace(t, #"(?<!\d)\s+[—–]\s+(\S)|\s+—\s+(\S)"#) { ". " + ($0[1] + $0[2]).uppercased() }
        t = t.replacingOccurrences(of: "—", with: ", ")
        t = replace(t, #"(?<=[^\W\d])\s+[-–]\s+(?=[^\W\d])"#) { _ in ", " }
        t = t.replacingOccurrences(of: #"([.!?])\s*\)"#, with: "$1", options: .regularExpression)
        t = t.replacingOccurrences(of: #"([.!?]\s+|^)\(\s*"#, with: "$1", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\s*\(\s*"#, with: ", ", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\s*\)"#, with: ",", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\s&\s"#, with: " and ", options: .regularExpression)
        t = replace(t, #"(\d)\s?[×x]\s?(\d)"#) { "\($0[1]) by \($0[2])" }
        return t
    }

    /// "phone.pdf" was read as "phone bitf": the name, then its ending in capitals, as in "PDF files".
    /// Only endings the Mac knows as a kind of file, so web addresses stay whole.
    private static func fileName(_ g: [String]) -> String {
        guard g[2].lowercased() != "com", isFileEnding(g[2].lowercased()) else { return g[0] }
        let name = g[1].replacingOccurrences(of: #"_|(?<!\d)\.|\.(?!\d)"#, with: " ", options: .regularExpression)
        return "\(name) \(g[2].uppercased())"
    }

    private static func isFileEnding(_ e: String) -> Bool {
        if #available(macOS 11.0, *) { return UTType(filenameExtension: e).map { !$0.isDynamic } ?? false }
        return ["pdf", "txt", "rtf", "doc", "docx", "xls", "xlsx", "csv", "ppt", "pptx", "pages", "numbers", "key", "md", "html",
                "png", "jpg", "jpeg", "heic", "gif", "svg", "mov", "mp4", "mp3", "wav", "m4a", "zip", "dmg", "app", "json"].contains(e)
    }

    private static func money(_ g: [String]) -> String {
        let unit = ["$": ("dollar", "cent"), "€": ("euro", "cent"), "£": ("pound", "penny")][g[2]] ?? ("dollar", "cent")
        let land = ["US": "US ", "C": "Canadian ", "CA": "Canadian ", "A": "Australian ", "AU": "Australian "][g[1]] ?? ""
        let whole = Int(g[3].replacingOccurrences(of: ",", with: "")) ?? 0
        let scales = ["k": "thousand", "m": "million", "b": "billion", "mn": "million", "bn": "billion", "tn": "trillion"]
        if !g[5].isEmpty || g[4].count > 2 {
            let scale = g[5].isEmpty ? "" : (scales[g[5].lowercased()] ?? g[5].lowercased()) + " "
            return words(g[3] + (g[4].isEmpty ? "" : "." + g[4])) + " \(scale)\(land)\(unit.0)s"
        }
        let cents = Int(g[4].count == 1 ? g[4] + "0" : g[4]) ?? 0
        let main = "\(spell(whole)) \(land)\(unit.0)\(whole == 1 ? "" : "s")"
        guard cents > 0 else { return main }
        let small = cents == 1 ? unit.1 : (unit.1 == "penny" ? "pence" : "cents")
        return whole == 0 ? "\(spell(cents)) \(small)" : "\(main) and \(spell(cents)) \(small)"
    }

    private static let monthNames = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"]
    private static func date(_ g: [String]) -> String {
        guard let d = Int(g[2]), (1...31).contains(d) else { return g[0] }
        func on(_ y: String) -> String { y.isEmpty ? "" : ", \(year(Int(y) ?? 0))" }
        let first = "\(monthNames.first { $0.hasPrefix(g[1].prefix(3)) } ?? g[1]) \(ordinal(d))" + on(g[3])
        guard !g[4].isEmpty else { return first }
        guard let to = Int(g[5]), (1...31).contains(to) else { return first + g[0].suffix(from: g[0].range(of: " to ")!.lowerBound) }
        return first + " to \(ordinal(to))" + on(g[6])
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
    private static func words(_ number: String) -> String {
        let parts = number.replacingOccurrences(of: ",", with: "").split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        let whole = parts[0]
        let byDigit = (whole.count > 1 && whole.hasPrefix("0")) || (whole.count >= 7 && !number.contains(","))
        let out = byDigit ? digits(whole) : spell(Int(whole) ?? 0)
        return parts.count > 1 && !parts[1].isEmpty ? out + " point " + digits(parts[1]) : out
    }

    private static func digits(_ s: String) -> String { s.compactMap { Int(String($0)) }.map(spell).joined(separator: " ") }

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

    /// Latin letters, and words only English has ("The café opens at 9:30") or the Mac's own language check.
    static func looksEnglish(_ s: String) -> Bool {
        let letters = s.unicodeScalars.filter { $0.properties.isAlphabetic }
        guard !letters.isEmpty else { return true }
        guard Double(letters.filter { $0.isASCII }.count) / Double(letters.count) > 0.85 else { return false }
        let w = s.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "'" && $0 != "’" }).map(String.init)
        let english: Set<String> = ["the", "is", "are", "you", "your", "and", "with", "of", "it's", "i'll", "i've", "i'm", "that", "this", "from", "have", "moved", "files"]
        if w.contains(where: english.contains) { return true }
        // Other languages have one of these too, but hardly two different ones ("I set a timer for 30s").
        let common: Set<String> = ["file", "i", "a", "to", "on", "in", "at", "for", "it", "was", "will", "be", "has", "can", "not", "no", "now", "done", "set", "timer", "open", "opened", "my", "we", "he", "she", "they", "what", "there", "up", "by", "here", "see", "all", "left", "new", "today", "tomorrow", "minutes", "hours", "about"]
        if Set(w).intersection(common).count > 1 { return true }
        guard w.count >= 3 else { return true }
        let r = NLLanguageRecognizer()
        r.processString(s)
        let likely = r.languageHypotheses(withMaximum: 3)
        return (likely[.english] ?? 0) > 0.2 || (likely.values.max() ?? 0) < 0.6      // a list of names is no language
    }

    /// Replaces each match with what `make` returns for its groups ("" for a group that didn't match). A number
    /// written out keeps a space to the letters beside it ("16GB"), and a capital where it starts a sentence.
    private static func replace(_ s: String, _ pattern: String, _ make: ([String]) -> String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else { assertionFailure(pattern); return s }
        let ns = s as NSString
        var out = "", at = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: at, length: m.range.location - at))
            let groups = (0..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? "" : ns.substring(with: m.range(at: $0)) }
            var made = make(groups)
            at = m.range.location + m.range.length
            if let was = groups[0].first, was.isNumber || "$€£-−".contains(was), let first = made.first, first.isLetter {
                if let last = out.last, last.isLetter { out += " " }
                if out.isEmpty || out.range(of: #"[.!?]["')\]]*\s+$"#, options: .regularExpression) != nil { made = first.uppercased() + made.dropFirst() }
                if at < ns.length, made.last?.isLetter == true, let next = ns.substring(from: at).first, next.isLetter { made += " " }
            }
            out += made
        }
        return out + ns.substring(from: at)
    }
}
