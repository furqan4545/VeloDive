// Every file name of the person's folders in one list, so that a search never has to look at the disk
// (23 Dec 2026: walking the home folder takes a minute or more, macOS's own search can be hours behind).
//
// NameStore   the list: one column for each thing kept, about 45 bytes a name in all. The columns are mapped
//             from the saved file: loading takes milliseconds and macOS can drop what nobody uses.
// Listing     one look into one folder (getattrlistbulk: names, dates and numbers of all in it in one call).
// FileIndex   makes the list the first time, keeps it fresh from macOS's own log of changes (FSEvents, also
//             of what changed while the app was closed) and saves it.
//
// Only one thread at a time changes the list (`gate`). Searches never wait for it: names are added behind the
// ones a search can see, the columns never move in memory, and what changes in place is a single number.

import CoreServices
import Darwin
import Foundation
import VeloDiveShared

// MARK: - What is left out

/// Names compared by a number made from their letters (A = a): one look instead of a String per name.
enum LeaveOut {
    static func hash(_ p: UnsafePointer<UInt8>, _ n: Int) -> UInt64 {
        var h: UInt64 = 0xCBF2_9CE4_8422_2325
        for i in 0..<n { let b = p[i]; h = (h ^ UInt64(b >= 65 && b <= 90 ? b + 32 : b)) &* 0x100_0000_01B3 }
        return h
    }
    static func set(_ names: String) -> Set<UInt64> {
        Set(names.split(separator: " ").map { let u = Array($0.utf8); return u.withUnsafeBufferPointer { hash($0.baseAddress!, $0.count) } })
    }

    /// Folders only programs use: listed by name, never looked into.
    static let programs = set("node_modules bower_components deriveddata pods carthage site-packages dist-packages __pycache__ venv virtualenv")
    /// The same, but only next to a project's own files: elsewhere these are ordinary words.
    static let programsInProject = set("target obj vendor coverage")
    /// A folder with one of these in it is a programmer's project.
    static let projectSigns = set(".git .hg .svn package.json package.swift cargo.toml go.mod pom.xml build.gradle build.gradle.kts cmakelists.txt makefile gemfile composer.json pubspec.yaml pyproject.toml requirements.txt setup.py tsconfig.json")
    /// Folders macOS shows as one file. The media libraries are among them: opening those raises privacy questions.
    static let packages = set("app appex framework bundle plugin kext xpc prefpane qlgenerator saver photoslibrary photolibrary aplibrary musiclibrary tvlibrary theater imovielibrary fcpbundle fcpxmld logicx band garageband xcodeproj xcworkspace xcarchive playground xcassets xcframework dsym mlpackage mlmodelc rtfd pages numbers key sparsebundle backupbundle workflow action scptd download noindex pkg mpkg docc sketch graffle oo3 dtbase2 scriv lrdata lrlibrary cocatalog")
    /// Places nobody keeps things in.
    static let clutter = set("cache caches tmp temp logs log thumbnails thumbs .trash trash")
    static let clutterInProject = set("build dist icons fixtures locales")
    /// Where people keep what they made and got.
    static let personal = set("desktop documents downloads")
    static let media = set("pictures movies music")
}

// MARK: - The list

final class NameStore {
    static let roomNames = 4 << 20, roomFolders = 1 << 19, roomBytes = 448 << 20
    static let none = UInt32.max

    enum Part: Int, CaseIterable {
        case mask, start, above, changed, made, flags, bytes
        case fAbove, fName, fFirst, fCount, fID, fMarks, fPlace
        var size: Int {
            switch self {
            case .mask, .fID: return 8
            case .flags, .bytes, .fMarks, .fPlace: return 1
            default: return 4
            }
        }
        var room: Int { self == .bytes ? NameStore.roomBytes : self == .start ? NameStore.roomNames + 1 : rawValue < Part.bytes.rawValue ? NameStore.roomNames : NameStore.roomFolders }
    }
    enum Flag {
        static let kind: UInt8 = 0x0F, gone: UInt8 = 0x10, folder: UInt8 = 0x20
        /// Letters beyond a-z: the letters to compare with are kept behind the name.
        static let keyed: UInt8 = 0x40
    }
    enum Mark { static let gone: UInt8 = 1, project: UInt8 = 2, inProject: UInt8 = 4 }

    // One line for each name …
    let mask: UnsafeMutablePointer<UInt64>      // which letters are in it (NameParts.mask)
    let start: UnsafeMutablePointer<UInt32>     // where it begins in `bytes`; it ends where the next one begins
    let above: UnsafeMutablePointer<UInt32>     // the folder it is in
    let changed: UnsafeMutablePointer<UInt32>   // seconds since 1970
    let made: UnsafeMutablePointer<UInt32>
    let flags: UnsafeMutablePointer<UInt8>
    let bytes: UnsafeMutablePointer<UInt8>      // (a folder's number, 4 bytes) the name (0, its key)
    // … and one more for each folder that was looked into. A folder keeps its number when it is moved or
    // renamed, so everything in it moves along.
    let fAbove: UnsafeMutablePointer<UInt32>
    let fName: UnsafeMutablePointer<UInt32>     // its line above
    let fFirst: UnsafeMutablePointer<UInt32>    // what is in it: this many lines from here on, and any after looseFrom
    let fCount: UnsafeMutablePointer<UInt32>
    let fID: UnsafeMutablePointer<UInt64>       // the disk's own number for it: how a moved folder is known again
    let fMarks: UnsafeMutablePointer<UInt8>
    let fPlace: UnsafeMutablePointer<UInt8>     // how likely the person's own things are here; 0 = the folder is gone

    /// The changing thread's own counts; what searches may see is in FileIndex.
    var names = 0, folders = 0
    var looseFrom = 0

    private let block: UnsafeMutableRawPointer
    private static let page = 16384
    private static func up(_ n: Int) -> Int { (n + page - 1) & ~(page - 1) }
    private static let places: (at: [Int], all: Int) = {
        var at: [Int] = [], sum = 0
        for p in Part.allCases { at.append(sum); sum += up(p.size * p.room) }
        return (at, sum)
    }()

    /// Room for four million names, of which macOS only hands out what is written to.
    init?() {
        guard let m = mmap(nil, NameStore.places.all, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE | MAP_NORESERVE, -1, 0), m != MAP_FAILED else { return nil }
        block = m
        func at<T>(_ p: Part, _: T.Type) -> UnsafeMutablePointer<T> { (m + NameStore.places.at[p.rawValue]).bindMemory(to: T.self, capacity: p.room) }
        mask = at(.mask, UInt64.self); start = at(.start, UInt32.self); above = at(.above, UInt32.self)
        changed = at(.changed, UInt32.self); made = at(.made, UInt32.self); flags = at(.flags, UInt8.self); bytes = at(.bytes, UInt8.self)
        fAbove = at(.fAbove, UInt32.self); fName = at(.fName, UInt32.self); fFirst = at(.fFirst, UInt32.self); fCount = at(.fCount, UInt32.self)
        fID = at(.fID, UInt64.self); fMarks = at(.fMarks, UInt8.self); fPlace = at(.fPlace, UInt8.self)
    }
    deinit { munmap(block, NameStore.places.all) }

    // MARK: Reading one line

    /// The name's bytes (without the folder number and the key).
    @inline(__always) func name(_ i: Int) -> (p: UnsafePointer<UInt8>, n: Int) {
        let f = flags[i], from = Int(start[i]) + (f & Flag.folder != 0 ? 4 : 0), to = Int(start[i + 1])
        var n = max(0, to - from)
        if f & Flag.keyed != 0 { n = strnlen(UnsafeRawPointer(bytes + from).assumingMemoryBound(to: CChar.self), n) }
        return (UnsafePointer(bytes + from), n)
    }

    /// Takes the name apart for comparing.
    @inline(__always) func take(_ i: Int, _ parts: NameParts) {
        let f = flags[i], from = Int(start[i]) + (f & Flag.folder != 0 ? 4 : 0), to = Int(start[i + 1])
        guard to > from else { parts.take(plain: bytes, 0, folder: true); return }
        if f & Flag.keyed != 0 {
            let n = name(i).n
            parts.take(key: UnsafePointer(bytes + from + n + 1), max(0, to - from - n - 1))
        } else { parts.take(plain: UnsafePointer(bytes + from), to - from, folder: f & Flag.folder != 0) }
    }

