// What of a reply is said out loud (23 Dec 2026, the user: "speech response should be short, actionable, not reading
// file names, unless I ask it to read"). The screen always shows the whole reply. A short plain one is said as it
// is. For a long one, a list, or one with file names in it, the AI writes the line that is said (VeloDiveBrain,
// Aloud.swift); `lead` is what is said when there is no AI or it takes too long.
//
// Text only, so velodive-cli can check it (velodive-cli aloud).

import Foundation

public enum SpokenReply {
    /// The longest reply that is said as it is written.
    public static let short = 200

    /// Short, no list, and no file names or paths.
    public static func isPlain(_ text: String) -> Bool {
        let lines = text.split(whereSeparator: { $0.isNewline }).filter { !$0.allSatisfy(\.isWhitespace) }
        return text.count <= short && lines.count <= 2 && !names(in: text)
    }

    /// "“Notes from May.pdf”", "report.pdf", "~/Documents/Taxes", "/Users/ann/report".
    private static let path = #"(?<![\w:/.])(?:~|/(?:Users|Volumes|Applications|Library|System|private|tmp|var|opt|usr))/[^\s“”"'`,;]*[^\s“”"'`,;.!?:)]"#
    private static let quoted = #"[“"'‘`]([^“”"'‘’`\n]{1,200}\.([A-Za-z0-9]{1,8}))[”"'’`]"#
    private static let bare = #"(?<![\w@/.])[\w-][\w.-]*\.([A-Za-z0-9]{1,8})\b(?![/@])"#

    public static func names(in text: String) -> Bool { nameless(text) != text }

    /// The same with "the PDF", "the file" or "the folder" where a name or a path stood.
    public static func nameless(_ text: String) -> String {
        var t = replace(text, quoted) { g in word(g[2]).map { "the " + $0 } }
        t = replace(t, #"[“"'‘`]?"# + path + #"[”"'’`]?"#) { g in
            let last = g[0].trimmingCharacters(in: CharacterSet(charactersIn: "“”\"'‘’`"))
            return "the " + (word((last as NSString).pathExtension) ?? "folder")
        }
        t = replace(t, bare) { g in word(g[1]).map { "the " + $0 } }
        return t.replacingOccurrences(of: #"\b([Tt]he|[Aa]n?|[Yy]our|[Mm]y|[Tt]his|[Tt]hat) the (?=PDF|file|folder|picture|document|sheet)"#, with: "$1 ", options: .regularExpression)
    }

    /// Endings that are files; "example.com" and "Node.js" are said.
    private static func word(_ ending: String) -> String? {
        switch FileKind.of(ending: ending.lowercased()) {
        case .pdf: return "PDF"
        case .image: return "picture"
        case .document: return "document"
        case .spreadsheet: return "sheet"
        case .presentation, .video, .audio, .archive: return "file"
        case .code: return ["py", "swift", "json", "sql", "html", "css", "sh", "yml", "yaml", "xml"].contains(ending.lowercased()) ? "file" : nil
        default: return nil
        }
    }

    /// The first sentence or two, before any list, without file names. Never empty.
    public static func lead(_ text: String) -> String {
        var said: [String] = []
        for raw in text.split(whereSeparator: { $0.isNewline }) {
            let l = raw.trimmingCharacters(in: .whitespaces)
            if l.isEmpty { continue }
            if l.range(of: #"^(?:[-•*–]|\d{1,3}[.)])\s"#, options: .regularExpression) != nil { break }
            said.append(l)
            if said.joined(separator: " ").count > short { break }
        }
        var t = nameless(said.joined(separator: " "))
        if t.count > short {
            var kept = ""
            t.enumerateSubstrings(in: t.startIndex..., options: .bySentences) { s, _, _, stop in
                guard let s = s, kept.isEmpty || kept.count + s.count <= short else { stop = true; return }
                kept += s
            }
            t = kept
        }
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasSuffix(":") { t = t.dropLast() + "." }
        return t.isEmpty || t.count > short * 2 ? "Here's what I found." : t.prefix(1).uppercased() + t.dropFirst()
    }

    private static func replace(_ s: String, _ pattern: String, _ with: ([String]) -> String?) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return s }
        let ns = s as NSString
        var out = "", at = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            let groups = (0..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? "" : ns.substring(with: m.range(at: $0)) }
            out += ns.substring(with: NSRange(location: at, length: m.range.location - at)) + (with(groups) ?? groups[0])
            at = m.range.location + m.range.length
        }
        return out + ns.substring(from: at)
    }
}
