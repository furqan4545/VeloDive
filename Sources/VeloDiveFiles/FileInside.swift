// Looking inside many files at once: which of these PDFs, letters and sheets speak about "beauty client"?
// (23 Dec 2026, the user: "find me that invoice from last month, it's for the beauty client".)
//
// Several files are read side by side, their beginnings first and long ones deeper when time is left.
// What was read stays in memory for the next question, never on disk. No pictures are read here and
// nothing is fetched from iCloud: only what is on this Mac and can be had in milliseconds.

import Foundation
import VeloDiveShared

public enum FileInside {
    /// Letters read of every file first, and of long ones that didn't have all the words afterwards.
    private static let shallow = 20_000, deep = 300_000

    /// Looks inside many files at once for the words; sets inside (the words around the best place, one line,
    /// at most ~160 letters) on those that have any and raises fit for more, rarer and closer words. Files with
    /// none keep inside = nil and their fit. Best first. Stops at `seconds` with what it has; done = how many were really read.
    public static func look(_ files: [FoundFile], for words: [String], seconds: Double) -> (files: [FoundFile], done: Int) {
        let start = nowMillis(), until = start + max(0.01, seconds) * 1000
        let wanted = PlainWords.wanted(words)
        guard !files.isEmpty, !wanted.isEmpty else { return (files, 0) }

        let found: [Sight?] = spread(files.count, until: until) { i, again in
            guard let page = Shelf.text(files[i], letters: again ? deep : shallow, until: until) else { return (nil, false) }
            let sight = Sight(page: page.text, hits: PlainWords.hits(page.text, wanted))
            // Not all the words yet, and there is more of it: once more, further in, after the others.
            return (sight, !again && page.cut && Set(sight.hits.map { $0.word }).count < wanted.count)
        }

        // A word that few of these files have says more than one that all of them have.
        let read = found.compactMap { $0 }.filter { !$0.page.isEmpty }
        let weights = wanted.indices.map { w -> Double in
            let with = read.filter { s in s.hits.contains { $0.word == w } }.count
            return with == 0 ? 1 : 1 + log(Double(read.count + 1) / Double(with + 1))
        }
        let all = max(weights.reduce(0, +), 0.001)
        var out = files
        for i in files.indices {
            guard let s = found[i], !s.hits.isEmpty else { continue }
            var best = [Double](repeating: 0, count: wanted.count)
            for h in s.hits { best[h.word] = max(best[h.word], h.fit) }
            let place = PlainWords.best(s.hits, weights)
            let has = zip(best, weights).reduce(0) { $0 + $1.0 * $1.1 } / all
            let often = min(1, log2(Double(s.hits.count)) / 5)
            let score = has * (0.7 + 0.1 * often) + 0.2 * place.worth / all
            out[i].fit = min(1, files[i].fit + (1 - files[i].fit) * 0.9 * min(1, score))
            out[i].inside = PlainWords.around(s.page, place.from, place.to, letters: 160)
        }
        let order = out.indices.sorted { (out[$0].fit, -$0) > (out[$1].fit, -$1) }
        Log.debug("looked inside \(read.count) of \(files.count) files, \(out.filter { $0.inside != nil }.count) have some of \(wanted.count) words, \(Int(nowMillis() - start)) ms", "files")
        return (order.map { out[$0] }, read.count)
    }

    /// The beginning of each file's text on one line (for the AI to tell files apart), "" when none in time. Same cache.
    public static func openings(_ files: [FoundFile], letters: Int, seconds: Double) -> [String] {
        let until = nowMillis() + max(0.01, seconds) * 1000
        guard letters > 0 else { return files.map { _ in "" } }
        let found: [String?] = spread(files.count, until: until) { i, _ in
            guard let page = Shelf.text(files[i], letters: max(2000, letters * 2), until: until) else { return (nil, false) }
            // Tabs and line breaks become spaces; enough bytes for the longest letters there are.
            let line = String(decoding: page.text.prefix(letters * 5), as: UTF8.self).split(whereSeparator: { $0.isWhitespace || $0 == "\u{FFFD}" }).joined(separator: " ")
            return (ReaderText.clip(line, letters), false)
        }
        return found.map { $0 ?? "" }
    }

