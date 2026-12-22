// How a file's name is held against the words a person said (23 Dec 2026).
//
// NameParts     one name taken apart: only its letters and digits, lowercase and without accents, and where
//               its words start: spaces - _ . brackets, camelCase and letter/digit changes all start a word,
//               so "SupabaseInvoice-1207.pdf" is supabase + invoice + 1207, ending pdf.
// NameQuery     what was asked, prepared once per search.
// NameMatcher   fit(): do all the words fit, and how well. near(): nothing did, so how close is it: letters
//               wrong, missing or swapped, words run together or split, a word too many or too few, and
//               words that sound the same (speech recognition writes what it hears).
// NameTime      the month or year a name says it is from: a payslip for October comes on 1 November.
//
// A name costs well under a microsecond, but there may be a million of them. So every name also has 64 bits
// saying which letters and which pairs of letters are in it: comparing those bits throws out all but a few
// names in a hundred before any is taken apart.

import Foundation
import VeloDiveShared

final class NameParts {
    private static let room = 1000

    /// The name's letters and digits, then the ending's.
    let c = UnsafeMutablePointer<UInt16>.allocate(capacity: NameParts.room + 40)
    /// 1: a word starts here. 2: one may start here (Chinese, Japanese, Thai … put no spaces between words).
    let border = UnsafeMutablePointer<UInt8>.allocate(capacity: NameParts.room + 40)
    /// Where each word starts; first[words] = n.
    let first = UnsafeMutablePointer<Int32>.allocate(capacity: NameParts.room + 40)
    private(set) var n = 0, words = 0, ending = 0

    deinit { c.deallocate(); border.deallocate(); first.deallocate() }

    private static let classes: UnsafeMutablePointer<UInt8> = {
        // 0 nothing, 1 small letter, 2 capital, 3 digit, 4 left out without starting a word (Sam's = sams)
        let t = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
        t.initialize(repeating: 0, count: 256)
        for b in 97...122 { t[b] = 1 }
        for b in 65...90 { t[b] = 2 }
        for b in 48...57 { t[b] = 3 }
        t[39] = 4
        return t
    }()

    /// Where the ending's dot is, or `len` when there is none: 1 to 16 letters and digits after the last dot,
    /// at least one of them a letter ("Report v1.2" has no ending).
    static func dot(_ p: UnsafePointer<UInt8>, _ len: Int) -> Int {
        let cls = classes
        var i = len - 1, letters = false
        while i > 0, len - i <= 17 {
            if p[i] == 46 { return letters ? i : len }
            let k = cls[Int(p[i])]
            guard k >= 1, k <= 3 else { return len }
            if k != 3 { letters = true }
            i -= 1
        }
        return len
    }

    static func isPlain(_ p: UnsafePointer<UInt8>, _ len: Int) -> Bool {
        for i in 0..<len where p[i] >= 128 { return false }
        return true
    }

    /// A name of plain letters, straight from its bytes.
    func take(plain p: UnsafePointer<UInt8>, _ len: Int, folder: Bool) {
        let cls = NameParts.classes
        let stem = folder ? len : NameParts.dot(p, len)
        n = 0; words = 0; ending = 0
        var before: UInt8 = 0
        for i in 0..<min(stem, NameParts.room) {
            let b = p[i], k = cls[Int(b)]
            if k == 4 { continue }
            if k == 0 { before = 0; continue }
            var starts = before == 0 || (k == 3) != (before == 3) || (k == 2 && before == 1)
            if !starts, k == 2, before == 2, i + 1 < stem, cls[Int(p[i + 1])] == 1 {
                // PDFFile = pdf + file, but PDFs stays one word
                starts = !(p[i + 1] == 115 && (i + 2 >= stem || cls[Int(p[i + 2])] == 0))
            }
            if starts { first[words] = Int32(n); words += 1 }
            border[n] = starts ? 1 : 0
            c[n] = UInt16(k == 2 ? b + 32 : b)
            n += 1
            before = k
        }
        close()
        var i = stem + 1
        while i < len { let b = p[i]; c[n + ending] = UInt16(cls[Int(b)] == 2 ? b + 32 : b); ending += 1; i += 1 }
    }

    /// Any other name, from the key made for it once (see `key`).
    func take(key p: UnsafePointer<UInt8>, _ len: Int) {
        n = 0; words = 0; ending = 0
        var i = 0, next: UInt8 = 1, inEnding = false
        while i < len, n + ending < NameParts.room {
            let b = p[i]
            var x: UInt32
            if b < 128 {
                i += 1
                if b == 32 || b == 1 { next = 1; continue }
                if b == 3 { next = 2; continue }
                if b == 2 { close(); inEnding = true; continue }
                x = UInt32(b)
            } else {
                let more = b >= 0xF0 ? 3 : b >= 0xE0 ? 2 : 1
                x = UInt32(b) & (more == 3 ? 0x07 : more == 2 ? 0x0F : 0x1F)
                guard i + more < len + 1 else { break }
                for k in 1...more { x = x << 6 | UInt32(p[i + k] & 0x3F) }
                i += more + 1
            }
            let small = UInt16(truncatingIfNeeded: x)
            if inEnding { if ending < 32 { c[n + ending] = small; ending += 1 }; continue }
            if next != 0 { first[words] = Int32(n); words += 1 }
            border[n] = next; next = 0
            c[n] = small
            n += 1
        }
        if !inEnding { close() }
    }

    private func close() { border[n] = 1; first[words] = Int32(n) }

    /// A file's name as it is on the disk (slower than the two above).
    func take(name: String, folder: Bool) {
        NameParts.key(name, folder: folder).withUnsafeBufferPointer { if let k = $0.baseAddress { take(key: k, $0.count) } else { take(text: "") } }
    }