    func kind(_ i: Int) -> FileKind { NameStore.kinds[Int(flags[i] & Flag.kind)] }
    static let kinds: [FileKind] = {
        var k = FileKind.allCases
        while k.count < 16 { k.append(.other) }
        return k
    }()
    static let folderKind = UInt8(FileKind.allCases.firstIndex(of: .folder) ?? 0)

    /// The number of a folder that was looked into, `none` for any other line.
    func folder(_ i: Int) -> UInt32 {
        guard flags[i] & Flag.folder != 0 else { return NameStore.none }
        return UnsafeRawPointer(bytes + Int(start[i])).loadUnaligned(as: UInt32.self)
    }
    func setFolder(_ i: Int, _ f: UInt32) { UnsafeMutableRawPointer(bytes + Int(start[i])).storeBytes(of: f, as: UInt32.self) }

    /// A folder's path. nil when it, or one above it, is gone.
    func path(folder f: Int, roots: [String]) -> String? {
        var chain: [Int] = [], at = f
        while fAbove[at] != NameStore.none {
            if fMarks[at] & Mark.gone != 0 || chain.count > 200 { return nil }
            chain.append(Int(fName[at]))
            at = Int(fAbove[at])
        }
        guard at < roots.count else { return nil }
        var out = Array(roots[at].utf8)
        for i in chain.reversed() { let (p, n) = name(i); out.append(47); out.append(contentsOf: UnsafeBufferPointer(start: p, count: n)) }
        return String(decoding: out, as: UTF8.self)
    }

    /// Every folder, the one above it always first. (Folders are numbered as they are found, so that is nearly
    /// always their own order; one that was moved may sit in a folder with a higher number.)
    func eachFolder(_ count: Int, _ body: (_ folder: Int, _ above: Int) -> Void) {
        var done = [Bool](repeating: false, count: count), wait: [Int] = []
        done.withUnsafeMutableBufferPointer { done in
            for f in 0..<count where !done[f] {
                var at = f
                while true {
                    let up = fAbove[at]
                    if up == NameStore.none || Int(up) >= count || done[Int(up)] || wait.count > 200 { break }
                    wait.append(at); at = Int(up)
                }
                while true {
                    done[at] = true
                    let up = fAbove[at]
                    // (A search may see a folder that was just moved into one it can't see yet.)
                    body(at, up == NameStore.none || Int(up) >= count ? -1 : Int(up))
                    guard let next = wait.popLast() else { break }
                    at = next
                }
            }
        }
    }

    /// How likely a folder holds the person's own things, from the folder above it and its own name:
    /// Desktop, Documents and Downloads most, a little less with every step down (in a project twice that), caches least.
    func settle(_ f: Int, _ up: Int) {
        guard up >= 0 else { fPlace[f] = f == 0 ? 210 : 190; fMarks[f] &= ~Mark.inProject; return }
        guard fPlace[up] != 0, fMarks[f] & Mark.gone == 0 else { fPlace[f] = 0; return }
        let (p, n) = name(Int(fName[f])), h = LeaveOut.hash(p, n)
        var v = Int(fPlace[up]) - 7
        if fAbove[up] == NameStore.none, up == 0 { v = LeaveOut.personal.contains(h) ? 250 : LeaveOut.media.contains(h) ? 225 : 200 }
        var project = fMarks[up] & Mark.inProject != 0
        if project { v -= 8 }
        if !project, fMarks[f] & Mark.project != 0 { project = true; v -= 40 }
        if LeaveOut.clutter.contains(h) || project && LeaveOut.clutterInProject.contains(h) { v -= 100 }
        fMarks[f] = fMarks[f] & ~Mark.inProject | (project ? Mark.inProject : 0)
        fPlace[f] = UInt8(max(v, 10))
    }
    func settleAll() { eachFolder(folders) { settle($0, $1) } }

    /// How many names can be found (a gone folder's names stay in the list until it is next saved).
    func countLive() -> Int {
        var n = 0
        for i in 0..<names where flags[i] & Flag.gone == 0 { let a = Int(above[i]); if a < folders, fPlace[a] != 0 { n += 1 } }
        return n
    }

    // MARK: Saving and loading

    struct Header {
        var names = 0, folders = 0, bytes = 0
        /// The last change of macOS's log that is in the list, and the disk whose log that is.
        var event: UInt64 = 0, disk: (UInt64, UInt64) = (0, 0)
        /// The home folder is listed whole; so are Desktop, Documents and Downloads.
        var homeDone = false, topsDone = false
        var walkedAt = 0.0
        fileprivate static let magic: UInt64 = 0x5645_4C4F_4E41_4D45, version: UInt64 = 1      // "VELONAME"
        /// The list keeps the kinds of files as numbers, and is only good for the folders it was made for.
        fileprivate static func made(for roots: [String]) -> UInt64 {
            let t = Array((FileKind.allCases.map(\.rawValue) + roots).joined(separator: "\n").utf8)
            return t.withUnsafeBufferPointer { LeaveOut.hash($0.baseAddress!, $0.count) }
        }
        fileprivate func size(_ p: Part) -> Int { (p == .bytes ? bytes : p == .start ? names + 1 : p.rawValue < Part.bytes.rawValue ? names : folders) * p.size }
    }

    private static func sum(_ h: UInt64, _ p: UnsafeRawBufferPointer) -> UInt64 {
        var h = h
        for i in 0..<p.count / 8 { h = (h ^ p.loadUnaligned(fromByteOffset: i * 8, as: UInt64.self)) &* 0x9E37_79B9_7F4A_7C15; h ^= h >> 32 }
        return h
    }