    /// Empties the memory of what was read (Settings › Forget Everything).
    public static func forget() { Shelf.clear(); PageEyes.forget() }

    private struct Sight { var page: [UInt8], hits: [PlainWords.Hit] }

    // MARK: Side by side

    /// The files still to do, and what came out so far.
    private final class Desk<T> {
        let bell = NSCondition()
        var results: [T?], next = 0, again: [Int] = [], busy: Int, closed = false
        init(_ n: Int, _ threads: Int) { results = Array(repeating: nil, count: n); busy = threads }
        func take() -> (Int, Bool)? {
            bell.lock(); defer { bell.unlock() }
            if closed { return nil }
            if next < results.count { next += 1; return (next - 1, false) }
            return again.isEmpty ? nil : (again.removeFirst(), true)
        }
        func put(_ i: Int, _ r: T?, more: Bool) {
            bell.lock(); defer { bell.unlock() }
            guard !closed else { return }
            if let r = r { results[i] = r }
            if more { again.append(i) }
        }
        func leave() { bell.lock(); busy -= 1; bell.signal(); bell.unlock() }
    }

    /// Runs `work` for 0..<count on a few threads and returns what is there at `until`; a thread that is stuck in a file
    /// is left behind. `work` gives its result, and whether it wants to go over that one again when all have had their turn.
    private static func spread<T>(_ count: Int, until: Double, _ work: @escaping (Int, Bool) -> (T?, Bool)) -> [T?] {
        guard count > 0 else { return [] }
        let threads = min(count, max(2, min(6, ProcessInfo.processInfo.activeProcessorCount - 2)))
        let desk = Desk<T>(count, threads)
        for _ in 0..<threads {
            ReaderThread.run {
                // Whatever this thread touches, nothing is fetched from iCloud by it.
                setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
                while nowMillis() < until, let (i, again) = desk.take() {
                    autoreleasepool { let (r, more) = work(i, again); desk.put(i, r, more: more) }
                }
                desk.leave()
            }
        }
        desk.bell.lock()
        while desk.busy > 0, nowMillis() < until { _ = desk.bell.wait(until: Date(timeIntervalSinceNow: max(0.001, (until - nowMillis()) / 1000))) }
        desk.closed = true
        defer { desk.bell.unlock() }
        return desk.results
    }

    // MARK: What was read already

    /// The texts read lately, by path, while the file hasn't changed. 20 MB at most, the ones not used for longest go first.
    private enum Shelf {
        struct Page { var changed: Double, size: Int64, text: [UInt8], cut: Bool, letters: Int, used: Int }
        private static let most = 20 << 20
        private static let lock = NSLock()
        private static var pages: [String: Page] = [:], bytes = 0, clock = 0
        private static var stuck: [String: (changed: Double, size: Int64)] = [:]
        /// The Mac runs short of memory: these are the first to go.
        private static let pressure: DispatchSourceMemoryPressure = {
            let s = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
            s.setEventHandler { clear() }
            s.resume()
            return s
        }()

        static func clear() { lock.lock(); pages = [:]; bytes = 0; lock.unlock() }