    /// Takes any text apart (the person's words; slower than the first two).
    func take(text: String) {
        var t = text
        t.withUTF8 { b in
            guard let p = b.baseAddress else { n = 0; words = 0; ending = 0; close(); return }
            if NameParts.isPlain(p, b.count) { take(plain: p, b.count, folder: true); return }
            NameParts.key(text, folder: true).withUnsafeBufferPointer { if let k = $0.baseAddress { take(key: k, $0.count) } else { take(plain: p, 0, folder: true) } }
        }
    }

    /// The bits of the letters and pairs of letters in here.
    var mask: UInt64 { NameParts.mask(c, n) }

    static let letterBits: UInt64 = (1 << 36) - 1

    @inline(__always) private static func letter(_ x: UInt32) -> UInt64 {
        x >= 97 && x <= 122 ? 1 << UInt64(x - 97) : x >= 48 && x <= 57 ? 1 << UInt64(26 + x - 48) : 1 << UInt64(36 + (x &* 31) % 28)
    }
    static func letters(_ c: UnsafePointer<UInt16>, _ n: Int) -> UInt64 {
        var m: UInt64 = 0
        for i in 0..<n { m |= letter(UInt32(c[i])) }
        return m
    }

    static func mask(_ c: UnsafePointer<UInt16>, _ n: Int) -> UInt64 {
        var m: UInt64 = 0, last: UInt32 = 0
        for i in 0..<n {
            let x = UInt32(c[i])
            m |= letter(x)
            if i > 0 { m |= 1 << UInt64(36 + (((last &* 31 &+ x) &* 0x9E37_79B1) >> 16) * 28 >> 16) }
            last = x
        }
        return m
    }

    // MARK: Names with other letters

    private static let marks: Set<Unicode.GeneralCategory> = [.nonspacingMark, .spacingMark, .enclosingMark]
    /// Letters that are not "a letter with an accent" to Unicode, but are to a person.
    private static let plainer: [UInt32: String] = [0xF8: "o", 0x142: "l", 0x111: "d", 0x131: "i", 0xE6: "ae", 0x153: "oe", 0xDF: "ss", 0xFE: "th", 0xF0: "d"]

    /// A name with accents or another alphabet, made once when the name is listed: its letters folded, 0x20 or
    /// 0x01 where a word starts, 0x03 where one may start, 0x02 before the ending.
    static func key(_ name: String, folder: Bool) -> [UInt8] {
        var stem = name, tail = ""
        if !folder, let d = name.lastIndex(of: "."), d > name.startIndex {
            let e = name[name.index(after: d)...]
            if !e.isEmpty, e.count <= 16, e.unicodeScalars.allSatisfy({ $0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType != nil) }),
               e.unicodeScalars.contains(where: { $0.properties.isAlphabetic }) {
                stem = String(name[..<d]); tail = e.lowercased()
            }
        }
        var out = String.UnicodeScalarView()
        let all = Array(stem.precomposedStringWithCompatibilityMapping.unicodeScalars)
        var before = 0      // 0 nothing, 1 small or no case, 2 capital, 3 digit, 5 a script without spaces
        for (i, u) in all.enumerated() {
            let p = u.properties
            if u == "'" || u == "\u{2019}" || u == "\u{02BC}" { continue }
            if marks.contains(p.generalCategory) { if before != 0 { out.append(u) }; continue }
            var kind = 0, write = u
            if p.generalCategory == .decimalNumber {
                kind = 3
                if let v = p.numericValue, let d = Unicode.Scalar(48 + UInt32(v)) { write = d }
            } else if p.isAlphabetic || p.isIdeographic { kind = unspaced(u.value) ? 5 : p.isUppercase ? 2 : 1 }
            guard kind != 0 else { if before != 0 { out.append(" ") }; before = 0; continue }
            if before != 0 {
                let nextSmall = i + 1 < all.count && all[i + 1].properties.isLowercase
                if kind == 5 || before == 5 { out.append(kind == before ? "\u{3}" : "\u{1}") }
                else if (kind == 3) != (before == 3) || (kind == 2 && (before == 1 || nextSmall)) { out.append("\u{1}") }
            }
            out.append(write)
            before = kind
        }
        var folded = ""
        for u in String(out).folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).unicodeScalars {
            if let p = plainer[u.value] { folded += p } else { folded.unicodeScalars.append(u) }
        }
        if !tail.isEmpty { folded += "\u{2}" + tail }
        return Array(folded.utf8)
    }

    /// Chinese, Japanese, Thai, Lao, Burmese and Khmer letters.
    static func unspaced(_ u: UInt32) -> Bool {
        (0x3040...0x30FF).contains(u) || (0x3400...0x9FFF).contains(u) || (0x0E00...0x0EFF).contains(u) || (0xF900...0xFAFF).contains(u)
            || (0x1000...0x109F).contains(u) || (0x1780...0x17FF).contains(u) || (0x20000...0x3FFFF).contains(u)
    }
}

// MARK: - What was asked

final class NameQuery {
    /// `set`: which letters are in it.
    struct Form { let p: UnsafePointer<UInt16>; let n: Int; var set: UInt64 = 0 }
    struct Word {
        /// As said, then its singular or plural.
        var form = 0, forms = 0
        /// What every form has.
        var mask: UInt64 = 0
        /// Of the word as said, for finding near ones.
        var whole: UInt64 = 0
        var number = false
        /// Might be a file's ending ("budget xlsx").
        var ending = false
        /// The kinds of file this word is a name for ("picture", "spreadsheet"), as bits; 0 = none.
        var kinds: UInt16 = 0
        /// How much it says: a word half the files have says less than a rare one.
        var weight = 1.0
        var sound = Form(p: NameQuery.nothing, n: 0)
        /// Run together with the word before it ("super base").
        var pair = Form(p: NameQuery.nothing, n: 0), pairSound = Form(p: NameQuery.nothing, n: 0)
    }
    struct Group {
        var from = 0, count = 0
        var bits: UInt32 = 0
        /// All its words run together.
        var joined = Form(p: NameQuery.nothing, n: 0), sound = Form(p: NameQuery.nothing, n: 0)
        /// What the person said itself counts full, another way to write it nearly.
        var worth = 1.0
        var startsWith = false
        /// Another thing that is often called the same: comes after what the person said.
        var loose = false
        /// Which of the folders that were said (FileSearch.folders) it is.
        var said = 0
    }

