// Finds a person's files by name, kind, folder and time in a few thousandths of a second (23 Dec 2026).
//
// Everything is looked up in the list FileIndex keeps in memory. First: which files are all of what was asked?
// When there is none: which come closest, by a name that is nearly it or by letting go of the kind, the folder
// or the time (and saying so), so the person can be asked "did you mean one of these?" instead of being told no.

import CoreServices
import Darwin
import Foundation
import VeloDiveShared

public final class FileFinder {
    public static let shared = FileFinder(store: Paths.appSupport.appendingPathComponent("files.index"))

    let index: FileIndex
    /// Off only for made-up lists in tests.
    var looksAtDisk = true

    /// Cloud disks and other disks: not in the list, asked of macOS's own search when nothing in the list fits.
    let elsewhere: () -> [String]

    /// `roots`: the folders to cover; the home folder and /Users/Shared unless said otherwise.
    public init(store: URL, roots: [String]? = nil, elsewhere: [String]? = nil) {
        index = FileIndex(store: store, roots: roots)
        self.elsewhere = { elsewhere ?? (roots == nil ? FileFinder.otherDisks() : []) }
    }

    private static func otherDisks() -> [String] {
        let library = NSHomeDirectory() + "/Library/"
        let disks = (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []).map(\.path).filter { $0.hasPrefix("/Volumes/") }
        return [library + "Mobile Documents/com~apple~CloudDocs", library + "CloudStorage"] + disks
    }

    /// Loads the saved list and catches up, or makes it for the first time, in the background. Any thread, returns
    /// at once, safe to call twice. false: Desktop, Documents and Downloads are not touched (macOS would ask the
    /// person); call again with true to add them.
    public func start(allFolders: Bool) { index.start(allFolders: allFolders) }

    /// Saves and stops watching. Waits for that, 2 seconds at most.
    public func stop() { index.stop() }

    /// Throws the list away, on the disk too. Waits for it, 2 seconds at most.
    public func forget() { index.forget() }

    /// finished = false: the list is still being made for the first time.
    public var status: (ready: Bool, count: Int, finished: Bool) { index.status }

    /// Waits at most this long for a first list to hold something. Not on the main thread.
    public func waitUntilUsable(seconds: Double) -> Bool {
        let until = nowMillis() + seconds * 1000
        while true {
            let s = status
            if s.finished || s.count >= 500 { return true }
            if nowMillis() >= until { return s.count > 0 }
            usleep(20_000)
        }
    }

    // MARK: Searching

    public func search(_ s: FileSearch) -> FileFindings {
        let t0 = nowMillis()
        var out = FileFindings()
        guard let sight = index.sight() else { out.unfinished = true; return out }
        out.unfinished = !sight.finished
        // "My latest file" says nothing else about it.
        guard !s.isEmpty || s.newest else { return out }
        let hunt = Hunt(s, sight)
        // Until the first list is whole, macOS's own search may know a file it doesn't have yet.
        let spotlight = sight.finished || !looksAtDisk ? nil : Spotlight(s, under: index.roots)
        var others: Spotlight?

        var found = hunt.exact()
        if let more = spotlight?.paths(until: t0 + 300), !more.isEmpty {
            let extra = index.missing(more).compactMap { hunt.judge($0) }
            extra.forEach { found.add($0) }
            found.cut()
        }
        var finished = sight.finished
        if found.picks.isEmpty, looksAtDisk {
            let places = elsewhere()
            others = places.isEmpty ? nil : Spotlight(s, under: places)
            let paths = others?.paths(until: nowMillis() + 250) ?? []
            paths.compactMap { hunt.judge($0) }.forEach { found.add($0) }
            found.cut()
            if paths.count >= Spotlight.most { finished = false }
        }
        out.fits = !found.picks.isEmpty
        if out.fits {
            let (files, gone) = present(found.picks, hunt, most: s.isEmpty ? min(s.limit, 12) : s.limit)
            // "My recent files" are the last dozen, not all 280,000 in that order.
            out.total = s.isEmpty ? files.count : max(files.count, found.total - gone)
            out.fits = !files.isEmpty
            out.files = files.map(\.file)
            out.whole = files.first?.pick.whole ?? false
            out.holds = files.first?.pick.holds ?? false
            out.clear = hunt.isClear(files, total: out.total, latest: found.latest, finished: finished)
        }
        if !out.fits {
            // A dozen to choose from is plenty when none of them is it.
            let (files, _) = present(hunt.closest(), hunt, most: min(s.limit, 12))
            out.files = files.map(\.file)
            out.total = files.count
            if let first = files.first { out.letGo = hunt.letGo(first.pick) }
        }
        out.millis = nowMillis() - t0
        Log.debug("search: \(s.words.count) words, \(out.total) \(out.fits ? "fit" : "close") of \(sight.names) in \(String(format: "%.1f", out.millis)) ms", "files")
        return out
    }