        /// nil: not a file for this (a picture, too big, only in iCloud, not allowed).
        static func text(_ file: FoundFile, letters: Int, until: Double) -> (text: [UInt8], cut: Bool)? {
            let ending = (file.path as NSString).pathExtension.lowercased(), kind = FileKind.of(ending: ending)
            guard !FileOpener.neverText.contains(ending) else { return nil }
            let package = FileOpener.packages.contains(ending)
            var st = stat()
            guard kind.hasWords || kind == .code || kind == .other, stat(file.path, &st) == 0, !ReaderFile.isAway(st) else { return nil }
            let mode = st.st_mode & S_IFMT
            guard mode == S_IFREG || mode == S_IFDIR && package else { return nil }
            // Programs' own files are only worth it while they are small.
            if !kind.hasWords, !FileOpener.otherText.contains(ending), st.st_size > 2 << 20 { return nil }
            let changed = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9, size = Int64(st.st_size)

            _ = pressure
            lock.lock()
            clock += 1
            if var p = pages[file.path], p.changed == changed, p.size == size, !p.cut || p.letters >= letters {
                p.used = clock
                pages[file.path] = p
                lock.unlock()
                return (p.text, p.cut)
            }
            // It took too long last time, and nothing changed: that thread may still be at it.
            if let s = stuck[file.path], s.changed == changed, s.size == size { lock.unlock(); return nil }
            lock.unlock()

            // One heavy file must not keep a thread to itself for all of the time.
            let left = max(0.01, (until - nowMillis()) / 1000)
            let job = ReadingJob(limit: letters, seconds: letters > shallow ? left : min(left, max(0.4, left / 2)), looking: true)
            FileOpener.read(file.path, job)
            let late = nowMillis() >= job.until
            let read = job.finish(late: late)
            if read.problem != nil, late {
                if left >= 1 { lock.lock(); stuck[file.path] = (changed, size); lock.unlock() }
                return nil
            }
            let page = Page(changed: changed, size: size, text: Array(read.text.utf8), cut: read.cut, letters: late ? read.text.unicodeScalars.count : letters, used: 0)
            lock.lock()
            defer { lock.unlock() }
            bytes += page.text.count + 200 - (pages[file.path].map { $0.text.count + 200 } ?? 0)
            pages[file.path] = page
            pages[file.path]?.used = clock
            if bytes > most {
                for (path, p) in pages.sorted(by: { $0.value.used < $1.value.used }) {
                    if bytes <= most * 4 / 5 { break }
                    bytes -= p.text.count + 200
                    pages[path] = nil
                }
            }
            return (page.text, page.cut)
        }
    }
}

// MARK: - Words the way people mean them

/// "Invoices" is "invoice", "cafe" is "Café", "beauty" is in "GlowBeauty" and "glowbeauty.example".
/// Works on the text's bytes: a megabyte takes a few milliseconds.
enum PlainWords {
    struct Wanted {
        var forms: [[UInt8]]
        var digits: Bool
        /// Writing without spaces between words (Chinese, Japanese, Thai): anywhere is a word of its own.
        var unspaced: Bool
    }
    struct Hit { var word: Int, from: Int, to: Int, fit: Double }

    /// The words asked for, each once; what isn't a word is left out.
    static func wanted(_ words: [String]) -> [Wanted] {
        var out: [Wanted] = []
        for w in words {
            each(Array(w.utf8)) { fold, _, _, whole in
                guard whole else { return true }
                let word = Array(fold)
                guard !out.contains(where: { $0.forms.contains(word) }) else { return true }
                let digits = word.allSatisfy { (48...57).contains($0) }
                let scalar = String(decoding: word, as: UTF8.self).unicodeScalars.first?.value ?? 0
                out.append(Wanted(forms: digits ? [word] : forms(word), digits: digits,
                                  unspaced: (0xE00...0xEFF).contains(scalar) || (0x1000...0x109F).contains(scalar) || (0x1780...0x17FF).contains(scalar) || (0x3040...0x9FFF).contains(scalar) || (0xAC00...0xD7AF).contains(scalar) || scalar >= 0x20000))
                return true
            }
        }
        return Array(out.prefix(24))
    }

    /// One and many: "companies" finds "company", "box" finds "boxes".
    private static func forms(_ w: [UInt8]) -> [[UInt8]] {
        func ends(_ s: String) -> Bool { w.count > s.utf8.count + 2 && w.suffix(s.utf8.count).elementsEqual(s.utf8) }
        guard w.allSatisfy({ $0 < 128 }) else { return [w] }
        if ends("ies") { return [w, w.dropLast(3) + [0x79]] }
        if ends("sses") || ends("shes") || ends("ches") || ends("xes") || ends("zes") { return [w, w.dropLast(2)].map { Array($0) } }
        if ends("s"), !ends("ss"), !ends("us"), !ends("is") { return [w, w.dropLast()].map { Array($0) } }
        if ends("y"), let v = w.dropLast().last, !"aeiou".utf8.contains(v) { return [w, w.dropLast() + Array("ies".utf8)] }
        return [w]
    }