    let words: UnsafeMutablePointer<Word>
    private(set) var wordCount = 0
    let forms: UnsafeMutablePointer<Form>
    private var formCount = 0
    /// What the name should be: the words as said, then the other ways to write them.
    private(set) var groups: [Group] = []
    /// Words that need not be in the name but help when they are.
    private(set) var about: Group?
    /// Folder words, one group for each folder named.
    private(set) var folders: [Group] = []

    private static let mostWords = 96, mostForms = 400
    static let nothing = UnsafePointer(UnsafeMutablePointer<UInt16>.allocate(capacity: 1))
    private var kept: [UnsafeMutablePointer<UInt16>] = []

    /// An invoice may be called a bill, but isn't just another word for it, as cv is for resume.
    private static let loose: [Set<String>] = [["invoice", "bill"], ["contract", "agreement"]]

    init(_ s: FileSearch) {
        words = .allocate(capacity: NameQuery.mostWords)
        forms = .allocate(capacity: NameQuery.mostForms)
        // Only the words that decide or help have a bit; 32 of them is far more than anybody says.
        if let g = group(s.words, most: 10) { groups.append(g); groups[0].startsWith = s.startsWith }
        // (The loose ones last: they only count when nothing else is in the name.)
        let others = s.others.prefix(12).map { o in (words: o, loose: o.count == s.words.count && zip(o, s.words).contains { NameQuery.loose.contains([$0, $1]) }) }
        for o in others.filter({ !$0.loose }) + others.filter({ $0.loose }) where wordCount < 24 {
            guard var g = group(o.words, most: 24 - wordCount) else { continue }
            g.loose = o.loose
            g.worth = groups.isEmpty ? 0.98 : 0.93
            g.startsWith = s.startsWith
            groups.append(g)
        }
        if !s.about.isEmpty {
            about = group(s.about, most: 32 - wordCount)
            // Nothing but "about" words: then they are the name.
            if s.words.isEmpty, s.others.isEmpty, s.kinds.isEmpty, s.endings.isEmpty, s.folders.isEmpty, s.from == nil, s.until == nil, let a = about {
                groups = [a]; about = nil
            }
        }
        for (k, f) in s.folders.prefix(4).enumerated() {
            for part in f.split(separator: "/") where part != "~" { if var g = group([String(part)], most: 8) { g.said = k; folders.append(g) } }
        }
    }

    deinit { words.deallocate(); forms.deallocate(); kept.forEach { $0.deallocate() } }

    /// Any text as one group ("budget 2026"), for one name.
    convenience init(name: String) { var s = FileSearch(); s.words = [name]; self.init(s) }

    private func keep(_ a: [UInt16]) -> Form {
        let p = UnsafeMutablePointer<UInt16>.allocate(capacity: a.count + 1)
        for (i, x) in a.enumerated() { p[i] = x }
        kept.append(p)
        return Form(p: UnsafePointer(p), n: a.count, set: NameParts.letters(p, a.count))
    }

    private func group(_ said: [String], most: Int) -> Group? {
        let parts = NameParts()
        var g = Group(from: wordCount)
        var joined: [UInt16] = []
        for text in said {
            parts.take(text: text)
            var i = 0
            while i < parts.words, g.count < most, wordCount < NameQuery.mostWords, formCount < NameQuery.mostForms - 6 {
                // "invoice1207" is two words; a run of Chinese letters stays one.
                var j = i + 1
                while j < parts.words, parts.border[Int(parts.first[j])] == 2 { j += 1 }
                let letters = (Int(parts.first[i])..<Int(parts.first[j])).map { parts.c[$0] }
                add(letters)
                joined += letters
                g.count += 1
                i = j
            }
        }
        guard g.count > 0 else { return nil }
        for k in g.from..<g.from + g.count where k < 32 { g.bits |= 1 << UInt32(k) }
        // "tidy up.command", "notes.scriv": the last word may be the ending, also one that isn't a known kind.
        if g.count > 1, forms[words[g.from + g.count - 1].form].n <= 12 { words[g.from + g.count - 1].ending = true }
        g.joined = keep(joined)
        g.sound = heard(joined)
        var at = 0
        for k in g.from + 1..<g.from + max(g.count, 1) {
            let before = forms[words[k - 1].form].n, both = Array(joined[at..<at + before + forms[words[k].form].n])
            words[k].pair = keep(both); words[k].pairSound = heard(both)
            at += before
        }
        return g
    }