    /// Writes numbers one after the other, a megabyte at a time.
    private final class Writer {
        private let fd: Int32
        private var held = 0, at: off_t = off_t(page)
        private let buffer = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: 16)
        private(set) var sum: UInt64 = 0, failed = false
        init(_ fd: Int32) { self.fd = fd }
        deinit { buffer.deallocate() }
        func put(_ p: UnsafeRawPointer, _ n: Int) {
            var from = 0
            while from < n {
                let some = min(n - from, 1 << 20 - held)
                memcpy(buffer + held, p + from, some)
                held += some; from += some
                if held == 1 << 20 { flush() }
            }
        }
        @inline(__always) func put<T>(_ v: T) {
            let n = MemoryLayout<T>.size
            if held + n <= 1 << 20 { (buffer + held).storeBytes(of: v, as: T.self); held += n; if held == 1 << 20 { flush() } }
            else { withUnsafeBytes(of: v) { put($0.baseAddress!, n) } }
        }
        func fillPage() {
            let more = NameStore.up(held) - held
            memset(buffer + held, 0, more); held += more
            if held == 1 << 20 { flush() }
        }
        func flush() {
            guard held > 0, !failed else { held = 0; return }
            sum = NameStore.sum(sum, UnsafeRawBufferPointer(start: buffer, count: held))
            var done = 0
            while done < held {
                let n = pwrite(fd, buffer + done, held - done, at)
                if n <= 0 { if n < 0, errno == EINTR { continue }; failed = true; break }
                done += n; at += off_t(n)
            }
            held = 0
        }
    }

    /// Writes the list without what is gone, everything in a folder side by side, and opens the new file.
    /// Also returns the folders' new numbers.
    func write(to url: URL, _ header: Header, roots: [String]) -> (store: NameStore, folders: [UInt32])? {
        // Folders near the top first: they come first in the file, and the ones above always before those in them.
        var depth = [UInt16](repeating: .max, count: folders), deepest = 0
        eachFolder(folders) { f, up in
            guard self.fPlace[f] != 0 else { return }
            if up < 0 { depth[f] = 0 } else if depth[up] < 1000 { depth[f] = depth[up] + 1; deepest = max(deepest, Int(depth[f])) }
        }
        var steps = [[UInt32]](repeating: [], count: deepest + 1)
        for f in 0..<folders where depth[f] != .max { steps[Int(depth[f])].append(UInt32(f)) }
        let order = steps.flatMap { $0 }
        var number = [UInt32](repeating: NameStore.none, count: folders)
        for (k, f) in order.enumerated() { number[Int(f)] = UInt32(k) }

        var loose: [UInt32: [UInt32]] = [:]
        for i in looseFrom..<max(names, looseFrom) where flags[i] & Flag.gone == 0 {
            let a = Int(above[i]), from = Int(fFirst[a])
            if i < from || i >= from + Int(fCount[a]) { loose[UInt32(a), default: []].append(UInt32(i)) }
        }
        var lines: [UInt32] = [], first = [UInt32](), count = [UInt32](), nameLine = [UInt32](repeating: 0, count: order.count)
        lines.reserveCapacity(names)
        var blob = 0
        for f in order {
            first.append(UInt32(lines.count))
            func add(_ i: Int) {
                let inside = folder(i)
                if inside != NameStore.none, Int(inside) < folders, number[Int(inside)] != NameStore.none { nameLine[Int(number[Int(inside)])] = UInt32(lines.count) }
                lines.append(UInt32(i)); blob += Int(start[i + 1]) - Int(start[i])
            }
            let from = Int(fFirst[Int(f)])
            for i in from..<from + Int(fCount[Int(f)]) where flags[i] & Flag.gone == 0 { add(i) }
            loose[f]?.forEach { add(Int($0)) }
            count.append(UInt32(lines.count) - first[first.count - 1])
        }

        let fresh = url.appendingPathExtension("new")
        unlink(fresh.path)
        let fd = Darwin.open(fresh.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { Log.error("the file list can't be saved (\(errno))", "files"); return nil }
        defer { close(fd) }
        let out = Writer(fd)
        for i in lines { out.put(mask[Int(i)]) }
        out.fillPage()
        var at: UInt32 = 0
        for i in lines { out.put(at); at += start[Int(i) + 1] - start[Int(i)] }
        out.put(at); out.fillPage()
        for i in lines { out.put(number[Int(above[Int(i)])]) }
        out.fillPage()
        for i in lines { out.put(changed[Int(i)]) }
        out.fillPage()
        for i in lines { out.put(made[Int(i)]) }
        out.fillPage()
        for i in lines { out.put(flags[Int(i)]) }
        out.fillPage()
        for i in lines {
            var from = Int(start[Int(i)])
            let to = Int(start[Int(i) + 1])
            if flags[Int(i)] & Flag.folder != 0 {
                let f = folder(Int(i))
                out.put(f == NameStore.none || Int(f) >= folders ? NameStore.none : number[Int(f)])
                from += 4
            }
            out.put(bytes + from, to - from)
        }
        out.fillPage()
        for f in order { let up = fAbove[Int(f)]; out.put(up == NameStore.none ? up : number[Int(up)]) }
        out.fillPage()
        nameLine.forEach { out.put($0) }
        out.fillPage()
        first.forEach { out.put($0) }
        out.fillPage()
        count.forEach { out.put($0) }
        out.fillPage()
        for f in order { out.put(fID[Int(f)]) }
        out.fillPage()
        for f in order { out.put(fMarks[Int(f)]) }
        out.fillPage()
        for f in order { out.put(fPlace[Int(f)]) }
        out.fillPage()
        out.flush()

        let h = header
        var head: [UInt64] = [Header.magic, Header.version, Header.made(for: roots), UInt64(lines.count), UInt64(order.count), UInt64(blob),
                              h.event, h.disk.0, h.disk.1, (h.homeDone ? 1 : 0) | (h.topsDone ? 2 : 0), h.walkedAt.bitPattern, out.sum]
        head.append(head.withUnsafeBytes { NameStore.sum(0, $0) })
        let ok = !out.failed && head.withUnsafeBytes { pwrite(fd, $0.baseAddress!, $0.count, 0) == $0.count } && fsync(fd) == 0
        guard ok else { Log.error("the file list can't be saved (disk full?)", "files"); unlink(fresh.path); return nil }
        // A list of file names has no place in a backup, and is made again in a minute.
        var u = fresh, v = URLResourceValues()
        v.isExcludedFromBackup = true
        try? u.setResourceValues(v)
        guard rename(fresh.path, url.path) == 0, let opened = NameStore.open(url, roots: roots, check: false) else { unlink(fresh.path); return nil }
        return (opened.0, number)
    }

    /// The saved list, or nil when there is none, it is damaged, or it was made by another version or for other folders.
    static func open(_ url: URL, roots: [String], check: Bool = true) -> (NameStore, Header)? {
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var head = [UInt64](repeating: 0, count: 13)
        guard head.withUnsafeMutableBytes({ pread(fd, $0.baseAddress!, $0.count, 0) == $0.count }),
              head[0] == Header.magic, head[1] == Header.version, head[2] == Header.made(for: roots),
              head[..<12].withUnsafeBytes({ sum(0, $0) }) == head[12],
              head[3] <= UInt64(roomNames), head[4] <= UInt64(roomFolders), head[4] >= UInt64(roots.count), head[5] <= UInt64(roomBytes) else { return nil }
        var h = Header()
        h.names = Int(head[3]); h.folders = Int(head[4]); h.bytes = Int(head[5])
        h.event = head[6]; h.disk = (head[7], head[8]); h.homeDone = head[9] & 1 != 0; h.topsDone = head[9] & 2 != 0
        h.walkedAt = Double(bitPattern: head[10])
        let all = page + Part.allCases.reduce(0) { $0 + up(h.size($1)) }
        var st = stat()
        guard fstat(fd, &st) == 0, Int(st.st_size) == all else { return nil }
        if check {
            // Read through once: a list with a wrong number in it would send a search to the wrong place in memory.
            let some = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: 16)
            defer { some.deallocate() }
            var at = page, s: UInt64 = 0
            while at < all {
                let want = min(1 << 20, all - at)
                var got = 0
                while got < want { let n = pread(fd, some + got, want - got, off_t(at + got)); if n <= 0 { return nil }; got += n }
                s = sum(s, UnsafeRawBufferPointer(start: some, count: want))
                at += want
            }
            guard s == head[11] else { return nil }
        }
        guard let store = NameStore() else { return nil }
        var at = page
        for p in Part.allCases {
            let n = up(h.size(p))
            // Private: what changes in place later stays in memory until the list is written again.
            if n > 0, mmap(store.block + places.at[p.rawValue], n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_FIXED, fd, off_t(at)) == MAP_FAILED { return nil }
            at += n
        }
        store.names = h.names; store.folders = h.folders; store.looseFrom = h.names
        return (store, h)
    }
}

// MARK: - One look into one folder

final class Listing {
    struct Item {
        var at = 0, name = 0, all = 0           // in `bytes`: the name, and the name with its key
        var flags: UInt8 = 0
        var changed: UInt32 = 0, made: UInt32 = 0
        var mask: UInt64 = 0, id: UInt64 = 0, hash: UInt64 = 0
        /// A folder to look into; `later`: its contents are in iCloud only and are left there.
        var enter = false, later = false
    }
    enum Outcome { case fine, gone, notNow }

    private(set) var items: [Item] = []
    private(set) var bytes: [UInt8] = []
    private(set) var isProject = false
    private let parts = NameParts()
    private let buffer = UnsafeMutableRawPointer.allocate(byteCount: 256 << 10, alignment: 16)
    private var kinds: [UInt64: UInt8] = [:]
    private static let kindNumber: [FileKind: UInt8] = Dictionary(uniqueKeysWithValues: FileKind.allCases.enumerated().map { ($1, UInt8($0)) })

    deinit { buffer.deallocate() }