    /// All files that fit the search's kind, ending, folder and time whatever they are called, newest first, at
    /// most `max` (for looking inside them). When there are more, a person's own come before a program's.
    public func candidates(_ s: FileSearch, max: Int) -> [FoundFile] {
        guard max > 0, let sight = index.sight() else { return [] }
        var bare = s
        bare.words = []; bare.others = []; bare.about = []; bare.startsWith = false; bare.limit = max
        // (Also in a folder called nearly that: someone looks through them and chooses.)
        let hunt = Hunt(bare, sight, nearFolders: true)
        return present(hunt.exact(most: max).picks, hunt, most: max).files.map(\.file).sorted { Swift.max($0.changed, $0.made) > Swift.max($1.changed, $1.made) }
    }

    /// Is there a file or folder with exactly this name (with or without its ending)? Without an ending only a
    /// person's own files count: every programmer's Mac has a terminal.ts and a slack.svg somewhere.
    public func knows(name: String) -> Bool {
        guard let sight = index.sight() else { return false }
        return Hunt(FileSearch(), sight).has(name)
    }

    /// The files themselves: still there, with their size. What isn't there any more is left out, and its folder
    /// looked at again.
    private func present(_ picks: [Pick], _ hunt: Hunt, most: Int) -> (files: [(file: FoundFile, pick: Pick)], gone: Int) {
        var out: [(FoundFile, Pick)] = [], gone: [String] = [], folders: [UInt32: String?] = [:]
        let before = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        defer { _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, Swift.max(0, before)) }
        for pick in picks where out.count < most {
            var file: FoundFile
            if let p = pick.path { file = FoundFile(path: p, isFolder: pick.isFolder, changed: pick.changed, made: pick.made) } else {
                let s = hunt.sight.store, i = pick.line, up = s.above[i]
                let folder = folders[up] ?? s.path(folder: Int(up), roots: index.roots)
                folders[up] = .some(folder)
                guard let f = folder else { continue }
                let (p, n) = s.name(i)
                file = FoundFile(path: f + "/" + String(decoding: UnsafeBufferPointer(start: p, count: n), as: UTF8.self),
                                 isFolder: s.flags[i] & NameStore.Flag.folder != 0, changed: Double(s.changed[i]), made: Double(s.made[i]))
            }
            file.fit = min(1, pick.fit)
            if looksAtDisk {
                var st = stat()
                if lstat(file.path, &st) != 0 {
                    // Only "no such file" means it is gone: macOS may also not let us look.
                    if errno == ENOENT || errno == ENOTDIR { gone.append(file.path); continue }
                } else {
                    if st.st_mode & S_IFMT != S_IFDIR { file.bytes = Int64(st.st_size) }
                    file.changed = Double(st.st_mtimespec.tv_sec); file.made = Double(st.st_birthtimespec.tv_sec)
                }
            }
            file.madeThen = hunt.madeThen(file)
            out.append((file, pick))
        }
        if !gone.isEmpty { index.doubt(gone) }
        return (out, gone.count)
    }
}

// MARK: - One search

/// One file that may be it.
struct Pick {
    var line = 0
    /// Best first, by this.
    var key = 0.0
    /// For the newest: where it would stand if every name that fits held the words equally well.
    var when = 0.0
    var fit = 0.0
    /// What was asked for and isn't so (Hunt.Miss).
    var misses: UInt8 = 0
    /// Every word is a whole word of the name or of a folder it is in; or at least hardly there by chance.
    var whole = true, holds = true
    /// The month or year asked for is in its name.
    var named = false
    /// Spotlight's finds have no line in the list.
    var path: String?, isFolder = false, changed = 0.0, made = 0.0
}

final class Hunt {
    enum Miss { static let kind: UInt8 = 1, folder: UInt8 = 2, time: UInt8 = 4 }

    let sight: FileIndex.Sight
    private let s: FileSearch, list: NameStore, q: NameQuery
    private let now = Date().timeIntervalSince1970
    // The filter
    private var kinds: UInt16 = 0, endings: [[UInt8]] = [], endingKinds: UInt16 = 0
    private let from: Double, until: Double, timed: Bool, nameTime: NameTime?
    /// For every folder: the words (by bit) it or one above it is called; and whether it is in the folders asked
    /// for: 0 no, 1 by a name nearly like it, 2 yes, 3 in the Desktop, Documents, Downloads … itself.
    private var carried: [UInt32] = [], carriedByAny: UInt32 = 0
    private var inside: [UInt8] = [], insideEach: [[UInt8]] = []
    /// A folder with a name nearly like the one that was said will do.
    private let nearFolders: Bool

    init(_ s: FileSearch, _ sight: FileIndex.Sight, nearFolders: Bool = false) {
        self.s = s; self.sight = sight; list = sight.store; q = NameQuery(s)
        from = s.from ?? -Double.infinity; until = s.until ?? Double.infinity
        timed = s.from != nil || s.until != nil
        nameTime = NameTime(from: s.from, until: s.until, words: s.words, now: now)
        self.nearFolders = nearFolders
        func bit(_ k: FileKind) -> UInt16 { 1 << UInt16(FileKind.allCases.firstIndex(of: k) ?? 0) }
        endings = s.endings.map { Array($0.lowercased().utf8) }.filter { !$0.isEmpty }
        if endings.isEmpty { for k in s.kinds { kinds |= bit(k) } } else { for e in s.endings { endingKinds |= bit(FileKind.of(ending: e)) } }
        readFolders()
    }