    private func add(_ letters: [UInt16]) {
        var w = Word()
        w.form = formCount
        var all = [letters]
        w.number = letters.allSatisfy { $0 >= 48 && $0 <= 57 }
        let latin = letters.allSatisfy { $0 >= 97 && $0 <= 122 }
        if latin, letters.count >= 3 { all += NameQuery.otherNumber(letters) }
        for a in all { forms[formCount] = keep(a); formCount += 1 }
        w.forms = all.count
        var common = letters.count
        for a in all { common = min(common, zip(a, letters).prefix { $0 == $1 }.count) }
        w.mask = NameParts.mask(forms[w.form].p, common)
        w.whole = NameParts.mask(forms[w.form].p, letters.count)
        w.ending = letters.count <= 5 && FileKind.of(ending: String(utf16CodeUnits: letters, count: letters.count)) != .other
        let text = String(utf16CodeUnits: letters, count: letters.count)
        if latin, letters.count > 2, let (k, n) = FileWordTables.kinds.match([SaidWord(raw: text, low: text)], 0), n == 1, k.endings.isEmpty, k.name.isEmpty {
            for x in k.kinds { w.kinds |= 1 << UInt16(FileKind.allCases.firstIndex(of: x) ?? 0) }
        }
        w.sound = heard(letters)
        words[wordCount] = w
        wordCount += 1
    }

    private func heard(_ letters: [UInt16]) -> Form {
        guard letters.count >= 3, letters.count <= 40 else { return Form(p: NameQuery.nothing, n: 0) }
        var out = [UInt16](repeating: 0, count: letters.count * 2)
        let n = letters.withUnsafeBufferPointer { l in out.withUnsafeMutableBufferPointer { NameMatcher.sound(l.baseAddress!, l.count, $0.baseAddress!) } }
        return keep(Array(out.prefix(n)))
    }

    /// invoices → invoice, companies → company, boxes → box; and the other way.
    private static func otherNumber(_ l: [UInt16]) -> [[UInt16]] {
        let s: UInt16 = 115, e: UInt16 = 101, i: UInt16 = 105, y: UInt16 = 121, x: UInt16 = 120, z: UInt16 = 122, h: UInt16 = 104, u: UInt16 = 117
        let n = l.count, last = l[n - 1]
        func hisses(_ a: ArraySlice<UInt16>) -> Bool {
            guard let b = a.last else { return false }
            return b == s || b == x || b == z || (b == h && a.count > 1 && (a[a.endIndex - 2] == s || a[a.endIndex - 2] == 99))
        }
        if last == s, n >= 4, l[n - 2] != s, l[n - 2] != u, l[n - 2] != i {
            var out = [Array(l.dropLast())]
            if l[n - 2] == e {
                if l[n - 3] == i, n >= 5 { out.append(Array(l.dropLast(3)) + [y]) }
                if hisses(l.dropLast(2)) { out.append(Array(l.dropLast(2))) }
            }
            return out
        }
        if last == s && n == 3 { return [] }
        if hisses(l[...]) { return [l + [e, s]] }
        if last == y, n >= 4, ![97, 101, 105, 111, 117].contains(l[n - 2]) { return [Array(l.dropLast()) + [i, e, s]] }
        return [l + [s]]
    }
}

// MARK: - Comparing

/// One per thread.
final class NameMatcher {
    let parts = NameParts()
    private let q: NameQuery
    /// How well the words themselves fit, whatever else is in the name (after fit()).
    private(set) var quality = 0.0
    /// Every word is there whole, not as the start or the end of a longer one (after fit()).
    private(set) var whole = true
    /// Every word is in the name itself and not by chance: whole, or enough letters inside a longer word (after fit()).
    private(set) var holds = true
    /// The kind of the file whose name is in `parts`, as a bit.
    var kind: UInt16 = 0
    private let rows = UnsafeMutablePointer<Int32>.allocate(capacity: 3 * 72)
    private let heard = UnsafeMutablePointer<UInt16>.allocate(capacity: 90)
    private let best = UnsafeMutablePointer<Double>.allocate(capacity: 40)
    /// The letters in each word of the name.
    private let sets = UnsafeMutablePointer<UInt64>.allocate(capacity: 1040)

    init(_ q: NameQuery) { self.q = q }
    deinit { rows.deallocate(); heard.deallocate(); best.deallocate(); sets.deallocate() }

    @inline(__always) private func same(_ a: UnsafePointer<UInt16>, _ b: UnsafePointer<UInt16>, _ n: Int) -> Bool {
        for i in 0..<n where a[i] != b[i] { return false }
        return true
    }

    /// 0 = the words don't all fit; 1 = this is exactly the name. `above`: the words (by bit) a folder above has.
    func fit(_ g: NameQuery.Group, above: UInt32 = 0) -> Double {
        quality = 0; whole = true; holds = true
        let n = parts.n
        guard n > 0, g.count > 0 else { return 0 }
        if g.startsWith {
            // The words run together, so "in voice" also starts "Invoice 12".
            guard n >= g.joined.n, same(parts.c, g.joined.p, g.joined.n) else { return 0 }
            quality = parts.border[g.joined.n] != 0 ? 1 : 0.9
            return n == g.joined.n ? 1 : quality * (0.8 + 0.18 * Double(g.joined.n) / Double(n))
        }
        var sum = 0.0, weight = 0.0, covered = 0, end = -1, own = 0, start = Int.max, run = 0
        var pairs = 0.0, inOrder = 0.0, touching = 0.0, used: UInt64 = 0
        for k in g.from..<g.from + g.count {
            let w = q.words[k], length = q.forms[w.form].n
            let (there, at, stop, word) = place(w, after: end, used)
            var value = there
            if value > 0 {
                if at != end || parts.border[at] != 0 { stands(run, end); run = at }
                own += 1
                covered += stop - at
                start = min(start, at)
                if word < 64 { used |= 1 << UInt64(word) }
                if end >= 0 { pairs += 1; if at >= end { inOrder += 1 }; if at == end { touching += 1 } }
                end = stop
            } else if w.ending, parts.ending == length, same(parts.c + n, q.forms[w.form].p, length) {
                value = 1
            } else if w.kinds & kind != 0 {
                value = 0.9         // "the picture beach" is beach.jpg
            } else if k < 32, above & (1 << UInt32(k)) != 0 {
                value = 0.6; holds = false
            } else { return 0 }
            sum += value * Double(length); weight += Double(length)
        }
        // At least one word is in the name itself: a folder called Invoices doesn't make all in it an invoice.
        guard own > 0 else { return 0 }
        stands(run, end)
        quality = sum / weight
        let cover = min(1, Double(covered) / Double(n))
        return quality * (0.66 + 0.16 * cover + 0.06 * (pairs > 0 ? inOrder / pairs : 1) + 0.05 * (pairs > 0 ? touching / pairs : 1) + (start == 0 ? 0.07 : 0))
    }