    private static func fit(_ t: UnsafeBufferPointer<UInt8>, _ w: Wanted) -> Double {
        var best = 0.0
        for f in w.forms where f.count <= t.count {
            let extra = t.count - f.count
            if t[0] == f[0], memcmp(t.baseAddress!, f, f.count) == 0 {
                if extra == 0 { return 1 }
                // "tax" is in "taxes" and not in "taxonomy"; a number is that number only.
                if !w.digits, w.unspaced || f.count >= 4 || (f.count == 3 && extra <= 2) { best = max(best, extra <= 3 || w.unspaced ? 0.95 : 0.8); continue }
            }
            if w.digits { if extra > 0, t[..<extra].allSatisfy({ $0 == 48 }), memcmp(t.baseAddress! + extra, f, f.count) == 0 { best = 0.95 }; continue }
            if w.unspaced || f.count >= 5, extra > 0, memmem(t.baseAddress!, t.count, f, f.count) != nil { best = max(best, w.unspaced ? 0.95 : 0.6) }
        }
        return best
    }

    /// Where the wanted words are, in the text's order; at most 4000 places.
    static func hits(_ text: [UInt8], _ wanted: [Wanted]) -> [Hit] {
        var out: [Hit] = []
        each(text) { word, from, to, whole in
            for (i, w) in wanted.enumerated() {
                let f = fit(word, w)
                guard f > 0 else { continue }
                // "GlowBeauty" comes once whole and once in its two parts: one place, the better fit.
                if let k = out.lastIndex(where: { $0.word == i }), out[k].from <= from, out[k].to >= to { out[k].fit = max(out[k].fit, f * 0.95) }
                else { out.append(Hit(word: i, from: from, to: to, fit: whole ? f : f * 0.95)) }
            }
            return out.count < 4000
        }
        return out
    }

    /// The stretch of about a line with the most of the words, the rare ones counting more.
    static func best(_ hits: [Hit], _ weights: [Double], span: Int = 150) -> (from: Int, to: Int, worth: Double) {
        var from = 0, top = (from: hits.first?.from ?? 0, to: hits.first?.to ?? 0, worth: -1.0, count: 0)
        var here = [Double](repeating: 0, count: weights.count)
        for to in hits.indices {
            while hits[to].to - hits[from].from > span, from < to { from += 1 }
            for k in here.indices { here[k] = 0 }
            for h in hits[from...to] { here[h.word] = max(here[h.word], h.fit) }
            let worth = zip(here, weights).reduce(0) { $0 + $1.0 * $1.1 }
            if worth > top.worth + 0.001 || (worth > top.worth - 0.001 && to - from + 1 > top.count) { top = (hits[from].from, hits[to].to, worth, to - from + 1) }
        }
        return (top.from, top.to, max(0, top.worth))
    }

    /// The words around a place on one line, "… like this …", at most so many letters.
    static func around(_ text: [UInt8], _ from: Int, _ to: Int, letters: Int) -> String {
        guard from <= to, to <= text.count else { return "" }
        let room = letters - 4
        // Four bytes a letter at most; cut down by letters afterwards.
        var a = max(0, from - room), b = min(text.count, to + room)
        while a > 0, a < from, text[a] & 0xC0 == 0x80 { a += 1 }
        while b < text.count, b > to, text[b] & 0xC0 == 0x80 { b -= 1 }
        func line(_ r: Range<Int>) -> [Substring] { String(decoding: text[r], as: UTF8.self).split(whereSeparator: { $0.isWhitespace }) }
        let middle = line(from..<to).joined(separator: " ")
        // Glued to the middle or a word apart?
        var before = line(a..<from), after = line(to..<b)
        let gluedLeft = from > 0 && !isSpace(text[from - 1]), gluedRight = to < text.count && !isSpace(text[to])
        // The outermost words may be cut in half.
        var cutLeft = a > 0, cutRight = b < text.count
        if cutLeft, !before.isEmpty { before.removeFirst() }
        if cutRight, !after.isEmpty { after.removeLast() }
        var out = middle, size = middle.count, l = 0, r = 0
        var left = "", right = ""
        while true {
            // A little more of what follows than of what comes before, by turns.
            var grew = false
            if l < before.count, l <= r || r >= after.count {
                let w = before[before.count - 1 - l]
                if size + w.count + 1 <= room { left = w + (l == 0 && gluedLeft ? "" : " ") + left; size += w.count + 1; l += 1; grew = true }
            }
            if r < after.count {
                let w = after[r]
                if size + w.count + 1 <= room { right += (r == 0 && gluedRight ? "" : " ") + w; size += w.count + 1; r += 1; grew = true }
            }
            if !grew { break }
        }
        cutLeft = cutLeft || l < before.count
        cutRight = cutRight || r < after.count
        out = (cutLeft ? "… " : "") + left + middle + right + (cutRight ? " …" : "")
        return ReaderText.clip(out, letters)
    }
    private static func isSpace(_ b: UInt8) -> Bool { b == 32 || (9...13).contains(b) }