    private var asksKind: Bool { kinds != 0 || !endings.isEmpty }
    private var hasWords: Bool { !q.groups.isEmpty }

    // MARK: The folders first

    private func readFolders() {
        let n = sight.folders
        guard hasWords || q.about != nil || !q.folders.isEmpty else { return }
        let m = NameMatcher(q), top = min(q.wordCount, 32)
        // Which words are a folder's own name? (Whole words only.)
        // (Two letters are in too many folders by chance: "id" in live-caller-id-spike.)
        let short = (0..<top).reduce(UInt32(0)) { $0 | (q.forms[q.words[$1].form].n < 3 && !q.words[$1].number ? 1 << UInt32($1) : 0) }
        let watched = ~short & ((q.groups.contains { $0.startsWith } ? 0 : q.groups.reduce(0) { $0 | $1.bits }) | (q.about?.bits ?? 0))
        carried = [UInt32](repeating: 0, count: n)
        insideEach = q.folders.map { _ in [UInt8](repeating: 0, count: n) }
        for f in 0..<n where list.fPlace[f] != 0 && list.fAbove[f] != NameStore.none {
            let i = Int(list.fName[f]), bits = list.mask[i]
            var taken = false
            for k in 0..<top where watched & (1 << UInt32(k)) != 0 && bits & q.words[k].mask == q.words[k].mask {
                if !taken { list.take(i, m.parts); taken = true }
                if m.has(k) { carried[f] |= 1 << UInt32(k) }
            }
            for (j, g) in q.folders.enumerated() where (g.from..<g.from + g.count).allSatisfy({ bits & q.words[$0].mask == q.words[$0].mask }) {
                if !taken { list.take(i, m.parts); taken = true }
                guard m.fit(g) > 0, m.quality >= 0.7 else { continue }
                // "Tax" is only nearly Taxi.
                guard m.whole else { insideEach[j][f] = 1; continue }
                let first = list.fAbove[Int(list.fAbove[f])] == NameStore.none && list.fAbove[f] == 0
                insideEach[j][f] = first && m.quality >= 0.95 && m.parts.words == g.count ? 3 : 2
            }
        }
        for (j, g) in q.folders.enumerated() where !insideEach[j].contains(where: { $0 > 0 }) {
            // No folder is called that: one that is called nearly that.
            for f in 0..<n where list.fPlace[f] != 0 && list.fAbove[f] != NameStore.none {
                let i = Int(list.fName[f]), bits = list.mask[i]
                guard (g.from..<g.from + g.count).allSatisfy({ NameMatcher.maybe(q.words[$0], q.forms[q.words[$0].form].n, bits) }) else { continue }
                list.take(i, m.parts)
                if m.near(g) >= 0.5 { insideEach[j][f] = 1 }
            }
        }
        // What is true of a folder is true of all in it.
        carried.withUnsafeMutableBufferPointer { c in list.eachFolder(n) { f, up in if up >= 0 { c[f] |= c[up] } } }
        for f in carried { carriedByAny |= f }
        for j in insideEach.indices {
            insideEach[j].withUnsafeMutableBufferPointer { v in list.eachFolder(n) { f, up in if up >= 0, v[up] > v[f] { v[f] = v[up] } } }
        }
        guard let one = insideEach.first else { return }
        inside = one
        for other in insideEach.dropFirst() { for f in 0..<n { inside[f] = min(inside[f], other[f]) } }
    }

    // MARK: What was asked besides the name

    @inline(__always) private func misses(_ i: Int) -> UInt8 {
        var m: UInt8 = 0
        if kinds != 0 { if kinds & (1 << UInt16(list.flags[i] & NameStore.Flag.kind)) == 0 { m |= Miss.kind } }
        else if !endings.isEmpty, !hasEnding(i) { m |= Miss.kind }
        if !inside.isEmpty, inside[Int(list.above[i])] < (nearFolders ? 1 : 2) { m |= Miss.folder }
        if timed, !inTime(Double(list.changed[i])), !inTime(Double(list.made[i])) { m |= Miss.time }
        return m
    }

    @inline(__always) private func inTime(_ t: Double) -> Bool { t > 0 && t >= from && t < until }

    /// A time was asked for, and it was made then but not changed then.
    func madeThen(_ f: FoundFile) -> Bool { timed && inTime(f.made) && !inTime(f.changed) }

    /// The month or year asked for is in its name (which is in `m`): that counts as much as its dates.
    @inline(__always) private func named(_ i: Int, _ m: NameMatcher) -> Bool {
        guard let t = nameTime, t.maybe(list.mask[i]) else { return false }
        return t.says(m.parts, changed: Double(list.changed[i]), made: Double(list.made[i])) == .this
    }