    /// Words side by side in one word of the name, from here to there: "data base" is all of Database, "bank
    /// statement" a part of bankstatementnovember, "tax" of Taxi.
    @inline(__always) private func stands(_ from: Int, _ to: Int) {
        guard to >= 0, parts.border[from] == 0 || parts.border[to] == 0 else { return }
        whole = false
        if to - from < 6 { holds = false }      // a short word is in too many by chance
    }

    /// The best place for one word: how well it fits there, from, to, and which word of the name.
    private func place(_ w: NameQuery.Word, after end: Int, _ used: UInt64) -> (Double, Int, Int, Int) {
        let c = parts.c, n = parts.n, words = parts.words, border = parts.border
        var top = 0.0, found = (0.0, 0, 0, 64)
        for f in w.form..<w.form + w.forms {
            let p = q.forms[f].p, len = q.forms[f].n
            let asSaid = f == w.form ? 1.0 : 0.98
            guard len <= n || w.number else { continue }
            var t = 0
            while t < words {
                defer { t += 1 }
                if t < 64, used & (1 << UInt64(t)) != 0 { continue }
                let s = Int(parts.first[t]), e = Int(parts.first[t + 1])
                var value = 0.0, stop = s + len, at = s
                if stop <= n, same(c + s, p, len) {
                    if stop == e { value = 1 }
                    else if border[stop] != 0 { value = 0.96 }
                    // Over the end of a word into the middle of the next: "id" is not in "I Dreamt".
                    else if stop > e { value = w.number || len < 4 ? 0 : 0.7 }
                    // The beginning of a word: "report" in reports. Two letters begin half of everything.
                    else if w.number { value = len >= 4 ? 0.75 : 0 }
                    else { value = len >= 3 ? 0.72 + 0.2 * Double(len) / Double(e - s) : 0 }
                }
                if value == 0, w.number, c[s] >= 48, c[s] <= 57 {
                    var a = 0, b = s
                    while a < len - 1, p[a] == 48 { a += 1 }
                    while b < e - 1, c[b] == 48 { b += 1 }
                    if len - a == e - b, same(p + a, c + b, len - a) { value = 0.96; stop = e }        // 7 = 007
                    else if len >= 4, e - s > len, same(c + e - len, p, len) { value = 0.62; stop = e; at = e - len }  // 1207 in 20261207
                }
                guard value > 0 else { continue }
                value *= asSaid
                let order = value + (s == end ? 0.08 : s > end ? 0.03 : 0)
                if order > top { top = order; found = (value, at, stop, t) }
            }
            // Said in two, written in one: "data base" is Database.
            if end > 0, end + len <= n, border[end] == 0, same(c + end, p, len) {
                let value = (border[end + len] != 0 ? 0.95 : len >= 3 ? 0.7 : 0) * asSaid
                if value > 0, value + 0.08 > top { top = value + 0.08; found = (value, end, end + len, 64) }
            }
            // The end of a word run together in small letters: "invoice" in supabaseinvoice1207. A short
            // word is in too many by chance ("port" in report): near() offers those.
            if top == 0, len >= 6, !w.number {
                for t in 0..<words {
                    // Inside one word: "Main voice" has no invoice in it.
                    let s = Int(parts.first[t + 1]) - len
                    guard s > Int(parts.first[t]), same(c + s, p, len) else { continue }
                    top = 0.6; found = (0.6 * asSaid, s, s + len, 64)
                    break
                }
            }
        }
        return found
    }

    /// Is this word there, whole (or its singular or plural)?
    func has(_ k: Int) -> Bool {
        let w = q.words[k]
        for f in w.form..<w.form + w.forms {
            let len = q.forms[f].n
            for t in 0..<parts.words {
                let s = Int(parts.first[t])
                if s + len <= parts.n, parts.border[s + len] != 0, same(parts.c + s, q.forms[f].p, len) { return true }
            }
        }
        return false
    }

    /// Is this exactly the name, without its ending or with it?
    func isExactly(_ g: NameQuery.Group) -> Bool {
        let j = g.joined, n = parts.n
        if j.n == n, same(parts.c, j.p, n) { return true }
        return parts.ending > 0 && j.n == n + parts.ending && same(parts.c, j.p, j.n)
    }

    // MARK: Close, but not it

    /// Could a name with these bits have this word, or one like it?
    @inline(__always) static func maybe(_ w: NameQuery.Word, _ length: Int, _ m: UInt64) -> Bool {
        let missing = w.whole & ~m
        if missing == 0 { return true }
        let letters = (missing & NameParts.letterBits).nonzeroBitCount
        if length <= 2 { return false }
        guard letters <= (length <= 5 ? 1 : length <= 8 ? 2 : 3) else { return false }
        return (missing & ~NameParts.letterBits).nonzeroBitCount <= (length <= 5 ? 3 : length <= 8 ? 4 : 6)
    }

    /// The most near() can give for a word that isn't in a name letter for letter.
    static func mostForAlike(_ length: Int) -> Double { let v = 1 - 1 / Double(max(length, 1)); return max(0.74, v * v) }

    /// Below this it is not a suggestion: about half of what was said has to be there, as itself or as
    /// something one would take for it. One word of three, or two words that share a few letters, is noise.
    static let least = 0.36