    /// Lists a folder. `leaveOut`: whole paths never to list. Never follows a link, never enters another disk,
    /// never makes iCloud fetch anything (the thread's io policy, see FileIndex.work).
    func read(_ path: String, leaveOut: Set<String>) -> Outcome {
        clear()
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return errno == ENOENT || errno == ENOTDIR || errno == ELOOP ? .gone : .notNow }
        defer { close(fd) }
        // What is in it is only in iCloud: not "nothing in it".
        var st = stat()
        if fstat(fd, &st) == 0, st.st_flags & UInt32(SF_DATALESS) != 0 { return .notNow }
        var al = attrlist()
        al.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        al.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
            | attrgroup_t(bitPattern: ATTR_CMN_ERROR | ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_CRTIME | ATTR_CMN_MODTIME | ATTR_CMN_FLAGS | ATTR_CMN_FILEID)
        al.dirattr = attrgroup_t(bitPattern: ATTR_DIR_MOUNTSTATUS)
        while true {
            let n = getattrlistbulk(fd, &al, buffer, 256 << 10, 0)
            if n == 0 { break }
            if n < 0 {
                if errno == EINTR { continue }
                return items.isEmpty && (errno == ENOTSUP || errno == EINVAL) ? readSlowly(path, leaveOut) : .notNow
            }
            var p = UnsafeRawPointer(buffer)
            for _ in 0..<n { one(p); p += Int(p.load(as: UInt32.self)) }
        }
        finish(path, leaveOut)
        return .fine
    }

    private func one(_ entry: UnsafeRawPointer) {
        func has(_ group: attrgroup_t, _ bit: Int32) -> Bool { group & attrgroup_t(bitPattern: bit) != 0 }
        let got = (entry + 4).loadUnaligned(as: attribute_set_t.self)
        var q = entry + 4 + MemoryLayout<attribute_set_t>.size
        var name = UnsafePointer<UInt8>(bitPattern: 1)!, n = 0, type: UInt32 = 0, made = timespec(), changed = timespec(), flags: UInt32 = 0, id: UInt64 = 0, mount: UInt32 = 0
        // In the order macOS packs them.
        if has(got.commonattr, ATTR_CMN_ERROR) { if q.loadUnaligned(as: UInt32.self) != 0 { return }; q += 4 }
        if has(got.commonattr, ATTR_CMN_NAME) {
            let r = q.loadUnaligned(as: attrreference_t.self)
            name = (q + Int(r.attr_dataoffset)).assumingMemoryBound(to: UInt8.self); n = max(0, Int(r.attr_length) - 1)
            q += MemoryLayout<attrreference_t>.size
        }
        if has(got.commonattr, ATTR_CMN_OBJTYPE) { type = q.loadUnaligned(as: UInt32.self); q += 4 }
        if has(got.commonattr, ATTR_CMN_CRTIME) { made = q.loadUnaligned(as: timespec.self); q += MemoryLayout<timespec>.size }
        if has(got.commonattr, ATTR_CMN_MODTIME) { changed = q.loadUnaligned(as: timespec.self); q += MemoryLayout<timespec>.size }
        if has(got.commonattr, ATTR_CMN_FLAGS) { flags = q.loadUnaligned(as: UInt32.self); q += 4 }
        if has(got.commonattr, ATTR_CMN_FILEID) { id = q.loadUnaligned(as: UInt64.self); q += 8 }
        if has(got.dirattr, ATTR_DIR_MOUNTSTATUS) { mount = q.loadUnaligned(as: UInt32.self) }
        guard type == 1 || type == 2 || type == 5 else { return }       // files, folders, links
        add(name, n, folder: type == 2, changed.tv_sec, made.tv_sec, flags, id, otherDisk: mount & UInt32(DIR_MNTSTATUS_MNTPOINT) != 0)
    }

    /// Disks that don't know the one-call way.
    private func readSlowly(_ path: String, _ leaveOut: Set<String>) -> Outcome {
        guard let d = opendir(path) else { return .notNow }
        defer { closedir(d) }
        var here = stat()
        fstat(dirfd(d), &here)
        while let e = readdir(d) {
            let n = Int(e.pointee.d_namlen)
            var st = stat()
            withUnsafePointer(to: &e.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: n + 1) { name in
                    guard name[0] != 46 || n > 2, fstatat(dirfd(d), name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { return }
                    let type = st.st_mode & S_IFMT
                    guard type == S_IFREG || type == S_IFDIR || type == S_IFLNK else { return }
                    name.withMemoryRebound(to: UInt8.self, capacity: n + 1) {
                        add($0, n, folder: type == S_IFDIR, st.st_mtimespec.tv_sec, st.st_birthtimespec.tv_sec, st.st_flags, UInt64(st.st_ino), otherDisk: st.st_dev != here.st_dev)
                    }
                }
            }
        }
        finish(path, leaveOut)
        return .fine
    }

    fileprivate func clear() { items.removeAll(keepingCapacity: true); bytes.removeAll(keepingCapacity: true); isProject = false }

    fileprivate func add(_ name: UnsafePointer<UInt8>, _ n: Int, folder: Bool, _ changed: Int, _ made: Int, _ flags: UInt32, _ id: UInt64, otherDisk: Bool) {
        guard n > 0 else { return }
        let hash = LeaveOut.hash(name, n)
        if !isProject, LeaveOut.projectSigns.contains(hash) { isProject = true }
        // Hidden from the person: by a dot, by its flag, or the invisible "Icon" file of a folder with its own picture.
        if name[0] == 46 || flags & UInt32(UF_HIDDEN) != 0 || name[n - 1] == 13 { return }
        var it = Item()
        it.at = bytes.count; it.name = n; it.hash = hash; it.id = id
        it.changed = UInt32(clamping: changed); it.made = UInt32(clamping: made)
        let dot = NameParts.dot(name, n)
        let package = folder && dot < n && LeaveOut.packages.contains(LeaveOut.hash(name + dot + 1, n - dot - 1))
        if folder, !package {
            it.flags = NameStore.Flag.folder | NameStore.folderKind
            it.enter = !otherDisk && !LeaveOut.programs.contains(hash)
            it.later = flags & UInt32(SF_DATALESS) != 0
        } else { it.flags = kind(name + min(dot + 1, n), max(0, n - dot - 1)) }
        bytes.append(contentsOf: UnsafeBufferPointer(start: name, count: n))
        if NameParts.isPlain(name, n) { parts.take(plain: name, n, folder: folder && !package) } else {
            let key = NameParts.key(String(decoding: UnsafeBufferPointer(start: name, count: n), as: UTF8.self), folder: folder && !package)
            it.flags |= NameStore.Flag.keyed
            bytes.append(0); bytes += key
            key.withUnsafeBufferPointer { if let k = $0.baseAddress { parts.take(key: k, $0.count) } else { parts.take(plain: name, 0, folder: true) } }
        }
        it.mask = parts.mask
        it.all = bytes.count - it.at
        items.append(it)
    }

    private func finish(_ path: String, _ leaveOut: Set<String>) {
        if isProject { for k in items.indices where items[k].enter && LeaveOut.programsInProject.contains(items[k].hash) { items[k].enter = false } }
        // ~/Library, the Music and TV libraries: only a few folders have any of these in them.
        let mine = leaveOut.filter { ($0 as NSString).deletingLastPathComponent == path }
        guard !mine.isEmpty else { return }
        items.removeAll { it in mine.contains(path + "/" + String(decoding: bytes[it.at..<it.at + it.name], as: UTF8.self)) }
    }

    private func kind(_ p: UnsafePointer<UInt8>, _ n: Int) -> UInt8 {
        guard n > 0 else { return Listing.kindNumber[.other] ?? 0 }
        let h = LeaveOut.hash(p, n)
        if let k = kinds[h] { return k }
        let k = Listing.kindNumber[FileKind.of(ending: String(decoding: UnsafeBufferPointer(start: p, count: n), as: UTF8.self))] ?? 0
        if kinds.count > 4000 { kinds.removeAll() }
        kinds[h] = k
        return k
    }
}

// MARK: - Making it, keeping it fresh

final class FileIndex {
    /// What a search sees: the list as it was at one moment.
    struct Sight { let store: NameStore; let names: Int; let folders: Int; let finished: Bool }

    /// The folders covered, as the person knows them and as the disk's log writes them.
    let roots: [String]
    private let real: [String]
    private let file: URL
    private let leaveOut: Set<String>
    /// Desktop, Documents and Downloads: the first look into one makes macOS ask the person.
    private let tops: [String]

    /// The one lock a search takes, for the few steps of copying this. (Unfair: whoever holds it runs as urgently as
    /// whoever waits. With any other lock a search waited 90 ms for a background thread on a busy Mac.)
    private let sightLock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
    private var seenStore: NameStore?, seenNames = 0, seenFolders = 0, seenLive = 0, seenFinished = false
    /// Desktop, Documents and Downloads are in it; were asked for; and that hasn't begun yet.
    private var seenTops = false, wanted = false, coming = false