    /// Only the file's dates are in the time asked for: its name says another month or year.
    private func namesAnother(_ f: FoundFile) -> Bool {
        guard let t = nameTime else { return false }
        let parts = NameParts()
        parts.take(name: f.name, folder: f.isFolder)
        return t.says(parts, changed: f.changed, made: f.made) == .another
    }

    private func hasEnding(_ i: Int) -> Bool {
        guard list.flags[i] & NameStore.Flag.folder == 0 else { return false }
        let (p, n) = list.name(i)
        return endings.contains { e in
            guard n > e.count + 1, p[n - e.count - 1] == 46 else { return false }
            for k in 0..<e.count { let b = p[n - e.count + k]; if (b >= 65 && b <= 90 ? b + 32 : b) != e[k] { return false } }
            return true
        }
    }

    /// The nearer the kind, the smaller the loss: another picture for a PNG, not a sound.
    private func loss(_ i: Int, _ m: UInt8) -> Double {
        var v = 1.0
        if m & Miss.kind != 0 { v *= endingKinds & (1 << UInt16(list.flags[i] & NameStore.Flag.kind)) != 0 ? 0.95 : 0.9 }
        if m & Miss.folder != 0 { v *= isNear(i) ? 0.95 : 0.89 }
        if m & Miss.time != 0 { v *= 0.87 }
        return v
    }

    /// It is in a folder called nearly what was said.
    @inline(__always) private func isNear(_ i: Int) -> Bool { !inside.isEmpty && inside[Int(list.above[i])] == 1 }

    /// How likely this is something the person made or got and would ask for, 0...1, and whether it is one of
    /// the thousands of files that programs leave everywhere.
    private func worth(_ i: Int) -> (Double, noise: Bool) {
        let f = Int(list.above[i]), kind = list.kind(i), project = list.fMarks[f] & NameStore.Mark.inProject != 0
        // Deep inside a project even the texts are the program's.
        var noise = list.fPlace[f] < (project && !asksKind ? 140 : 100)
        var v: Double
        switch kind {
        case .pdf, .document, .spreadsheet, .presentation: v = 1
        case .video, .folder: v = 0.85
        case .image, .audio: v = project ? 0.4 : 0.85
        case .archive, .app: v = 0.75
        case .code: v = 0.15; if !asksKind { noise = true }
        case .other: v = 0.35; if project, !asksKind { noise = true }
        }
        if asksKind { v = 1 }
        if kind == .image, project, !hasWords { noise = true }
        if kind == .folder, list.folder(i) == NameStore.none { noise = true }
        let days = max(0, now - newestDate(i)) / 86400
        let all = 0.45 * Double(list.fPlace[f]) / 255 + 0.35 * v + 0.2 / (1 + days / 60)
        return (noise ? all * 0.35 : all, noise)
    }

    /// Changed or made, whichever is later (but not in the future: a wrong clock).
    @inline(__always) private func newestDate(_ i: Int) -> Double {
        let a = Double(max(list.changed[i], list.made[i]))
        return a > now + 86400 ? Double(min(list.changed[i], list.made[i])) : a
    }

    // MARK: Going through the names

    /// Keeps the best few of any number.
    struct Best {
        let most: Int
        private(set) var picks: [Pick] = []
        private(set) var total = 0
        /// The highest Pick.when of all, also of those not kept.
        private(set) var latest = -Double.infinity
        private var floor = -Double.infinity
        init(_ most: Int) { self.most = most }
        mutating func add(_ p: Pick) {
            total += 1
            if p.when > latest { latest = p.when }
            guard p.key >= floor else { return }
            picks.append(p)
            if picks.count >= most * 4 { cut() }
        }
        mutating func cut() {
            // The same question always gets the same answer, also when two are equally good.
            picks.sort { $0.key != $1.key ? $0.key > $1.key : $0.line < $1.line }
            if picks.count > most { picks.removeLast(picks.count - most); floor = picks[most - 1].key }
        }
        mutating func add(all b: Best) { total += b.total; picks += b.picks; latest = max(latest, b.latest) }
    }

    /// The whole list in pieces, on as many threads as help. Small pieces: half of a Mac's cores are slow ones, and
    /// the last piece is what one waits for.
    private func sweep(most: Int, _ body: (Range<Int>, NameMatcher, inout Best) -> Void) -> Best {
        let n = sight.names, piece = 8192, pieces = (n + piece - 1) / piece
        var all = Best(most)
        let lock = NSLock()
        func run(_ k: Int) {
            var mine = Best(most)
            body(k * piece..<min(n, (k + 1) * piece), NameMatcher(q), &mine)
            lock.lock(); all.add(all: mine); lock.unlock()
        }
        if pieces == 1 { run(0) } else if pieces > 1 { DispatchQueue.concurrentPerform(iterations: pieces, execute: run) }
        all.cut()
        return all
    }