    /// How close the name comes to the words, 0...1. Unlike fit() some of them may be wrong or missing.
    /// `bits`: the name's own, to pass over the words that can't be there.
    func near(_ g: NameQuery.Group, above: UInt32 = 0, bits: UInt64 = .max) -> Double {
        let n = parts.n
        // (Forty words and more: a number a machine made up, not a name.)
        guard n > 0, g.count > 0, parts.words <= 40 else { return 0 }
        var total = 0.0, matched = 0.0, own = false
        best[0] = 0
        for t in 0..<parts.words { sets[t] = NameParts.letters(parts.c + Int(parts.first[t]), Int(parts.first[t + 1] - parts.first[t])) }
        for i in 0..<g.count {
            let k = g.from + i, w = q.words[k], f = q.forms[w.form]
            total += w.weight
            var s = w.ending && parts.ending == f.n && same(parts.c + n, f.p, f.n) ? 1 : w.kinds & kind != 0 ? 0.9 : NameMatcher.maybe(w, f.n, bits) ? closest(f, w.sound, number: w.number) : 0
            if s > 0 { own = true; matched += s * Double(f.n) } else if k < 32, above & (1 << UInt32(k)) != 0 { s = 0.55 }
            best[i + 1] = best[i] + w.weight * s
            if i > 0 {
                // Said in two, written in one, and not quite right either: "super base" for supabase.
                let b = q.words[k - 1]
                // (Not with a word of two letters: "sam id" is no "sat wide".)
                if !w.number, !b.number, w.pair.n >= 5, f.n > 2, w.pair.n - f.n > 2, (w.pair.set & ~bits & NameParts.letterBits).nonzeroBitCount <= 3 {
                    let s = closest(w.pair, w.pairSound, number: false, two: true)
                    if s > 0 { own = true; matched = max(matched, s * Double(w.pair.n)) }
                    best[i + 1] = max(best[i + 1], best[i - 1] + (b.weight + w.weight) * s)
                }
            }
        }
        guard own, total > 0 else { return 0 }
        let cover = min(1, matched / Double(n))
        var value = best[g.count] / total * (0.86 + 0.14 * cover)
        let tiny = g.count > 1 && g.joined.n < 8 && (g.from..<g.from + g.count).contains { q.forms[q.words[$0].form].n < 3 }
        if g.joined.n >= 4, !tiny, g.count > 1 || parts.words > 1, (g.joined.set & ~bits & NameParts.letterBits).nonzeroBitCount <= 4 { value = max(value, alike(g.joined, g.sound, parts.c, n, NameParts.letters(parts.c, n), two: g.count > 1)) }
        return value * g.worth
    }

    /// The word of the name (or two or three of them together) that comes closest to this one.
    private func closest(_ f: NameQuery.Form, _ sound: NameQuery.Form, number: Bool, two: Bool = false) -> Double {
        let c = parts.c, words = parts.words, most = f.n <= 5 ? 2 : 3
        var top = 0.0
        for t in 0..<words {
            let s = Int(parts.first[t])
            var set: UInt64 = 0
            for span in 1...3 where t + span <= words {
                let len = Int(parts.first[t + span]) - s
                if len > f.n + 4, span > 1 { break }
                set |= sets[t + span - 1]
                var v = 0.0
                if len == f.n, same(c + s, f.p, len) { return 1 }
                if number {
                    // One digit misheard or two swapped, in a number long enough to know it by.
                    if len == f.n, len >= 3, span == 1, c[s] >= 48, c[s] <= 57, distance(f.p, len, c + s, len, 1) == 1 { v = 0.55 }
                } else {
                    // How many letters one has and the other hasn't takes no time to count, and most words end here.
                    let missing = (f.set & ~set).nonzeroBitCount
                    if missing > most || span > 1 && len < f.n - 3 { continue }
                    if (set & ~f.set).nonzeroBitCount <= 3 { v = alike(f, sound, c + s, len, set, two: two) } else if missing > 0 { continue }
                    if span == 1, v < 0.8, f.n >= 3, len > f.n {
                        if same(c + s, f.p, f.n) { v = 0.8 }
                        else if f.n >= 4 {
                            for i in 1...(len - f.n) where c[s + i] == f.p[0] && same(c + s + i, f.p, f.n) { v = max(v, 0.55); break }
                        }
                    }
                }
                if v > top { top = v }
            }
        }
        return top
    }

    /// How alike two words are: 1 the same, 0 not worth a thought.
    private func alike(_ a: NameQuery.Form, _ soundA: NameQuery.Form, _ b: UnsafePointer<UInt16>, _ nb: Int, _ setB: UInt64, two: Bool) -> Double {
        let na = a.n, long = max(na, nb), short = min(na, nb)
        guard short >= 3, long <= 64, long - short <= 4 || long * 3 <= short * 5 else { return 0 }
        let apart = max((a.set & ~setB).nonzeroBitCount, (setB & ~a.set).nonzeroBitCount)
        guard apart <= 4 else { return 0 }
        var v = 0.0
        let allow = long <= 5 ? 1 : long <= 8 ? 2 : long <= 12 ? 3 : 4
        if long - short <= allow, apart <= allow {
            let d = distance(a.p, na, b, nb, allow)
            if d <= allow {
                v = 1 - Double(d) / Double(long)
                if a.p[0] != b[0] { v *= 0.93 }      // people get the first letter right
            }
        }
        if v >= 0.9 { return v * v }
        // The same beginning, another end: invoicing, invoice.
        var begin = 0
        while begin < short, a.p[begin] == b[begin] { begin += 1 }
        if begin >= 5, begin * 10 >= long * 6 { v = max(v, 0.78) }
        if v < 0.86, long - short <= 3, apart <= 3, hears(a, soundA, b, nb, two: two) { v = max(v, 0.86) }
        // Two letters wrong in six is another word (banana, canada).
        return v >= 0.7 ? v * v : 0
    }

