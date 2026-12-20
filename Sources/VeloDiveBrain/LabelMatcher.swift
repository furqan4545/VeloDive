// Resolves "click Send" against the accessibility snapshot: fuzzy title match, buttons and
// links preferred, and only a single strong match counts. Anything less goes to the planner.

import Foundation
import VeloDiveShared

enum LabelMatcher {
    static let strongScore = 0.8
    static let margin = 0.12

    struct Match {
        let element: UIElement
        /// The label said is the element's whole label ("send" = "Send"), not a part of it
        /// ("account" in "Delete Account") or a near miss ("preset" for "Reset").
        let exact: Bool
    }

    /// The one element the label clearly means, or nil (no match, or two equally good ones).
    static func find(_ label: String, in snapshot: ScreenSnapshot) -> UIElement? {
        return match(label, in: snapshot)?.element
    }

    static func match(_ label: String, in snapshot: ScreenSnapshot) -> Match? {
        let want = normalize(label)
        guard !want.isEmpty else { return nil }
        var scored: [(UIElement, Double)] = []
        for e in snapshot.elements where e.enabled {
            let s = score(want, e)
            if s > 0 { scored.append((e, s)) }
        }
        scored.sort { $0.1 > $1.1 }
        guard let best = scored.first, best.1 >= strongScore else { return nil }
        if scored.count > 1 && scored[1].1 > best.1 - margin { return nil }   // ambiguous
        return Match(element: best.0, exact: matchText(of: best.0) == want)
    }

    /// The normalized text a label is matched against: the title, or a pressable's value.
    static func matchText(of e: UIElement) -> String {
        let title = normalize(e.title)
        if title.isEmpty, let v = e.value, isPressable(e.role) { return normalize(v) }
        return title
    }

    static func score(_ want: String, _ e: UIElement) -> Double {
        let title = matchText(of: e)
        guard !title.isEmpty else { return 0 }
        var s: Double
        if title == want {
            s = 1.0
        } else if title.hasPrefix(want + " ") || title.hasSuffix(" " + want) {
            s = 0.85
        } else {
            let tw = Set(title.split(separator: " ").map(String.init))
            let ww = want.split(separator: " ").map(String.init)
            if !ww.isEmpty && ww.allSatisfy({ tw.contains($0) }) {
                s = 0.6 + 0.3 * Double(ww.count) / Double(max(tw.count, 1))
            } else if want.count >= 5 && title.count >= 5 && editDistance(want, title, limit: 1) <= 1 {
                s = 0.8    // one-letter speech-to-text slip ("setings")
            } else {
                return 0
            }
        }
        if isPressable(e.role) { s += 0.1 }
        else if e.role.lowercased().contains("text") && !e.role.lowercased().contains("field") { s -= 0.2 }
        return s
    }

    static func isPressable(_ role: String) -> Bool {
        let r = role.lowercased()
        return ["button", "link", "menuitem", "checkbox", "radio", "tab", "popup", "disclosure", "switch",
                "toggle", "cell", "row", "menubaritem"].contains { r.contains($0) }
    }

    /// Lowercase words, punctuation removed, "the" dropped, ellipses gone.
    static func normalize(_ s: String) -> String {
        let mapped = s.lowercased().map { c -> Character in (c.isLetter || c.isNumber) ? c : " " }
        var words = String(mapped).split(separator: " ").map(String.init)
        if words.first == "the" && words.count > 1 { words.removeFirst() }
        return words.joined(separator: " ")
    }

    /// Levenshtein distance, stopping early once it passes `limit`.
    static func editDistance(_ a: String, _ b: String, limit: Int) -> Int {
        let x = Array(a), y = Array(b)
        if abs(x.count - y.count) > limit { return limit + 1 }
        var prev = Array(0...y.count)
        for i in 1...max(x.count, 1) where !x.isEmpty {
            var cur = [i] + Array(repeating: 0, count: y.count)
            var rowMin = cur[0]
            for j in 1...max(y.count, 1) where !y.isEmpty {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
                rowMin = min(rowMin, cur[j])
            }
            if rowMin > limit { return limit + 1 }
            prev = cur
        }
        return prev[y.count]
    }
}