    /// Held by whoever changes the list. (Taken before `line`, never the other way round.)
    private let gate = NSLock()
    private var store: NameStore?
    private var live = 0, changes = 0, full = false
    /// Folders came, went or moved: how good each place is has to be worked out again.
    private var unsettled = false, settledAt = 0.0
    private var closed: Set<String> = []        // tops not to be touched (yet)

    /// The folders waiting to be looked into.
    private let line = NSCondition()
    private var urgent: [UInt32] = [], urgentAt = 0, waiting: Set<UInt32> = []      // something in it changed
    private var soon: [UInt32] = [], soonAt = 0                                     // new ones, with all in them
    private var slow: [UInt32] = [], slowAt = 0                                     // a walk through everything
    private var resting: [(folder: UInt32, until: Double)] = [], rest: [UInt32: Double] = [:]
    private var busy = 0, busySlow = 0, paused = false, generation = 0, running = false
    private var homeDone = false, topsDone = false, walkingHome = false, walkingTops = false, asking = 0
    private var newest: UInt64 = 0, settled: UInt64 = 0      // the last change heard of; the last one that is in the list
    private var owed: Set<String> = []                      // tops where something changed while they were closed

    private let control = DispatchQueue(label: "velodive.files.control", qos: .utility)
    private let events = DispatchQueue(label: "velodive.files.events", qos: .utility)
    private var stream: FSEventStreamRef?, timer: DispatchSourceTimer?
    private var all = false, walkedAt = 0.0, walkBegan = 0.0, savedAt = 0.0, disk: (UInt64, UInt64) = (0, 0)

    /// Everything is looked through again once a week: whatever a log can miss is then put right.
    private static let week = 7 * 86400.0

    init(store file: URL, roots given: [String]?) {
        let home = NSHomeDirectory()
        self.file = file
        roots = (given ?? [home, "/Users/Shared"]).map { $0.count > 1 && $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
        real = roots.map { r in
            guard let p = realpath(r, nil) else { return r }
            defer { free(p) }
            return String(cString: p)
        }
        let first = real[0]
        leaveOut = Set(["Library", "Music/Music", "Music/iTunes", "Movies/TV"].map { first + "/" + $0 })
        tops = ["Desktop", "Documents", "Downloads"].map { first + "/" + $0 }
        sightLock.initialize(to: os_unfair_lock())
    }
    deinit { sightLock.deallocate() }

    // MARK: From outside

    func sight() -> Sight? {
        os_unfair_lock_lock(sightLock); defer { os_unfair_lock_unlock(sightLock) }
        return seenStore.map { Sight(store: $0, names: seenNames, folders: seenFolders, finished: seenFinished) }
    }

    var status: (ready: Bool, count: Int, finished: Bool) {
        os_unfair_lock_lock(sightLock); defer { os_unfair_lock_unlock(sightLock) }
        return (seenStore != nil && (seenFinished || seenNames > 0), seenLive, seenFinished)
    }

    /// Is the first list whole? (line is held)
    private func tellFinished() {
        // A saved list that had all of it stays whole while macOS is asked again whether it may be read.
        let done = homeDone && (topsDone || asking == 0 && !walkingTops)
        os_unfair_lock_lock(sightLock)
        seenTops = topsDone; seenFinished = done && (topsDone || !coming)
        os_unfair_lock_unlock(sightLock)
    }

    func start(allFolders: Bool) {
        // Said at once, so nobody takes the list without Desktop, Documents and Downloads for the whole one.
        // (Maybe on the main thread: only the lock that never waits long.)
        os_unfair_lock_lock(sightLock)
        if allFolders, !wanted { wanted = true; coming = true; if !seenTops { seenFinished = false } }
        os_unfair_lock_unlock(sightLock)
        control.async { self.begin(allFolders) }
    }

    func stop() {
        let done = DispatchSemaphore(value: 0)
        control.async { self.end(); done.signal() }
        // Quitting the app must not hang on a slow disk: what isn't saved is caught up from the log next time.
        _ = done.wait(timeout: .now() + 2)
    }

    func forget() {
        let done = DispatchSemaphore(value: 0)
        control.async {
            self.changes = 0
            self.end()
            self.gate.lock(); self.line.lock()
            self.store = nil; self.live = 0; self.changes = 0; self.full = false; self.unsettled = false
            self.homeDone = false; self.topsDone = false; self.newest = 0; self.settled = 0; self.owed = []
            self.walkedAt = 0; self.savedAt = 0; self.disk = (0, 0); self.all = false
            self.tellFinished()
            self.line.unlock()
            self.show()
            unlink(self.file.path)
            self.gate.unlock()
            done.signal()
        }
        _ = done.wait(timeout: .now() + 2)
    }

    /// A file that should be there isn't, or the other way round: look into its folder again.
    func doubt(_ paths: [String]) {
        events.async { for p in Set(paths) { self.note(self.asReal((p as NSString).deletingLastPathComponent), deep: false, id: 0) } }
    }

    /// Those of these paths that belong in the list but aren't there (yet).
    func missing(_ paths: [String]) -> [String] {
        gate.lock(); defer { gate.unlock() }
        guard let s = store else { return [] }
        return paths.filter { path in
            let real = asReal(path), name = Array((real as NSString).lastPathComponent.utf8)
            guard let first = name.first, first != 46, let f = find((real as NSString).deletingLastPathComponent) else { return false }
            guard f.whole else { return true }
            return !(0..<Int(s.fCount[f.folder])).contains { let i = Int(s.fFirst[f.folder]) + $0; let (p, n) = s.name(i); return n == name.count && memcmp(p, name, n) == 0 }
        }
    }

    private func asReal(_ path: String) -> String {
        for (r, d) in zip(roots, real) where r != d && (path == r || path.hasPrefix(r + "/")) { return d + path.dropFirst(r.count) }
        return path
    }

    // MARK: Beginning and ending

    private func begin(_ allFolders: Bool) {
        if running {
            if allFolders, !all { all = true; openTops() }
            return
        }
        running = true; all = allFolders
        let t0 = nowMillis()
        gate.lock()
        var event: UInt64 = settled
        if store == nil {
            if let (s, h) = NameStore.open(file, roots: roots) {
                store = s; walkedAt = h.walkedAt; event = h.event; disk = h.disk
                line.lock(); homeDone = h.homeDone; topsDone = h.topsDone; tellFinished(); line.unlock()
                live = s.countLive()
            } else {
                unlink(file.path)
                guard let s = NameStore() else { gate.unlock(); running = false; Log.error("no room for the file list", "files"); return }
                for i in roots.indices { s.fAbove[i] = NameStore.none; s.fName[i] = NameStore.none; s.settle(i, -1) }
                s.folders = roots.count
                store = s
            }
        }
        closed = Set(tops)
        show()
        let count = live
        gate.unlock()

        // The log only helps when it is the same disk's, and still counts on from where the list was saved.
        let now = FSEventsGetCurrentEventId(), here = FileIndex.disk(of: real[0])
        let follows = event > 0 && event <= now && here != (0, 0) && here == disk
        disk = here
        let whole = !homeDone || !follows || Date().timeIntervalSince1970 - walkedAt > FileIndex.week
        line.lock()
        generation += 1
        newest = follows ? event : now; settled = newest
        line.unlock()
        Log.info("file list: \(count) names loaded in \(Int(nowMillis() - t0)) ms\(whole ? ", looking through everything" : "")", "files")

        watch(from: newest)
        work()
        if all { openTops() }
        if whole { walk() }
        let t = DispatchSource.makeTimerSource(queue: control)
        t.schedule(deadline: .now() + 60, repeating: 60, leeway: .seconds(10))
        t.setEventHandler { [weak self] in self?.minute() }
        t.resume()
        timer = t
        if savedAt == 0 { savedAt = Date().timeIntervalSince1970 }
    }

    private func end() {
        guard running else { return }
        running = false
        timer?.cancel(); timer = nil
        unwatch()
        if changes > 0 { save(patience: 0.5) }
        line.lock()
        generation += 1     // the threads see it and go
        paused = false
        urgent = []; urgentAt = 0; waiting = []; soon = []; soonAt = 0; slow = []; slowAt = 0; resting = []; rest = [:]
        walkingHome = false; walkingTops = false; asking = 0; busy = 0; busySlow = 0
        os_unfair_lock_lock(sightLock); wanted = false; coming = false; os_unfair_lock_unlock(sightLock)
        line.broadcast()
        line.unlock()
    }

    /// How often everything was looked through since the app started (for tests).
    private(set) var walks = 0

    private func walk() {
        walks += 1
        walkBegan = Date().timeIntervalSince1970
        line.lock()
        walkingHome = true
        slow += roots.indices.map { UInt32($0) }
        line.broadcast()
        line.unlock()
    }

    /// Looks into Desktop, Documents and Downloads, each from its own thread: macOS may ask the person first, and
    /// that thread then waits for the answer while everything else goes on.
    private func openTops() {
        line.lock()
        let mine = generation
        asking += tops.count
        refused = false
        os_unfair_lock_lock(sightLock); coming = false; os_unfair_lock_unlock(sightLock)
        tellFinished()
        line.unlock()
        for top in tops {
            let t = Thread {
                FileIndex.neverFetch()
                let outcome = Listing().read(top, leaveOut: [])
                self.gate.lock()
                self.line.lock()
                guard mine == self.generation else { self.line.unlock(); self.gate.unlock(); return }
                self.asking -= 1
                if outcome == .fine {
                    self.closed.remove(top)
                    // On a first walk the home folder's own turn brings it, if that is still to come.
                    if !self.topsDone || self.owed.remove(top) != nil, let f = self.find(top), f.whole {
                        self.slow.append(UInt32(f.folder)); self.walkingTops = true
                    }
                } else if outcome == .notNow { self.refused = true }
                self.tellFinished()
                self.line.broadcast()
                let over = self.slowAt == self.slow.count && self.busySlow == 0 && self.asking == 0
                self.line.unlock()
                self.gate.unlock()
                if over { self.control.async { self.walked() } }
            }
            t.stackSize = 512 << 10; t.qualityOfService = .utility; t.name = "velodive.files.ask"
            t.start()
        }
    }
    /// The person said no to one of them.
    private var refused = false

    /// A walk came to its end.
    private func walked() {
        line.lock()
        guard slowAt == slow.count, busySlow == 0, walkingHome || walkingTops || !topsDone else { line.unlock(); return }
        let first = !homeDone
        if walkingHome { homeDone = true; walkedAt = walkBegan }
        if all, asking == 0, !refused { topsDone = true }
        let any = walkingHome || walkingTops
        walkingHome = false; walkingTops = false
        tellFinished()
        line.unlock()
        guard any else { return }
        Log.info("file list: looked through everything, \(status.count) names, \(Int(Date().timeIntervalSince1970 - walkBegan)) s", "files")
        if first || changes > 0 { save(patience: 5) }
    }

    /// Once a minute: is it time to save, or to look through everything again?
    private func minute() {
        let now = Date().timeIntervalSince1970
        gate.lock()
        let new = changes, added = store.map { $0.names - $0.looseFrom } ?? 0
        gate.unlock()
        // Saving writes the whole list, and the log catches up whatever isn't saved: so not often.
        if new > 0, now - savedAt > (added > 40_000 ? 120 : new > 4000 ? 600 : 3600) { save(patience: 5) }
        line.lock(); let idle = !walkingHome && !walkingTops && homeDone; line.unlock()
        if idle, now - walkedAt > FileIndex.week { walk() }
    }

    private static func disk(of path: String) -> (UInt64, UInt64) {
        var st = stat()
        guard stat(path, &st) == 0, let u = FSEventsCopyUUIDForDevice(st.st_dev) else { return (0, 0) }
        let b = CFUUIDGetUUIDBytes(u)
        return withUnsafeBytes(of: b) { ($0.loadUnaligned(as: UInt64.self), $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self)) }
    }