    private func hears(_ a: NameQuery.Form, _ soundA: NameQuery.Form, _ b: UnsafePointer<UInt16>, _ nb: Int, two: Bool) -> Bool {
        let nm = soundA.n
        guard nm >= 2, nb <= 40, b[0] >= 97, b[0] <= 122, NameMatcher.beginsLike(b[0], soundA.p[0]) else { return false }
        let n = NameMatcher.sound(b, nb, heard)
        guard n == nm, same(soundA.p, heard, n) else { return false }
        func open(_ x: UInt16) -> Bool { x == 97 || x == 101 || x == 105 || x == 111 || x == 117 || x == 121 }
        // All vowels count as one sound at the start: there the letter must be the same (old, allied).
        if open(b[0]), a.p[0] != b[0] { return false }
        // Two words run together sound like something else by chance.
        if two, distance(a.p, a.n, b, nb, max(a.n, nb) / 2) * 2 > max(a.n, nb) { return false }
        // Two sounds only say little: then the rest must be alike too (tina is tine, but not tin).
        return n >= 3 || abs(a.n - nb) <= 1 && a.p[0] == b[0] && a.p[1] == b[1] && open(a.p[a.n - 1]) == open(b[nb - 1])
    }

    /// Can a word that starts with this letter start with this sound? Settles most questions without spelling it out.
    @inline(__always) private static func beginsLike(_ letter: UInt16, _ sound: UInt16) -> Bool {
        if letter == sound { return true }
        switch letter {
        case 101, 105, 111, 117: return sound == 97             // e i o u: a
        case 99: return sound == 107 || sound == 115 || sound == 120    // c: k s x
        case 103: return sound == 107 || sound == 106           // g: k j
        case 107: return sound == 110                           // kn
        case 112, 118: return sound == 102                      // ph, v: f
        case 113, 120: return sound == 107                      // q x: k
        case 115: return sound == 120                           // sh
        case 119: return sound == 114                           // wr
        case 122: return sound == 115                           // z: s
        case 100: return sound == 116                           // d: t
        default: return false
        }
    }

    /// How a word sounds, roughly: consonants that are said alike become one, vowels only count at the start.
    /// Returns 0 for anything but plain letters. `out` has room for twice the letters.
    static func sound(_ p: UnsafePointer<UInt16>, _ n: Int, _ out: UnsafeMutablePointer<UInt16>) -> Int {
        var o = 0, i = 0
        func put(_ x: Character) { let v = UInt16(x.asciiValue ?? 0); if o == 0 || out[o - 1] != v { out[o] = v; o += 1 } }
        while i < n {
            let x = p[i], next = i + 1 < n ? p[i + 1] : 0
            guard x >= 97, x <= 122 else { return 0 }
            switch x {
            case 97, 101, 105, 111, 117: if i == 0 { put("a") }                         // a e i o u
            case 121: if i == 0 { put("y") }                                            // y
            case 99:                                                                    // c
                if next == 104 { put("x"); i += 1 } else if next == 101 || next == 105 || next == 121 { put("s") } else { put("k") }
            case 103:                                                                   // g
                if next == 104, i > 0 { i += 1 } else if next == 101 || next == 105 || next == 121 { put("j") } else { put("k") }
            case 107: if !(i == 0 && next == 110) { put("k") }                          // k, but knife
            case 113: put("k")                                                          // q
            case 120: put("k"); put("s")                                                // x
            case 122: put("s")                                                          // z
            case 115: if next == 104 { put("x"); i += 1 } else { put("s") }             // s, sh
            case 112: if next == 104 { put("f"); i += 1 } else { put("p") }             // p, ph
            case 118: put("f")                                                          // v
            case 100: put("t")                                                          // d
            case 104: if i == 0 { put("h") }                                            // h
            case 119: if i == 0, next != 114 { put("w") }                               // w, but write
            default: if o == 0 || out[o - 1] != x { out[o] = x; o += 1 }
            }
            i += 1
        }
        return o
    }

    /// Letters to change, add, take away or swap with their neighbour to make one the other; more than
    /// `limit` = limit + 1. Both at most 64 long.
    private func distance(_ a: UnsafePointer<UInt16>, _ na: Int, _ b: UnsafePointer<UInt16>, _ nb: Int, _ limit: Int) -> Int {
        var two = rows, one = rows + 72, now = rows + 144
        for j in 0...nb { one[j] = Int32(j) }
        for i in 1...na {
            now[0] = Int32(i)
            var low = Int32(i)
            for j in 1...nb {
                var v = one[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1)
                v = min(v, one[j] + 1, now[j - 1] + 1)
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] { v = min(v, two[j - 2] + 1) }
                now[j] = v
                if v < low { low = v }
            }
            if low > limit { return limit + 1 }
            (two, one, now) = (one, now, two)
        }
        return Int(one[nb])
    }
}

// MARK: - A month or year in a name

/// What a name says about when it is from, for a search for a whole month or year. Reads Oct, October, 2026-10,
/// 10-2026, 202610, 2026-10-05, 5.10.2026 and 20261005.
struct NameTime {
    enum Says { case nothing, this, another }
    /// Months and years as bits: 1 = January; the first year is `first`.
    private typealias Read = (months: UInt16, years: UInt64)

    private let month: UInt16, year: UInt64         // month 0: a whole year was asked for
    private let first: Int, from: Double, until: Double
    /// The letters one of which any name that says it has.
    private let sign: UInt64, otherSign: UInt64
    /// "Open budget 2025 from last month": the name is called that, it isn't from then.
    private var said: Read = (0, 0)