    // MARK: Bytes to plain words

    /// Letters with an accent or of another alphabet as the plain ones they stand for ("É" → "e", "ß" → "ss").
    private static let plain: [UInt32: [UInt8]] = {
        var t: [UInt32: [UInt8]] = [:]
        for v in Array(UInt32(0xC0)...0x24F) + Array(UInt32(0x370)...0x52F) + Array(UInt32(0x1E00)...0x1EFF) {
            guard let u = Unicode.Scalar(v), u.properties.isAlphabetic else { continue }
            let s = String(u)
            let latin = v < 0x370 || v >= 0x1E00 ? s.applyingTransform(StringTransform("Latin-ASCII"), reverse: false) ?? s : s
            t[v] = Array(latin.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased().utf8)
        }
        return t
    }()

    /// Every word, folded to plain small letters, with where it is. A word made of parts ("GlowBeauty", "INV1207")
    /// comes whole first, then part by part (whole = false). body returns false to stop.
    static func each(_ text: [UInt8], _ body: (UnsafeBufferPointer<UInt8>, Int, Int, Bool) -> Bool) {
        var fold: [UInt8] = []
        fold.reserveCapacity(256)
        var parts: [(fold: Int, at: Int)] = []      // where parts begin, in the folded word and in the text
        var from = 0, i = 0, last = 0               // last: 0 none, 1 small letter, 2 capital, 3 digit, 4 other writing
        let n = text.count
        text.withUnsafeBufferPointer { t in
            func give(_ to: Int) -> Bool {
                defer { fold.removeAll(keepingCapacity: true); parts.removeAll(keepingCapacity: true); last = 0 }
                guard !fold.isEmpty else { return true }
                return fold.withUnsafeBufferPointer { f in
                    guard body(f, from, to, true) else { return false }
                    guard !parts.isEmpty else { return true }
                    var a = (fold: 0, at: from)
                    for p in parts + [(f.count, to)] {
                        if p.fold > a.fold, !body(UnsafeBufferPointer(rebasing: f[a.fold..<p.fold]), a.at, p.at, false) { return false }
                        a = p
                    }
                    return true
                }
            }
            func add(_ kind: Int) {
                if fold.isEmpty { from = i }
                else if parts.count < 16, (last == 1 && kind == 2) || (last == 3) != (kind == 3) { parts.append((fold.count, i)) }
                last = kind
            }
            while i < n {
                let c = t[i]
                if c < 128 {
                    if c >= 97 && c <= 122 { add(1); fold.append(c) }
                    else if c >= 65 && c <= 90 { add(2); fold.append(c | 32) }
                    else if c >= 48 && c <= 57 { add(3); fold.append(c) }
                    else if !give(i) { return }
                    i += 1
                    // Nobody's word is this long: packed data in a text file.
                    if fold.count > 400, !give(i) { return }
                    continue
                }
                let size = c >= 0xF0 ? 4 : c >= 0xE0 ? 3 : 2
                guard c >= 0xC2, i + size <= n else { if !give(i) { return }; i += 1; continue }
                var v = UInt32(c) & (size == 2 ? 0x1F : size == 3 ? 0x0F : 0x07)
                for k in 1..<size { v = v << 6 | UInt32(t[i + k] & 0x3F) }
                if (0x300...0x36F).contains(v) || (0x64B...0x65F).contains(v) || v == 0x200C || v == 0x200D { /* an accent of its own: the letter alone counts */ }
                else if let p = plain[v] { add(1); fold.append(contentsOf: p) }
                else if let u = Unicode.Scalar(v), u.properties.isAlphabetic || u.properties.numericType != nil { add(4); fold.append(contentsOf: t[i..<(i + size)]) }
                else if !give(i) { return }
                i += size
                if fold.count > 400, !give(i) { return }
            }
            _ = give(n)
        }
    }
}
