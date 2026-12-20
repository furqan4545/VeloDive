// Putting text into a field through Accessibility, verified by reading it back.
//
// Three outcomes, so an unclear write is never retried (retrying is how Freefall could
// type the same text two or three times): done (seen in the field), ambiguous (the
// write was accepted, or sent to an app too busy to answer, but not seen in time: report
// it, do not type again), notPossible (nothing was written: safe to fall back to keys).
//
// A write that times out (kAXErrorCannotComplete after our 0.25 s messaging timeout) is
// NOT "nothing written": the message is already queued in the app and is applied when
// its main thread catches up (Xcode indexing, Mail syncing, an Electron app that just
// built its tree). Typing the text again with keys would put it in twice.
//
// Inserted text (and typed keys) is read back where it went: before writing, the caret and
// the field's length (AXSelectedTextRange + AXNumberOfCharacters, one IPC); after, the field
// must have grown by the text's length and hold it at the caret (AXStringForRange over just
// that part). So text typed at the END of a long field is checked there, and a long document
// is never copied whole on every look. When the field can't answer that way, or the app
// changed the text on the way in (line endings, curly quotes), the value is read and the
// text looked for around the caret. Nothing typed or read is ever logged.

import ApplicationServices
import Foundation
import VeloDiveShared

enum TextEntry {
    enum Outcome: Equatable {
        case done(verified: Bool)     // verified false only for password fields (never read back)
        case ambiguous
        case ignored                  // the write was accepted, but the field reads exactly as before: nothing written
        case notPossible
    }

    /// Single-line inputs get their whole value replaced; text areas get an insert at the caret.
    static let singleLineRoles: Set<String> = ["AXTextField", "AXSearchField", "AXComboBox", "AXSecureTextField",
                                               "AXDateField", "AXTimeField"]

    /// Writes `text` into `field`. `replace`: make the field's value exactly `text`.
    /// Empty `text` clears the field ("type #N" with no text).
    static func enter(_ text: String, into field: AXUIElement, replace: Bool, secure: Bool,
                      settle: TimeInterval = 0.3) -> Outcome {
        guard !text.isEmpty else { return clear(field, secure: secure, settle: settle) }
        let exact: (String) -> Bool = { norm($0) == norm(text) }

        if replace {
            let before = secure ? "" : (AX.string(field, kAXValueAttribute) ?? "")
            if AX.isSettable(field, kAXValueAttribute) {
                return afterWrite(AX.set(field, kAXValueAttribute, text as CFString), field, secure: secure, settle: settle,
                                  before: secure ? nil : before, exact)
            }
            // No settable value: select everything, then replace the selection.
            if !secure, let range = selectAll(field, length: (before as NSString).length) {
                guard range == .success else { return .notPossible }
                return afterWrite(AX.set(field, kAXSelectedTextAttribute, text as CFString), field, secure: false, settle: settle,
                                  before: before, exact)
            }
            return .notPossible
        }

        // Insert at the caret, like typing.
        if AX.isSettable(field, kAXSelectedTextAttribute) {
            if secure {
                // Never read back: a password field's value is not read at all.
                return afterWrite(AX.set(field, kAXSelectedTextAttribute, text as CFString), field, secure: true, settle: settle,
                                  before: nil) { _ in false }
            }
            let m = mark(field)
            // No caret known, or a selection the text replaces: the whole value is the reference too.
            let before = (m == nil || (m?.selected ?? 0) > 0) ? (AX.string(field, kAXValueAttribute) ?? "") : nil
            return afterInsert(AX.set(field, kAXSelectedTextAttribute, text as CFString), text, field,
                               mark: m, before: before, settle: settle)
        }
        if !secure, AX.isSettable(field, kAXValueAttribute) {
            let before = AX.string(field, kAXValueAttribute) ?? ""
            // Empty Chromium/Electron editors report "\n" as their empty value: do not keep it.
            let base = (before == "\n" || before == "\r\n") ? "" : before
            let added: (String) -> Bool = { inserted(text, before: before, after: $0) }
            return afterWrite(AX.set(field, kAXValueAttribute, (base + text) as CFString), field, secure: false, settle: settle,
                              before: before, added)
        }
        return .notPossible
    }

    /// The outcome of an insert at the caret (AXSelectedText), read back at the caret.
    private static func afterInsert(_ err: AXError, _ text: String, _ field: AXUIElement, mark: Mark?, before: String?,
                                    settle: TimeInterval) -> Outcome {
        switch err {
        case .success:
            if confirmInsert(text, into: field, mark: mark, before: before, settle: settle) { return .done(verified: true) }
            // Accepted, but the field is exactly as before: the app dropped the write
            // (Chromium editors do this with AXSelectedText). Nothing is pending.
            if unchanged(field, mark: mark, before: before) { return .ignored }
            return .ambiguous
        case .cannotComplete:
            // Queued in a busy app: it will most likely land. Give it a little longer,
            // and never report it as "nothing written".
            Log.info("AX text write timed out; treating it as sent (no key fallback)", "control")
            return confirmInsert(text, into: field, mark: mark, before: before, settle: max(settle, 0.6)) ? .done(verified: true) : .ambiguous
        default:
            return .notPossible
        }
    }