    /// This thread must never make iCloud download a file or a folder's contents: reading one that isn't here fails instead.
    private static func neverFetch() {
        _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
    }

    // MARK: Saving

    private func save(patience: Double) {
        line.lock()
        paused = true
        let until = Date().addingTimeInterval(patience)
        while busy > 0, line.wait(until: until) {}
        let quiet = busy == 0
        let nothingWaits = urgentAt == urgent.count && soonAt == soon.count && slowAt == slow.count && resting.isEmpty
        if quiet, nothingWaits { settled = newest }
        var h = NameStore.Header()
        h.event = homeDone ? settled : 0; h.disk = disk; h.homeDone = homeDone; h.topsDone = topsDone && owed.isEmpty; h.walkedAt = walkedAt
        line.unlock()
        defer { line.lock(); paused = false; line.broadcast(); line.unlock() }
        guard quiet else { return }

        let t0 = nowMillis()
        gate.lock(); defer { gate.unlock() }
        guard let old = store else { return }
        if unsettled { settle() }
        guard let (new, number) = old.write(to: file, h, roots: roots) else { savedAt = Date().timeIntervalSince1970; return }
        // The folders have new numbers now.
        line.lock()
        func renumber(_ a: ArraySlice<UInt32>) -> [UInt32] { a.compactMap { let n = Int($0) < number.count ? number[Int($0)] : NameStore.none; return n == NameStore.none ? nil : n } }
        urgent = renumber(urgent[urgentAt...]); urgentAt = 0
        soon = renumber(soon[soonAt...]); soonAt = 0
        slow = renumber(slow[slowAt...]); slowAt = 0
        resting = resting.compactMap { r in renumber([r.folder][...]).first.map { ($0, r.until) } }
        waiting = Set(urgent + resting.map(\.folder)); rest = [:]
        line.unlock()
        store = new
        live = new.countLive()
        changes = 0
        savedAt = Date().timeIntervalSince1970
        show()
        Log.info("file list: \(live) names saved in \(Int(nowMillis() - t0)) ms", "files")
    }

    /// Lets searches see what was added. (gate is held)
    private func show() {
        // The old list, if this was its last user, is let go outside the lock.
        let old = seenStore
        os_unfair_lock_lock(sightLock)
        seenStore = store; seenNames = store?.names ?? 0; seenFolders = store?.folders ?? 0; seenLive = live
        os_unfair_lock_unlock(sightLock)
        withExtendedLifetime(old) {}
    }

    private func settle() {
        store?.settleAll()
        live = store?.countLive() ?? 0
        unsettled = false; settledAt = nowMillis()
    }

    // MARK: macOS's log of changes