    /// nil: that isn't a whole month or year.
    init?(from: Double?, until: Double?, words: [String], now: Double) {
        guard let from = from, let until = until else { return nil }
        let days = (until - from) / 86400, whole = days > 364.9 && days < 366.1
        guard whole || days > 27.9 && days < 31.1 else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        // The first of a month to the first of another. (Where the clocks change at midnight a day begins at one.)
        let ends = [from, until].map { cal.dateComponents([.year, .month, .day, .hour], from: Date(timeIntervalSince1970: $0 + 1)) }
        guard ends.allSatisfy({ $0.day == 1 && ($0.hour ?? 9) < 2 }), let y = ends[0].year, let m = ends[0].month, !whole || m == 1 else { return nil }
        // (Other numbers of four digits are no years: "clip 1920x1080".)
        first = 1970 + Int(now / 31_556_952) - 58
        guard (0..<64).contains(y - first) else { return nil }
        self.from = from; self.until = until
        month = whole ? 0 : 1 << UInt16(m); year = 1 << UInt64(y - first)
        let digits = Array(String(y).utf16), number = Array(String(m).utf16)
        sign = NameParts.mask(digits, 4) | (whole ? 0 : NameParts.letters(number, number.count))
        otherSign = whole ? sign : NameParts.mask(Array(NameTime.names[m - 1].prefix(3)), 3)
        let parts = NameParts()
        for w in words { parts.take(text: w); let r = read(parts); said.months |= r.months; said.years |= r.years }
    }

    /// Could a name with these bits say it?
    @inline(__always) func maybe(_ m: UInt64) -> Bool { m & sign == sign || m & otherSign == otherSign }

    /// `changed`, `made`: the file's dates, for a month without a year.
    func says(_ p: NameParts, changed: Double, made: Double) -> Says {
        let r = read(p)
        // "Payslip Oct": the October nearest to the file's own dates.
        func near(_ t: Double) -> Bool { t > from - 183 * 86400 && t < until + 183 * 86400 }
        if r.years & year != 0 || r.years == 0 && month != 0 && (near(changed) || near(made)), month == 0 || r.months & month != 0 { return .this }
        let years = r.years & ~said.years, months = r.months & ~said.months
        return years != 0 && years & year == 0 || month != 0 && months != 0 ? .another : .nothing
    }

    private static let names = "january february march april may june july august september october november december".split(separator: " ").map { Array($0.utf16) }

    private func read(_ p: NameParts) -> Read {
        var out: Read = (0, 0)
        func isYear(_ y: Int) -> Bool { (0..<64).contains(y - first) }
        func isMonth(_ m: Int) -> Bool { (1...12).contains(m) }
        func add(_ y: Int, _ m: Int) { out.years |= 1 << UInt64(y - first); if isMonth(m) { out.months |= 1 << UInt16(m) } }
        /// The number this word is, when it has that many digits; else 0.
        func number(_ t: Int, _ digits: ClosedRange<Int>) -> Int {
            guard t >= 0, t < p.words else { return 0 }
            let a = Int(p.first[t]), b = Int(p.first[t + 1])
            guard digits.contains(b - a) else { return 0 }
            var v = 0
            for i in a..<b { guard p.c[i] >= 48, p.c[i] <= 57 else { return 0 }; v = v * 10 + Int(p.c[i]) - 48 }
            return v
        }
        for t in 0..<p.words {
            let a = Int(p.first[t]), n = Int(p.first[t + 1]) - a
            guard p.c[a] >= 48, p.c[a] <= 57 else { out.months |= NameTime.months(p.c + a, n); continue }
            let v = number(t, 4...8)
            if n == 4, isYear(v) {
                let one = number(t - 2, 1...2), two = number(t - 1, 1...2)
                // 5.10.2026: only its writer knows which is the day when both can be a month.
                if min(one, two) > 0, min(one, two) <= 12, max(one, two) <= 31 { add(v, one); add(v, two) }
                // (One digit alone is a version or a count: "budget v3 2026".)
                else if isMonth(number(t + 1, 2...2)) { add(v, number(t + 1, 2...2)) } else { add(v, number(t - 1, 2...2)) }
            } else if n == 6 {
                if isYear(v / 100), isMonth(v % 100) { add(v / 100, v % 100) } else if isYear(v % 10000), isMonth(v / 10000) { add(v % 10000, v / 10000) }
            } else if n == 8 {
                let one = v / 1_000_000, two = v / 10000 % 100
                if isYear(v / 10000), isMonth(v / 100 % 100), (1...31).contains(v % 100) { add(v / 10000, v / 100 % 100) }
                else if isYear(v % 10000), min(one, two) > 0, min(one, two) <= 12, max(one, two) <= 31 { add(v % 10000, one); add(v % 10000, two) }
            }
        }
        return out
    }

    /// The months in one word of a name: oct, sept, october, or october run together with others ("payslipoctober").
    /// (March, april and august only at the end of those, may, june and july not: they are in other words.)
    private static func months(_ p: UnsafePointer<UInt16>, _ n: Int) -> UInt16 {
        guard n >= 3 else { return 0 }
        var out: UInt16 = 0
        for (k, m) in names.enumerated() {
            func at(_ i: Int, _ count: Int) -> Bool { for j in 0..<count where p[i + j] != m[j] { return false }; return true }
            if n <= m.count {
                if n == m.count || n == 3 || n == 4 && k == 8, at(0, n) { return 1 << UInt16(k + 1) }
            } else if m.count >= 5, (m.count >= 7 ? 0...(n - m.count) : (n - m.count)...(n - m.count)).contains(where: { at($0, m.count) }) { out |= 1 << UInt16(k + 1) }
        }
        return out
    }
}