    @inline(__always) private func isThere(_ i: Int) -> Bool {
        let a = Int(list.above[i])
        return list.flags[i] & NameStore.Flag.gone == 0 && a < sight.folders && list.fPlace[a] != 0
    }

    /// Spare ones, for those that turn out to be gone.
    private static let spare = 40

    /// The files that are all of what was asked, best first, and how many there are.
    func exact(most: Int? = nil) -> Best {
        let most = (most ?? s.limit) + Hunt.spare
        return hasWords ? sweep(most: most, byName) : sweep(most: most) { r, m, best in self.byRest(r, m, letting: 0, &best) }
    }

    private func byName(_ r: Range<Int>, _ m: NameMatcher, _ best: inout Best) {
        let words = q.words, mask = list.mask, loose = looseWords()
        q.groups.withUnsafeBufferPointer { groups in
            for i in r {
                let bits = mask[i]
                var maybe = false
                for g in groups {
                    var missing: UInt32 = 0
                    for k in g.from..<g.from + g.count where bits & words[k].mask != words[k].mask { missing |= 1 << UInt32(k) }
                    if missing == 0 || (missing & ~loose == 0 && missing != g.bits) { maybe = true; break }
                }
                guard maybe, isThere(i) else { continue }
                let miss = misses(i)
                guard miss == 0 || miss == Miss.time && nameTime?.maybe(bits) == true else { continue }
                list.take(i, m.parts)
                m.kind = kindBit(i)
                let f = fit(m, groups, Int(list.above[i]))
                guard f.fit > 0 else { continue }
                let named = self.named(i, m)
                guard miss == 0 || named else { continue }
                best.add(rank(i, f, named, helps(i, m)))
            }
        }
    }

    /// Words that need not be in the name itself: a folder above may be called that, or it is the file's ending.
    private func looseWords() -> UInt32 {
        var b = q.groups.contains { $0.startsWith } ? 0 : carriedByAny
        for k in 0..<min(q.wordCount, 32) where q.words[k].ending || q.words[k].kinds != 0 { b |= 1 << UInt32(k) }
        return b
    }

    @inline(__always) private func kindBit(_ i: Int) -> UInt16 { 1 << UInt16(list.flags[i] & NameStore.Flag.kind) }

    /// How a name fits, by the words themselves or another word for the same. Something else that is often called
    /// that only counts when those are not there: then the name doesn't have the words.
    /// far: not even that is a word of its own there ("billing" for invoice).
    private struct Fit { var fit = 0.0, whole = false, holds = false, loose = false, far = false }
    @inline(__always) private func fit(_ m: NameMatcher, _ groups: UnsafeBufferPointer<NameQuery.Group>, _ folder: Int) -> Fit {
        var f = Fit()
        for g in groups {
            if g.loose, f.fit > 0 { break }
            let v = m.fit(g, above: g.startsWith || folder < 0 ? 0 : carried[folder]) * g.worth
            guard v > 0 else { continue }
            f.fit = max(f.fit, v)
            if g.loose { f.loose = true; f.far = !m.whole } else { f.whole = f.whole || m.whole; f.holds = f.holds || m.holds }
        }
        return f
    }

    /// Where a file that fits stands among the others that do. named: the month asked for is in its name.
    private func rank(_ i: Int, _ f: Fit, _ named: Bool, _ help: Double) -> Pick {
        let (worth, noise) = worth(i)
        let near = inside.isEmpty ? 0.0 : inside[Int(list.above[i])] == 3 ? 1.0 : 0.0
        var p = Pick(line: i, fit: f.fit, whole: f.whole, holds: f.whole || f.holds, named: named)
        guard s.newest else { p.key = f.fit + 0.22 * worth + 0.15 * near + (named ? 1 : 0) - (f.loose ? 1 : 0) + help; return p }
        // The newest that is properly called that; not the folder it is in, nor a program's file.
        let own = noise || list.flags[i] & NameStore.Flag.folder != 0 && kinds == 0 ? 0.0 : 1.0
        let when = near * 4e10 + own * 1e10 + newestDate(i) + help
        p.key = when + (f.holds ? 2e10 : 0)
        p.when = f.far ? 0 : when
        return p
    }

    /// "It's for the beauty client": a name or folder that has such a word comes first.
    private func helps(_ i: Int, _ m: NameMatcher) -> Double {
        guard let a = q.about else { return 0 }
        var n = 0
        for k in a.from..<min(a.from + a.count, 32) where carried[Int(list.above[i])] & (1 << UInt32(k)) != 0 || m.has(k) { n += 1 }
        return Double(n) / Double(a.count) * (s.newest ? 5e9 : 0.12)
    }