    /// Makes the field empty. Done (verified) only after reading back an empty value.
    static func clear(_ field: AXUIElement, secure: Bool, settle: TimeInterval = 0.3) -> Outcome {
        let empty: (String) -> Bool = { norm($0).isEmpty }
        let before = secure ? nil : AX.string(field, kAXValueAttribute)
        if let b = before, empty(b) { return .done(verified: true) }      // already empty: nothing to write
        if AX.isSettable(field, kAXValueAttribute) {
            return afterWrite(AX.set(field, kAXValueAttribute, "" as CFString), field, secure: secure, settle: settle,
                              before: before, empty)
        }
        if let b = before, let range = selectAll(field, length: (b as NSString).length) {
            guard range == .success else { return .notPossible }
            return afterWrite(AX.set(field, kAXSelectedTextAttribute, "" as CFString), field, secure: false, settle: settle,
                              before: b, empty)
        }
        return .notPossible
    }

    /// Selects the whole text (nil when the field has no settable selection).
    private static func selectAll(_ field: AXUIElement, length: Int) -> AXError? {
        guard AX.isSettable(field, kAXSelectedTextAttribute), AX.isSettable(field, kAXSelectedTextRangeAttribute) else { return nil }
        var r = CFRange(location: 0, length: length)
        guard let range = AXValueCreate(.cfRange, &r) else { return nil }
        return AX.set(field, kAXSelectedTextRangeAttribute, range)
    }

    /// The outcome of the one AX write that carries the text.
    private static func afterWrite(_ err: AXError, _ field: AXUIElement, secure: Bool, settle: TimeInterval,
                                   before: String?, _ accept: (String) -> Bool) -> Outcome {
        switch err {
        case .success:
            if secure { return .done(verified: false) }
            if poll(field, settle, accept) { return .done(verified: true) }
            // Accepted, but the field reads exactly as before: the app dropped the write
            // (Chromium editors do this with AXSelectedText). Nothing is pending.
            if let b = before, let now = AX.string(field, kAXValueAttribute), norm(now) == norm(b) { return .ignored }
            return .ambiguous
        case .cannotComplete:
            // Queued in a busy app: it will most likely land. Give it a little longer,
            // and never report it as "nothing written".
            Log.info("AX text write timed out; treating it as sent (no key fallback)", "control")
            if secure { return .ambiguous }
            return poll(field, max(settle, 0.6), accept) ? .done(verified: true) : .ambiguous
        default:
            return .notPossible
        }
    }

    /// Reads the value every 10 ms until `accept` passes or `settle` runs out (Chromium
    /// and Electron apply AX writes late, so poll rather than sleep blindly).
    static func poll(_ field: AXUIElement, _ settle: TimeInterval, _ accept: (String) -> Bool) -> Bool {
        let end = Date().addingTimeInterval(settle)
        repeat {
            if let v = AX.string(field, kAXValueAttribute), accept(v) { return true }
            usleep(10_000)
        } while Date() < end
        return false
    }

    // MARK: Read-back at the insertion point

    /// Where an insert goes, read just before it: the selection it replaces (its start is the
    /// caret) and the field's length, in UTF-16 units as accessibility counts them.
    struct Mark: Equatable {
        let location: Int
        let selected: Int
        let count: Int
    }

    /// One IPC (AXSelectedTextRange + AXNumberOfCharacters). nil when the field can't tell.
    static func mark(_ field: AXUIElement) -> Mark? {
        guard let v = AX.batch(field, [kAXSelectedTextRangeAttribute, kAXNumberOfCharactersAttribute]).values,
              let r = AX.range(v[0]), let n = (v[1] as? NSNumber)?.intValue,
              r.location >= 0, r.length >= 0, r.location + r.length <= n else { return nil }
        return Mark(location: r.location, selected: r.length, count: n)
    }

    /// The field's text in a range (AXStringForRange): only that part is copied, never the
    /// whole value of a long document. nil when the field can't say.
    static func text(_ field: AXUIElement, location: Int, length: Int) -> String? {
        guard location >= 0, length > 0 else { return nil }
        var r = CFRange(location: location, length: length)
        guard let range = AXValueCreate(.cfRange, &r) else { return nil }
        return AX.stringValue(AX.parameterized(field, kAXStringForRangeParameterizedAttribute, range))
    }

