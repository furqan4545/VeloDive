// An email opened already filled in: one step instead of a turn each for To, Subject and the text (23 Dec 2026:
// writing one took six turns). The model writes plain words into the link; making a link out of them is done here.
// Nothing is sent by opening one: the Send button is, and that asks (Safety).

import Foundation

enum EmailLink {
    /// Longer links are refused by mail pages and by some mail apps.
    static let longest = 7500

    struct Draft: Equatable { var to: [String] = [], cc: [String] = [], bcc: [String] = [], subject = "", body = "", page: String? = nil }

    /// What `open https://mail.google.com/mail/?view=cm&to=…&su=…&body=…` or `open mailto:…?subject=…&body=…` holds;
    /// nil for any other target, and for a link with nothing filled in.
    static func read(_ target: String) -> Draft? {
        var t = target.trimmingCharacters(in: .whitespacesAndNewlines)
        for (a, z) in [("\"", "\""), ("“", "”"), ("`", "`"), ("'", "'"), ("<", ">")] where t.count > 1 && t.hasPrefix(a) && t.hasSuffix(z) { t = String(t.dropFirst().dropLast()) }
        var d = Draft(), query: Substring
        if t.lowercased().hasPrefix("mailto:") {
            let rest = t.dropFirst(7), end = rest.firstIndex(of: "?") ?? rest.endIndex
            d.to = addresses(plain(rest[..<end]))
            query = end == rest.endIndex ? "" : rest[rest.index(after: end)...]
        } else if let r = t.range(of: #"^https://mail\.google\.com/mail/(?:u/\d+/)?\?"#, options: [.regularExpression, .caseInsensitive]),
                  t.range(of: #"[?&]view=cm(?:&|$)"#, options: [.regularExpression, .caseInsensitive]) != nil {
            d.page = String(t[r])
            query = t[r.upperBound...]
        } else { return nil }
        // Split only at the names a mail link knows: a text may hold & and = itself ("R&D", "2+2=4").
        let q = String(query), ns = q as NSString
        guard let names = try? NSRegularExpression(pattern: #"(?:^|&)(view|fs|tf|to|cc|bcc|su|subject|body)="#, options: .caseInsensitive) else { return nil }
        let found = names.matches(in: q, range: NSRange(location: 0, length: ns.length))
        for (i, m) in found.enumerated() {
            let from = m.range.location + m.range.length
            let raw = ns.substring(with: NSRange(location: from, length: (i + 1 < found.count ? found[i + 1].range.location : ns.length) - from))
            switch ns.substring(with: m.range(at: 1)).lowercased() {
            case "to": d.to += addresses(plain(raw[...]))
            case "cc": d.cc += addresses(plain(raw[...]))
            case "bcc": d.bcc += addresses(plain(raw[...]))
            case "su", "subject": d.subject = words(raw).replacingOccurrences(of: "\n", with: " ")
            case "body": d.body = words(raw)
            default: break
            }
        }
        let asked = found.contains { !["view", "fs", "tf"].contains(ns.substring(with: $0.range(at: 1)).lowercased()) }
        return asked || !d.to.isEmpty ? d : nil
    }

    /// The link that opens it.
    static func link(_ d: Draft) -> String {
        var q: [String] = []
        func add(_ name: String, _ v: String) { if !v.isEmpty { q.append(name + "=" + encoded(v, line: d.page == nil ? "%0D%0A" : "%0A")) } }
        if let page = d.page {
            add("to", d.to.joined(separator: ",")); add("cc", d.cc.joined(separator: ",")); add("bcc", d.bcc.joined(separator: ","))
            add("su", d.subject); add("body", d.body)
            return page + (["view=cm", "fs=1"] + q).joined(separator: "&")
        }
        add("cc", d.cc.joined(separator: ",")); add("bcc", d.bcc.joined(separator: ","))
        add("subject", d.subject); add("body", d.body)
        return "mailto:" + encoded(d.to.joined(separator: ","), line: "") + (q.isEmpty ? "" : "?" + q.joined(separator: "&"))
    }

    /// The same in plain words, as the model writes it: the link's own signs are many times as long to read.
    static func inWords(_ target: String) -> String? {
        guard let d = read(target) else { return nil }
        func line(_ s: String) -> String { s.replacingOccurrences(of: "\n", with: "\\n") }
        let fields = [("to", d.to.joined(separator: ",")), ("cc", d.cc.joined(separator: ",")), ("bcc", d.bcc.joined(separator: ",")),
                      (d.page == nil ? "subject" : "su", d.subject), ("body", line(d.body))].filter { !$0.1.isEmpty }.map { $0.0 + "=" + $0.1 }
        return (d.page.map { $0 + "view=cm&" } ?? "mailto:?") + fields.joined(separator: "&")
    }

    /// Everyone it would go to.
    static func recipients(_ target: String) -> [String] { read(target).map { $0.to + $0.cc + $0.bcc } ?? [] }

    /// Only whole addresses: a name there ("to=Sam") would become a wrong one.
    private static func addresses(_ s: String) -> [String] {
        s.split { ",; <>\n".contains($0) }.map(String.init).filter { $0.range(of: #"^[^@\s]+@[^@\s]+\.[^@\s.]+$"#, options: .regularExpression) != nil }
    }

    /// Models write a link's words plain, or already encoded: both mean the same.
    private static func plain(_ s: Substring) -> String { s.contains("%") ? String(s).removingPercentEncoding ?? String(s) : String(s) }

    private static func words(_ raw: String) -> String {
        let spaced = !raw.contains(" ") && raw.contains("+") ? raw.replacingOccurrences(of: "+", with: " ") : raw
        return plain(spaced[...]).replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func encoded(_ s: String, line: String) -> String {
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~@,")
        return s.components(separatedBy: "\n").map { $0.addingPercentEncoding(withAllowedCharacters: safe) ?? "" }.joined(separator: line)
    }
}