    /// No name was said: everything of this kind, folder and time, newest first; programs' files after the person's.
    private func byRest(_ r: Range<Int>, _ n: NameMatcher, letting let_go: UInt8, _ best: inout Best) {
        let folderBit: UInt16 = 1 << UInt16(NameStore.folderKind), mask = list.mask, time = nameTime
        for i in r {
            if list.flags[i] & NameStore.Flag.folder != 0, kinds & folderBit == 0 { continue }
            guard isThere(i) else { continue }
            var m = misses(i), isNamed = false
            if let t = time, m & ~let_go & ~Miss.time == 0, t.maybe(mask[i]) {
                list.take(i, n.parts)
                isNamed = named(i, n)
                if isNamed { m &= ~Miss.time }
            }
            guard m & ~let_go == 0, let_go == 0 || m == let_go else { continue }
            let (_, noise) = worth(i)
            var key = newestDate(i)
            if m & Miss.time != 0 {
                // Not from then: the nearest to it in time.
                let away = [Double(list.changed[i]), Double(list.made[i])].filter { $0 > 0 }.map { $0 < from ? from - $0 : $0 - until }.min() ?? 4e9
                key = 4e9 - abs(away)
            }
            if !noise { key += 1e10 }
            if isNamed, !s.newest { key += 5e9 }
            if !inside.isEmpty, inside[Int(list.above[i])] == 3 || m & Miss.folder != 0 && isNear(i) { key += 4e10 }
            if q.about != nil { list.take(i, n.parts); if helps(i, n) > 0 { key += 2e10 } }
            best.add(Pick(line: i, key: key, when: key, fit: m == 0 ? 1 : loss(i, m), misses: m))
        }
    }

    // MARK: Nothing fits

    /// What comes closest, best first. Only files that let go of no more than the first one does.
    func closest() -> [Pick] {
        guard hasWords else {
            var asked: UInt8 = 0
            if asksKind { asked |= Miss.kind }
            if !q.folders.isEmpty { asked |= Miss.folder }
            if timed { asked |= Miss.time }
            // One thing at a time, the place before the time before the kind; then two.
            for m in [Miss.folder, Miss.time, Miss.kind, Miss.folder | Miss.time, Miss.kind | Miss.folder, Miss.kind | Miss.time] where m & ~asked == 0 && m != asked {
                let b = sweep(most: 12 + Hunt.spare) { r, n, best in self.byRest(r, n, letting: m, &best) }
                guard let first = b.picks.first else { continue }
                // All in the folder that was nearly said, when there are any.
                return m & Miss.folder != 0 && isNear(first.line) ? b.picks.filter { isNear($0.line) } : b.picks
            }
            return []
        }
        weigh()
        let b = sweep(most: 200, byLikeness)
        guard let first = b.picks.first else { return [] }
        // (0.72: below that the first is so much closer that the others only distract.)
        return b.picks.filter { $0.misses & ~first.misses == 0 && $0.fit >= 0.72 * first.fit }
    }

    /// A word that thousands of files have says little, a rare one much. (Counted in every fourth name.)
    private func weigh() {
        guard q.groups.contains(where: { $0.count > 1 }) else { return }
        let top = min(q.wordCount, 32), lock = NSLock()
        var counts = [Int](repeating: 0, count: top)
        _ = sweep(most: 1) { r, m, _ in
            var mine = [Int](repeating: 0, count: top)
            for i in stride(from: r.lowerBound, to: r.upperBound, by: 4) {
                var taken = false
                for k in 0..<top where list.mask[i] & q.words[k].mask == q.words[k].mask {
                    if !taken { guard isThere(i) else { break }; list.take(i, m.parts); taken = true }
                    if m.has(k) { mine[k] += 1 }
                }
            }
            lock.lock(); for k in 0..<top { counts[k] += mine[k] }; lock.unlock()
        }
        for k in 0..<top {
            let letters = q.forms[q.words[k].form].n
            q.words[k].weight = (1 - min(0.4, 0.08 * log10(1 + 4 * Double(counts[k])))) * (letters >= 3 ? 1 : letters == 2 ? 0.85 : 0.5)
            // "The picture id card": the name counts, what kind of thing it is much less.
            if q.words[k].kinds != 0 { q.words[k].weight *= 0.35 }
        }
    }