    enum Landing: Equatable {
        case yes        // the field grew by the text and holds it at the caret
        case notYet     // nothing (or only part of it) has arrived yet
        case unknown    // can't tell this way: read the value instead
    }

    /// Has `text` landed at the mark? First the length (one small read); once it has grown by
    /// the text (less a replaced selection), the characters at the caret (one more).
    static func landing(_ text: String, at m: Mark, in field: AXUIElement) -> Landing {
        let len = (text as NSString).length
        guard len > 0, let n = charCount(field) else { return .unknown }
        let expected = m.count - m.selected + len
        if n == expected {
            guard let got = self.text(field, location: m.location, length: len) else { return .unknown }
            // Same length but other characters: the app changed it on the way in, or put it elsewhere.
            return norm(got) == norm(text) ? .yes : .unknown
        }
        // Not there yet, or keys still arriving (a selection goes with the first one).
        if n == m.count || (n >= m.count - m.selected && n < expected) { return .notYet }
        return .unknown
    }

    /// Reads back until `text` shows where it was put, or `settle` runs out (every 10 ms): at
    /// the caret first (two small reads); the whole value only when the field can't answer
    /// that way, and once more at the end (an app that trimmed or changed what went in): the
    /// text near the caret, or (no caret known) added to `before`.
    static func confirmInsert(_ text: String, into field: AXUIElement, mark: Mark?, before: String?,
                              settle: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(settle)
        var byRange = mark != nil
        while true {
            let last = Date() >= end
            if byRange, let m = mark {
                switch landing(text, at: m, in: field) {
                case .yes: return true
                case .unknown: byRange = false
                case .notYet: break
                }
            }
            if !byRange || last, let v = AX.string(field, kAXValueAttribute) {
                if let m = mark, near(text, at: m, in: v) { return true }
                if let b = before, inserted(text, before: b, after: v) { return true }
            }
            if last { return false }
            usleep(10_000)
        }
    }

    /// `value` (read after the insert) holds `text` at the caret, give or take a few
    /// characters the app added around it, and the field changed.
    static func near(_ text: String, at m: Mark, in value: String) -> Bool {
        let ns = value as NSString
        guard ns.length != m.count || m.selected > 0 else { return false }
        let len = (text as NSString).length
        let from = max(0, min(m.location - 16, ns.length))
        let to = min(ns.length, m.location + len + 16 + len / 4)
        guard to > from else { return false }
        let r = ns.rangeOfComposedCharacterSequences(for: NSRange(location: from, length: to - from))
        let want = norm(text)
        return !want.isEmpty && norm(ns.substring(with: r)).contains(want)
    }

    /// The field is exactly as before the write: same caret and length (when a whole value
    /// was read before, the same value).
    static func unchanged(_ field: AXUIElement, mark: Mark?, before: String?) -> Bool {
        if let b = before {
            guard let now = AX.string(field, kAXValueAttribute) else { return false }
            return norm(now) == norm(b)
        }
        guard let m = mark, let now = self.mark(field) else { return false }
        return now == m
    }

    /// True when `after` shows `text` added to `before`.
    static func inserted(_ text: String, before: String, after: String) -> Bool {
        let t = norm(text), b = norm(before), a = norm(after)
        guard !t.isEmpty, a != b, a.contains(t) else { return false }
        return !b.contains(t) || occurrences(t, in: a) > occurrences(t, in: b)
    }

    static func norm(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ").replacingOccurrences(of: "\u{2028}", with: "\n")
        // Smart quotes (an editor's substitution when keys are typed) count as the plain ones.
        if t.unicodeScalars.contains(where: { (0x2018...0x201D).contains($0.value) }) {
            t = t.replacingOccurrences(of: "\u{2018}", with: "'").replacingOccurrences(of: "\u{2019}", with: "'")
                .replacingOccurrences(of: "\u{201C}", with: "\"").replacingOccurrences(of: "\u{201D}", with: "\"")
        }
        while t.hasSuffix("\n") { t.removeLast() }       // editors add a trailing newline
        return t
    }

    static func occurrences(_ needle: String, in hay: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var n = 0
        var r = hay.startIndex..<hay.endIndex
        while let f = hay.range(of: needle, range: r) { n += 1; r = f.upperBound..<hay.endIndex }
        return n
    }

    /// AXNumberOfCharacters: a read-back for fields whose value can't be read.
    static func charCount(_ field: AXUIElement?) -> Int? {
        guard let f = field else { return nil }
        return (AX.attr(f, kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue
    }

    /// Current value for verification (nil for password fields or when unreadable).
    static func readValue(_ field: AXUIElement?, secure: Bool) -> String? {
        guard let f = field, !secure else { return nil }
        return AX.string(f, kAXValueAttribute)
    }
}