    private func watch(from id: UInt64) {
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let heard: FSEventStreamCallback = { _, me, n, paths, flags, ids in
            guard let me = me else { return }
            Unmanaged<FileIndex>.fromOpaque(me).takeUnretainedValue()
                .heard(n, paths.assumingMemoryBound(to: UnsafePointer<CChar>.self), flags, ids)
        }
        guard let s = FSEventStreamCreate(nil, heard, &context, real as CFArray, id, 0.3,
                                          FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot)) else {
            Log.error("macOS doesn't say what changes on the disk", "files"); return
        }
        // Apps write into ~/Library all day long.
        FSEventStreamSetExclusionPaths(s, Array(leaveOut) as CFArray)
        FSEventStreamSetDispatchQueue(s, events)
        FSEventStreamStart(s)
        stream = s
    }

    private func unwatch() {
        guard let s = stream else { return }
        stream = nil
        events.sync { FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s) }
    }

    private func heard(_ n: Int, _ paths: UnsafePointer<UnsafePointer<CChar>>, _ flags: UnsafePointer<FSEventStreamEventFlags>, _ ids: UnsafePointer<FSEventStreamEventId>) {
        func has(_ i: Int, _ f: Int) -> Bool { flags[i] & FSEventStreamEventFlags(f) != 0 }
        for i in 0..<n {
            if has(i, kFSEventStreamEventFlagHistoryDone) { continue }
            if has(i, kFSEventStreamEventFlagRootChanged) || has(i, kFSEventStreamEventFlagEventIdsWrapped) {
                // The home folder itself was moved, or the log began to count anew: watch from now on, look at everything.
                control.async {
                    guard self.running else { return }
                    self.unwatch()
                    let now = FSEventsGetCurrentEventId()
                    self.line.lock(); self.newest = now; self.settled = now; self.line.unlock()
                    self.watch(from: now)
                    self.walk()
                }
                return
            }
            note(String(cString: paths[i]), deep: has(i, kFSEventStreamEventFlagMustScanSubDirs), id: ids[i])
        }
        line.lock(); line.broadcast(); line.unlock()
    }

    /// Something changed in this folder (deep: maybe anywhere below it).
    private func note(_ path: String, deep: Bool, id: UInt64) {
        let p = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        gate.lock(); defer { gate.unlock() }
        var deepFolders: [UInt32] = [], folder: UInt32?
        if let top = closed.first(where: { p == $0 || p.hasPrefix($0 + "/") }) {
            line.lock(); owed.insert(top); newest = max(newest, id); line.unlock()
            return
        }
        if deep { deepFolders = real.indices.filter { real[$0] == p || real[$0].hasPrefix(p == "/" ? p : p + "/") }.map { UInt32($0) } }
        if deepFolders.isEmpty, let f = find(p) { if deep, f.whole { deepFolders = [UInt32(f.folder)] } else { folder = UInt32(f.folder) } }
        line.lock(); defer { line.unlock() }
        newest = max(newest, id)
        soon += deepFolders
        if let f = folder, waiting.insert(f).inserted {
            if let until = rest[f], until > nowMillis() { resting.append((f, until)) } else { urgent.append(f) }
        }
        if id == 0 { line.broadcast() }
    }

    /// The folder of the list at a path; whole = false: the deepest one above it that is in the list. nil: it is in
    /// a place that is left out. (gate is held)
    private func find(_ path: String) -> (folder: Int, whole: Bool)? {
        guard let s = store, let r = real.indices.first(where: { path == real[$0] || path.hasPrefix(real[$0] + "/") }),
              !leaveOut.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) else { return nil }
        let steps = Array(path.utf8.dropFirst(real[r].utf8.count)).split(separator: 47)
        // Hidden folders and the ones only programs use change all the time and are of no interest.
        for step in steps {
            let out = step.withUnsafeBufferPointer { b -> Bool in
                let p = b.baseAddress!, dot = NameParts.dot(p, b.count)
                return p[0] == 46 || LeaveOut.programs.contains(LeaveOut.hash(p, b.count))
                    || dot < b.count && LeaveOut.packages.contains(LeaveOut.hash(p + dot + 1, b.count - dot - 1))
            }
            if out { return nil }
        }
        var at = r
        for step in steps {
            guard let i = child(s, at, step) else { return (at, false) }
            let f = s.folder(i)
            guard f != NameStore.none else { return nil }
            at = Int(f)
        }
        return (at, true)
    }

    private func child(_ s: NameStore, _ f: Int, _ name: ArraySlice<UInt8>) -> Int? {
        name.withUnsafeBufferPointer { b in
            func fits(_ i: Int) -> Bool {
                guard s.flags[i] & (NameStore.Flag.gone | NameStore.Flag.folder) == NameStore.Flag.folder else { return false }
                let (p, n) = s.name(i)
                return n == b.count && memcmp(p, b.baseAddress!, n) == 0
            }
            let from = Int(s.fFirst[f])
            guard s.fCount[f] > 0 else { return nil }
            for i in from..<from + Int(s.fCount[f]) where fits(i) { return i }
            for i in s.looseFrom..<max(s.names, s.looseFrom) where s.above[i] == UInt32(f) && fits(i) { return i }
            return nil
        }
    }

    // MARK: The threads that look

    /// One thread only for what just changed, so a walk never makes a new file wait; a few more for the walk.
    private func work() {
        let more = min(4, max(2, ProcessInfo.processInfo.activeProcessorCount / 2))
        line.lock(); let mine = generation; line.unlock()
        for k in 0...more {
            let t = Thread {
                FileIndex.neverFetch()
                let listing = Listing()
                while let (f, lane) = self.next(k == 0, mine) {
                    autoreleasepool { self.look(f, lane, listing, mine) }
                }
            }
            t.stackSize = 512 << 10; t.qualityOfService = k == 0 ? .default : .utility; t.name = "velodive.files.\(k)"
            t.start()
        }
    }

    private enum Lane { case urgent, soon, slow }

    private func next(_ onlyFresh: Bool, _ mine: Int) -> (UInt32, Lane)? {
        line.lock(); defer { line.unlock() }
        while mine == generation {
            if !paused {
                if !resting.isEmpty {
                    let now = nowMillis()
                    urgent += resting.filter { $0.until <= now }.map(\.folder)
                    resting.removeAll { $0.until <= now }
                }
                if urgentAt < urgent.count {
                    let f = urgent[urgentAt]
                    urgentAt += 1; waiting.remove(f); busy += 1
                    if urgentAt == urgent.count { urgent.removeAll(keepingCapacity: true); urgentAt = 0 }
                    return (f, .urgent)
                }
                if soonAt < soon.count {
                    let f = soon[soonAt]
                    soonAt += 1; busy += 1
                    if soonAt == soon.count { soon.removeAll(keepingCapacity: true); soonAt = 0 }
                    return (f, .soon)
                }
                if !onlyFresh, slowAt < slow.count {
                    let f = slow[slowAt]
                    slowAt += 1; busy += 1; busySlow += 1
                    if slowAt == slow.count { slow.removeAll(keepingCapacity: true); slowAt = 0 }
                    return (f, .slow)
                }
            }
            if resting.isEmpty { line.wait() } else { line.wait(until: Date().addingTimeInterval(0.2)) }
        }
        return nil
    }

    /// Was everything stopped or forgotten since? Then a folder's number may be another folder's by now, or
    /// nobody's. (gate is held, so nobody can take the list away until it is let go.)
    private func isOver(_ mine: Int) -> Bool { line.lock(); defer { line.unlock() }; return mine != generation }

    private func look(_ f: UInt32, _ lane: Lane, _ listing: Listing, _ mine: Int) {
        gate.lock()
        guard !isOver(mine) else { gate.unlock(); return }
        var path = store?.path(folder: Int(f), roots: real)
        if let p = path, let top = closed.first(where: { p == $0 || p.hasPrefix($0 + "/") }) {
            path = nil
            line.lock(); owed.insert(top); line.unlock()
        }
        gate.unlock()
        let began = nowMillis()
        var new: [UInt32] = [], moved: [UInt32] = [], cost = 0.0
        if let path = path {
            let outcome = listing.read(path, leaveOut: leaveOut)
            cost = nowMillis() - began
            gate.lock()
            guard !isOver(mine) else { gate.unlock(); return }
            // Moved while we looked: what was read may be another folder's.
            let still = store?.path(folder: Int(f), roots: real) == path
            if !still { line.lock(); if mine == generation, waiting.insert(f).inserted { urgent.append(f) }; line.unlock() }
            else if outcome == .fine { (new, moved) = apply(listing, Int(f), deep: lane != .urgent) }
            else if outcome == .gone, let s = store, s.fAbove[Int(f)] != NameStore.none { leave(s, Int(s.fName[Int(f)])) }
            line.lock(); let more = urgentAt < urgent.count; line.unlock()
            if unsettled, !more || nowMillis() - settledAt > 250 { settle() }
            show()
            gate.unlock()
        }
        line.lock()
        guard mine == generation else { line.unlock(); return }
        busy -= 1
        if lane == .slow { busySlow -= 1; slow += new } else { soon += new }
        slow += moved
        // A big folder that changes all the time (a download running) is looked at a twentieth of the time at most.
        if cost > 15 { rest[f] = nowMillis() + cost * 20 } else if !rest.isEmpty { rest[f] = nil }
        let slowDone = slowAt == slow.count && busySlow == 0
        if busy == 0, slowDone, urgentAt == urgent.count, soonAt == soon.count, resting.isEmpty { settled = newest }
        let over = slowDone && (walkingHome || walkingTops)
        if !new.isEmpty || !moved.isEmpty || busy == 0 { line.broadcast() }
        line.unlock()
        if over { control.async { self.walked() } }
    }

    // MARK: Changing the list (gate is held)

    /// Brings one folder of the list in line with what is on the disk. Returns the folders to look into next:
    /// the new ones (deep: all of them), and those that were moved here with everything in them.
    private func apply(_ l: Listing, _ f: Int, deep: Bool) -> (new: [UInt32], moved: [UInt32]) {
        guard let s = store, !full else { return ([], []) }
        guard s.names + l.items.count < NameStore.roomNames, s.folders + l.items.count < NameStore.roomFolders,
              Int(s.start[s.names]) + l.bytes.count + l.items.count * 4 < NameStore.roomBytes else {
            full = true
            Log.error("file list: more names than it can hold (\(live))", "files")
            return ([], [])
        }
        if l.isProject != (s.fMarks[f] & NameStore.Mark.project != 0) {
            s.fMarks[f] ^= NameStore.Mark.project
            if s.fCount[f] == 0 { s.settle(f, s.fAbove[f] == NameStore.none ? -1 : Int(s.fAbove[f])) } else { unsettled = true }
        }
        var new: [UInt32] = [], moved: [UInt32] = []
        let first = Int(s.fFirst[f]), count = Int(s.fCount[f]), F = UInt32(f)
        var known: [Int] = []
        for i in first..<first + count where s.flags[i] & NameStore.Flag.gone == 0 { known.append(i) }
        // (A folder that had nothing in it gets its first names side by side: then none are among the loose ones.)
        if count > 0 { for i in s.looseFrom..<max(s.names, s.looseFrom) where s.above[i] == F && s.flags[i] & NameStore.Flag.gone == 0 && (i < first || i >= first + count) { known.append(i) } }

        l.bytes.withUnsafeBufferPointer { bytes in
            func add(_ it: Listing.Item) {
                let (g, wasMoved) = self.add(it, bytes.baseAddress!, F, s)
                if g != NameStore.none, !it.later { if wasMoved { moved.append(g) } else { new.append(g) } }
            }
            guard !known.isEmpty else {
                // The first look: everything side by side.
                let from = s.names
                l.items.forEach(add)
                s.fFirst[f] = UInt32(from); s.fCount[f] = UInt32(s.names - from)
                return
            }
            func same(_ i: Int, _ it: Listing.Item) -> Bool {
                let (p, n) = s.name(i)
                return n == it.name && memcmp(p, bytes.baseAddress! + it.at, n) == 0
            }
            // Mostly the same names come in the same order. From the first one that doesn't, look them up.
            var at = 0, places: [UInt64: Int] = [:], found = [Bool](repeating: false, count: known.count)
            for it in l.items {
                var hit = -1
                if places.isEmpty, at < known.count, same(known[at], it) { hit = at; at += 1 } else {
                    if places.isEmpty {
                        for k in at..<known.count { let (p, n) = s.name(known[k]); places[FileIndex.exact(p, n)] = k }
                        if places.isEmpty { places[0] = -1 }
                    }
                    if let k = places[FileIndex.exact(bytes.baseAddress! + it.at, it.name)], k >= 0, !found[k], same(known[k], it) { hit = k }
                }
                guard hit >= 0 else { add(it); self.changes += 1; continue }
                found[hit] = true
                let i = known[hit], g = s.folder(i)
                let alike = (s.flags[i] ^ it.flags) & (NameStore.Flag.folder | NameStore.Flag.kind) == 0
                    && (g != NameStore.none) == it.enter && (g == NameStore.none || s.fID[Int(g)] == it.id)
                guard alike else { self.leave(s, i); add(it); continue }       // another thing with the same name
                if s.changed[i] != it.changed || s.made[i] != it.made { s.changed[i] = it.changed; s.made[i] = it.made; self.changes += 1 }
                if deep, g != NameStore.none, !it.later { new.append(g) }
            }
            for k in known.indices where !found[k] { self.leave(s, known[k]) }
        }
        return (new, moved)
    }

    private static func exact(_ p: UnsafePointer<UInt8>, _ n: Int) -> UInt64 {
        var h: UInt64 = 0xCBF2_9CE4_8422_2325
        for i in 0..<n { h = (h ^ UInt64(p[i])) &* 0x100_0000_01B3 }
        return h
    }

    /// Adds one line behind the others. Returns its folder number when it is a folder to look into.
    private func add(_ it: Listing.Item, _ from: UnsafePointer<UInt8>, _ f: UInt32, _ s: NameStore) -> (UInt32, moved: Bool) {
        let i = s.names
        var at = Int(s.start[i]), g = NameStore.none, moved = false
        s.mask[i] = it.mask; s.above[i] = f; s.changed[i] = it.changed; s.made[i] = it.made; s.flags[i] = it.flags
        if it.flags & NameStore.Flag.folder != 0 {
            if it.enter {
                if homeDone, let old = wanderer(it.id, to: Int(f), s) { g = UInt32(old); moved = true } else { g = UInt32(s.folders) }
            }
            UnsafeMutableRawPointer(s.bytes + at).storeBytes(of: g, as: UInt32.self)
            at += 4
        }
        memcpy(s.bytes + at, from + it.at, it.all)
        s.start[i + 1] = UInt32(at + it.all)
        s.names = i + 1
        live += 1
        guard g != NameStore.none else { return (g, false) }
        let k = Int(g)
        if moved {
            let old = Int(s.fName[k])
            if s.flags[old] & NameStore.Flag.gone == 0 { s.flags[old] |= NameStore.Flag.gone; live -= 1 }
            s.fName[k] = UInt32(i); s.fAbove[k] = f; s.fMarks[k] &= ~NameStore.Mark.gone
            unsettled = true
        } else {
            s.fAbove[k] = f; s.fName[k] = UInt32(i); s.fFirst[k] = 0; s.fCount[k] = 0; s.fID[k] = it.id; s.fMarks[k] = 0
            s.folders = k + 1
        }
        s.settle(k, Int(f))
        return (g, moved)
    }

    /// The folder with this number on the disk, if the list has it somewhere else: it was moved or renamed.
    private func wanderer(_ id: UInt64, to f: Int, _ s: NameStore) -> Int? {
        guard id != 0 else { return nil }
        func root(_ g: Int) -> Int { var at = g, n = 0; while s.fAbove[at] != NameStore.none, n < 200 { at = Int(s.fAbove[at]); n += 1 }; return at }
        for g in roots.count..<max(s.folders, roots.count) where s.fID[g] == id {
            // Never into itself (two moves heard of in the wrong order), and numbers only count on one disk.
            var at = f, n = 0
            while n < 200 { if at == g { return nil }; if s.fAbove[at] == NameStore.none { break }; at = Int(s.fAbove[at]); n += 1 }
            return root(g) == at ? g : nil
        }
        return nil
    }

    /// Takes one line out; a folder takes everything in it along.
    private func leave(_ s: NameStore, _ i: Int) {
        guard s.flags[i] & NameStore.Flag.gone == 0 else { return }
        let g = s.folder(i)
        s.flags[i] |= NameStore.Flag.gone
        live -= 1; changes += 1
        guard g != NameStore.none, Int(s.fName[Int(g)]) == i else { return }
        s.fMarks[Int(g)] |= NameStore.Mark.gone
        s.fPlace[Int(g)] = 0
        unsettled = true
    }

    // MARK: For tests

    /// A list that was never on a disk.
    func fill(_ make: (_ add: (_ folder: Int, _ name: String, _ isFolder: Bool, _ changed: Double) -> Int) -> Void) {
        gate.lock(); defer { gate.unlock() }
        guard let s = NameStore() else { return }
        for i in roots.indices { s.fAbove[i] = NameStore.none; s.fName[i] = NameStore.none; s.settle(i, -1) }
        s.folders = roots.count
        store = s
        let l = Listing()
        make { folder, name, isFolder, changed in
            guard let it = l.made(name, isFolder: isFolder, changed) else { return -1 }
            let g = l.bytes.withUnsafeBufferPointer { self.add(it, $0.baseAddress!, UInt32(folder), s).0 }
            if l.isProject { s.fMarks[folder] |= NameStore.Mark.project }
            return g == NameStore.none ? -1 : Int(g)
        }
        line.lock(); homeDone = true; tellFinished(); line.unlock()
        settle(); show()
    }
}

extension Listing {
    /// One item without a disk.
    func made(_ name: String, isFolder: Bool, _ changed: Double) -> Item? {
        clear()
        let u = Array(name.utf8)
        u.withUnsafeBufferPointer { add($0.baseAddress!, u.count, folder: isFolder, Int(changed), Int(changed), 0, 0, otherDisk: false) }
        return items.first
    }
}