    private func byLikeness(_ r: Range<Int>, _ m: NameMatcher, _ best: inout Best) {
        let words = q.words, mask = list.mask, forms = q.forms, loose = looseWords()
        let totals = q.groups.map { g in (g.from..<g.from + g.count).reduce(0.0) { $0 + words[$1].weight } }
        // What is less than most of the best so far is not shown in the end: no need to look closely.
        var enough = NameMatcher.least
        let alike = (0..<q.wordCount).map { words[$0].weight * NameMatcher.mostForAlike(forms[words[$0].form].n) }
        q.groups.withUnsafeBufferPointer { groups in
            for i in r {
                let bits = mask[i]
                var maybe = false
                for (j, g) in groups.enumerated() {
                    var some = 0.0
                    for k in g.from..<g.from + g.count {
                        if bits & words[k].whole == words[k].whole || loose & (1 << UInt32(k)) != 0 { some += words[k].weight }
                        else if NameMatcher.maybe(words[k], forms[words[k].form].n, bits) { some += alike[k] }
                    }
                    if some >= enough * totals[j] { maybe = true; break }
                }
                guard maybe, isThere(i) else { continue }
                list.take(i, m.parts)
                m.kind = kindBit(i)
                let up = Int(list.above[i])
                // (Without a kind, folder or time to let go of, exact() has seen that no name fits.)
                var name = asksKind || timed || !inside.isEmpty ? fit(m, groups, up).fit : 0
                if name > 0 { name = 0.86 + 0.14 * name } else {
                    for g in groups { name = max(name, m.near(g, above: g.startsWith ? 0 : carried[up], bits: bits)) }
                    guard name >= NameMatcher.least else { continue }
                    name *= 0.86
                }
                var miss = misses(i), better = 0.0
                if named(i, m) { miss &= ~Miss.time; better = 0.1 }
                if miss & Miss.folder != 0, isNear(i) { better += 0.1 }
                let close = name * loss(i, miss)
                enough = max(enough, 0.72 * close / 0.86)
                best.add(Pick(line: i, key: close + 0.16 * worth(i).0 + better + helps(i, m) * (s.newest ? 0 : 0.5), fit: close, misses: miss))
            }
        }
    }

    /// Something from Spotlight, held against the same search. nil: it isn't what was asked.
    func judge(_ path: String) -> Pick? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        let name = (path as NSString).lastPathComponent, isFolder = st.st_mode & S_IFMT == S_IFDIR
        let ending = (path as NSString).pathExtension.lowercased(), kind = isFolder ? FileKind.folder : FileKind.of(ending: ending)
        if !s.endings.isEmpty { guard s.endings.contains(ending) else { return nil } } else if !s.kinds.isEmpty, !s.kinds.contains(kind) { return nil }
        let changed = Double(st.st_mtimespec.tv_sec), made = Double(st.st_birthtimespec.tv_sec)
        let m = NameMatcher(q), steps = FoundFile(path: path).folders
        for g in q.folders {
            guard steps.contains(where: { m.parts.take(text: $0); return m.fit(g) > 0 && m.whole }) else { return nil }
        }
        m.parts.take(name: name, folder: isFolder)
        m.kind = 1 << UInt16(FileKind.allCases.firstIndex(of: kind) ?? 0)
        let named = nameTime?.says(m.parts, changed: changed, made: made) == .this
        if timed, !inTime(changed), !inTime(made), !named { return nil }
        let f = q.groups.withUnsafeBufferPointer { fit(m, $0, -1) }
        guard f.fit > 0 else { return nil }
        var p = Pick(key: f.fit + 0.15 + (named ? 1 : 0) - (f.loose ? 1 : 0), fit: f.fit, whole: f.whole, holds: f.whole || f.holds, named: named, path: path, isFolder: isFolder, changed: changed, made: made)
        if s.newest { p.when = 1e10 + max(changed, made); p.key = p.when + (f.holds ? 2e10 : 0) }
        return p
    }

    /// Exactly this name, for `knows`.
    func has(_ name: String) -> Bool {
        let q = NameQuery(name: name)
        guard let g = q.groups.first else { return false }
        // "budget.xlsx" may be any file; "budget" one of the person's own.
        let ending = (name as NSString).pathExtension, named = FileKind.of(ending: ending) != .other
        let stem = named ? NameQuery(name: (name as NSString).deletingPathExtension) : q
        let must = (0..<stem.wordCount).reduce(UInt64(0)) { $0 | stem.words[$1].whole }
        let lock = NSLock()
        var yes = false
        let n = sight.names, piece = 16384
        DispatchQueue.concurrentPerform(iterations: (n + piece - 1) / piece) { k in
            let m = NameMatcher(q)
            for i in k * piece..<min(n, (k + 1) * piece) where list.mask[i] & must == must && isThere(i) {
                list.take(i, m.parts)
                guard m.isExactly(g), named || !worth(i).noise else { continue }
                lock.lock(); yes = true; lock.unlock()
                return
            }
        }
        return yes
    }

    // MARK: What to say about it

    /// The first one is it, and nothing else could be meant.
    /// `latest`: the highest `when` of all that fit, not only of those in `f`.
    func isClear(_ f: [(file: FoundFile, pick: Pick)], total: Int, latest: Double, finished: Bool) -> Bool {
        // "Taxi receipt" isn't clearly "the tax file", nor is the payslip that says September October's.
        guard let a = f.first, a.pick.whole, !namesAnother(a.file) else { return false }
        // "My last two screenshots": all of them, not the first.
        if s.limit != 1, s.limit != FileSearch().limit, total > 1 { return false }
        // The newest of a list that isn't whole may be an old one. Nor is it clear when a newer one fits less well.
        if s.newest { return finished && a.pick.fit >= 0.74 && a.pick.when >= latest && (f.count < 2 || f[1].pick.when < a.pick.when) }
        // No name was said: only when there is just one.
        if s.words.isEmpty, s.others.isEmpty { return total == 1 && finished }
        let exact = a.pick.fit >= 0.97
        guard f.count > 1 else { return total == 1 && a.pick.fit >= 0.7 && (finished || exact) }
        // The same name somewhere else, or one that says October and one made in October: only the person knows which.
        let name = a.file.name.lowercased(), ahead = a.pick.key - f[1].pick.key - (a.pick.named && !f[1].pick.named ? 1 : 0)
        return exact && ahead >= 0.12 && !f.dropFirst().contains { $0.file.name.lowercased() == name }
    }

    /// What this file isn't, in the person's kind of words.
    func letGo(_ p: Pick) -> [String] {
        var out: [String] = []
        if p.misses & Miss.kind != 0 {
            out.append(endings.isEmpty ? s.kinds.map(\.word).sorted().joined(separator: " or ") : s.endings.sorted().map { $0.uppercased() }.joined(separator: " or "))
        }
        if p.misses & Miss.folder != 0 {
            let up = Int(list.above[p.line])
            // Each folder that was asked for and that this file is not in.
            for (j, g) in q.folders.enumerated() where insideEach[j][up] < 2 {
                let said = s.folders[g.said], name = said.prefix(1).uppercased() + said.dropFirst()
                if !out.contains(name) { out.append(name) }
            }
        }
        if p.misses & Miss.time != 0 { out.append(Hunt.words(from: s.from, until: s.until)) }
        return out
    }

    /// "November", "2025", "yesterday", "3 March", "3 March to 9 April", "since 3 March".
    static func words(from: Double?, until: Double?, now: Date = Date(), _ cal: Calendar = .current) -> String {
        func say(_ d: Date, _ format: String) -> String {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_GB"); f.calendar = cal; f.timeZone = cal.timeZone; f.dateFormat = format
            return f.string(from: d)
        }
        func day(_ d: Date) -> String { say(d, cal.isDate(d, equalTo: now, toGranularity: .year) ? "d MMMM" : "d MMMM yyyy") }
        guard let from = from.map({ Date(timeIntervalSince1970: $0) }) else {
            return until.map { "before " + day(Date(timeIntervalSince1970: $0)) } ?? "that time"
        }
        guard let until = until.map({ Date(timeIntervalSince1970: $0) }) else { return "since " + day(from) }
        for (unit, format) in [(Calendar.Component.year, "yyyy"), (.month, "MMMM"), (.day, "")] {
            guard let whole = cal.dateInterval(of: unit, for: from), abs(whole.start.timeIntervalSince(from)) < 2, abs(whole.end.timeIntervalSince(until)) < 2 else { continue }
            if unit == .day { return cal.isDate(from, inSameDayAs: now) ? "today" : cal.date(byAdding: .day, value: 1, to: from).map { cal.isDate($0, inSameDayAs: now) } == true ? "yesterday" : day(from) }
            // "November" is the last one there was; an older one needs its year.
            if unit == .month, now.timeIntervalSince(from) > 330 * 86400 || from > now { return say(from, "MMMM yyyy") }
            return say(from, format)
        }
        let last = until.addingTimeInterval(-1)
        return cal.isDate(from, inSameDayAs: last) ? day(from) : day(from) + " to " + day(last)
    }
}

// MARK: - macOS's own search, while the list is being made

final class Spotlight {
    private let done = DispatchSemaphore(value: 0), lock = NSLock()
    private var found: [String] = []
    /// It stops at this many: there may be more.
    static let most = 200

    /// Starts asking at once, on its own thread. nil: there is no name to ask for.
    init?(_ s: FileSearch, under roots: [String]) {
        let ways = ([s.words] + s.others).filter { !$0.isEmpty }.prefix(4).map { way in
            way.map { w in "kMDItemFSName == \"*" + w.filter { !"\"\\*?".contains($0) } + "*\"cd" }.joined(separator: " && ")
        }
        guard !ways.isEmpty else { return nil }
        let text = ways.map { "(\($0))" }.joined(separator: " || ")
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer { done.signal() }
            guard let q = MDQueryCreate(nil, text as CFString, nil, nil) else { return }
            MDQuerySetSearchScope(q, roots as CFArray, 0)
            MDQuerySetMaxCount(q, Spotlight.most)
            guard MDQueryExecute(q, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return }
            var paths: [String] = []
            for i in 0..<MDQueryGetResultCount(q) {
                guard let raw = MDQueryGetResultAtIndex(q, i) else { continue }
                let item = Unmanaged<MDItem>.fromOpaque(raw).takeUnretainedValue()
                if let p = MDItemCopyAttribute(item, kMDItemPath) as? String { paths.append(p) }
            }
            lock.lock(); found = paths; lock.unlock()
        }
    }

    /// What it has by then; an answer that comes later is not waited for.
    func paths(until: Double) -> [String] {
        _ = done.wait(timeout: .now() + max(0, until - nowMillis()) / 1000)
        lock.lock(); defer { lock.unlock() }
        return found
    }
}
