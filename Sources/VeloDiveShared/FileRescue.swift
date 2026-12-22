// Nothing a command destroys is lost: before a line that can write over files, VeloDive keeps an
// instant copy of each file in danger (APFS copies share the disk space, 2000 files take 0.15 s).
// After it, every file whose content is nowhere any more goes to the Trash from that copy; the other
// copies are thrown away. One rule for every program: `>`, mv -f, cp -f, ditto, sips, textutil, tar,
// unzip, two files of one name in one line, and a copy followed by rm.
//
// Before (22 Dec 2026) only a file already standing where a forced mv went was looked after, and it
// was put in the Trash BEFORE the line ran: a line that failed, or that moved that very file away
// first, then broke. A line that only deletes (rm on its own) is left alone: that is what was asked.

import CryptoKit
import Darwin
import Foundation

public final class FileRescue {
    private struct Kept { var item: FolderLook.Item; var copy: String }
    private var kept: [Kept] = []
    private var rooms: [dev_t: URL] = [:]
    /// Rooms that hold a file's only copy: nothing else could be done with it, so they stay.
    private var last: Set<dev_t> = []
    private var copied: Int64 = 0
    private let named: [String]
    /// Not every file in danger could be kept (too many, still in iCloud, too big for this disk).
    public private(set) var incomplete = false
    /// Why the line must not run: a file it would replace can't be kept.
    public private(set) var refusal: String?

    static let mostFiles = 10_000
    static let mostBytes: Int64 = 300_000_000      // only on disks without instant copies

    /// nil when the line can't write over anything.
    public init?(_ command: String) {
        guard let risk = ShellGuard.atRisk(command) else { return nil }
        named = risk.named
        incomplete = risk.unknown
        var seen: Set<String> = []
        for path in risk.targets where seen.insert(path).inserted {
            guard let i = FolderLook.item(path), !i.folder else { continue }
            guard keep(i, links: true) else {
                refusal = "“\(FolderLook.name(path))” is already there and VeloDive couldn't keep a copy of it, so nothing was replaced. Use another name, or ask them."
                return
            }
        }
        var others = FileRescue.files(in: risk.named, most: FileRescue.mostFiles)
        // What a folder copied over another one would replace, also deep inside Documents or Downloads.
        for (from, to) in risk.over {
            for f in FileRescue.files(in: [from], most: FileRescue.mostFiles).paths { others.paths.append(to + f.dropFirst(from.count)) }
        }
        for path in others.paths where seen.insert(path).inserted {
            if let i = FolderLook.item(path), !i.folder, !keep(i) { incomplete = true }
        }
        if others.cut { incomplete = true }
    }

    deinit { drop() }

    /// Throws the copies away.
    public func drop() {
        for (disk, r) in rooms where !last.contains(disk) { try? FileManager.default.removeItem(at: r) }
        rooms = [:]; kept = []
    }

    /// A Mac's disk sees "Report.txt" and "report.txt" as one name.
    private static func key(_ p: String) -> String { p.precomposedStringWithCanonicalMapping.lowercased() }

    /// Puts what the line destroyed in the Trash, and corrects the report with what is known now.
    public func settle(_ c: inout FileChanges) {
        var gone = Set(c.gone.map(FileRescue.key)), replaced = Set(c.replaced.map(FileRescue.key)), made = Set(c.made.map(FileRescue.key))
        var trashed: [String] = [], found: [(old: String, now: String)] = []
        // Files by size, and their content's fingerprint once it is asked for.
        var bySize: [Int64: [String]]?, prints: [String: Data] = [:]
        func fingerprint(_ p: String) -> Data { if let d = prints[p] { return d }; let d = FileRescue.fingerprint(p); prints[p] = d; return d }
        for k in kept {
            let old = k.item, now = FolderLook.item(old.path)
            var place: String? = now.flatMap { $0.id == old.id ? old.path : nil }
            if place == nil { place = FolderLook.whereIs(old.disk, old.number) }
            if let p = place, let i = FolderLook.item(p) {
                if i.size == old.size && i.changed == old.changed { continue }
                if FileRescue.starts(p, with: k.copy, old.size) {        // saved again, or text added at its end
                    if replaced.remove(FileRescue.key(p)) != nil, i.size != old.size { c.edited.append(p) }
                    continue
                }
            } else {
                // Its number is gone. The same content under another number: it was copied, then removed.
                if bySize == nil {
                    bySize = [:]
                    for f in FileRescue.files(in: c.made + c.replaced + named, most: 2 * FileRescue.mostFiles).paths {
                        if let i = FolderLook.item(f), !i.folder { bySize![i.size, default: []].append(f) }
                    }
                }
                let same = bySize?[old.size] ?? [], own = FolderLook.name(old.path)
                let twin = same.first { FolderLook.name($0) == own && FileRescue.starts($0, with: k.copy, old.size) }
                    ?? (old.size == 0 ? nil : same.first { fingerprint($0) == fingerprint(k.copy) })
                if let twin = twin { found.append((old.path, twin)); if FileRescue.key(twin) == FileRescue.key(old.path) { replaced.remove(FileRescue.key(twin)) }; continue }
            }
            guard bin(k) else {
                // No Trash there (many network and USB disks have none) or no room left: next to the new one.
                if let at = beside(k) {
                    c.setAside.append(FileChanges.Move(from: old.path, to: at))
                    replaced.remove(FileRescue.key(old.path)); gone.remove(FileRescue.key(old.path))
                    continue
                }
                last.insert(old.disk)
                Log.info("run: “\(FolderLook.name(old.path))” was written over; its old version is in \(rooms[old.disk]?.path ?? "?")", "control")
                if !replaced.contains(FileRescue.key(old.path)), !gone.contains(FileRescue.key(old.path)) { replaced.insert(FileRescue.key(old.path)); c.replaced.append(old.path) }
                continue
            }
            replaced.remove(FileRescue.key(old.path)); gone.remove(FileRescue.key(old.path))
            trashed.append(old.path)
        }
        // Copied, then removed: that is a move, of a file or of a whole folder.
        for (old, now) in found where gone.contains(FileRescue.key(old)) && made.remove(FileRescue.key(now)) != nil {
            gone.remove(FileRescue.key(old))
            c.moved.append(FileChanges.Move(from: old, to: now))
        }
        for folder in c.gone where gone.contains(FileRescue.key(folder)) {
            let inside = found.filter { $0.old.hasPrefix(folder + "/") }
            guard let first = inside.first, !trashed.contains(where: { $0.hasPrefix(folder + "/") }) else { continue }
            let tail = String(first.old.dropFirst(folder.count))
            guard first.now.hasSuffix(tail) else { continue }
            let to = String(first.now.dropLast(tail.count))
            guard inside.allSatisfy({ $0.now == to + $0.old.dropFirst(folder.count) }) else { continue }
            gone.remove(FileRescue.key(folder)); made.remove(FileRescue.key(to))
            c.moved.append(FileChanges.Move(from: folder, to: to, folder: true))
        }
        c.gone.removeAll { !gone.contains(FileRescue.key($0)) }
        c.replaced.removeAll { !replaced.contains(FileRescue.key($0)) }
        c.made.removeAll { !made.contains(FileRescue.key($0)) }
        c.trashed += trashed
        c.unkept = incomplete
    }

    // MARK: Copies

    private func keep(_ i: FolderLook.Item, links: Bool = false) -> Bool {
        var s = stat()
        // A file still in iCloud isn't here to copy; asking for it would download it.
        guard kept.count < FileRescue.mostFiles, lstat(i.path, &s) == 0,
              (s.st_mode & S_IFMT) == S_IFREG || (links && (s.st_mode & S_IFMT) == S_IFLNK), s.st_flags & UInt32(SF_DATALESS) == 0 else { return false }
        guard let room = room(for: i) else { return false }
        let copy = room.path + "/\(kept.count)"
        if clonefile(i.path, copy, UInt32(CLONE_NOFOLLOW)) != 0 {
            guard copied + i.size <= FileRescue.mostBytes, copyfile(i.path, copy, nil, copyfile_flags_t(COPYFILE_ALL)) == 0 else { return false }
            copied += i.size
        }
        kept.append(Kept(item: i, copy: copy))
        return true
    }

    /// A folder of its own on the same disk, out of the person's sight.
    private func room(for i: FolderLook.Item) -> URL? {
        if let r = rooms[i.disk] { return r }
        let r = try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: URL(fileURLWithPath: i.path), create: true)
        rooms[i.disk] = r
        return r
    }

    /// "plan (before).txt" next to where it was.
    private func beside(_ k: Kept) -> String? {
        guard let room = rooms[k.item.disk] else { return nil }
        let path = k.item.path, name = FolderLook.name(path) as NSString, folder = FolderLook.parent(path)
        let copy = [k.copy, room.path + "/t" + FolderLook.name(k.copy) + "/" + (name as String)].first { FolderLook.item($0) != nil }
        guard let from = copy, FolderLook.item(folder)?.folder == true else { return nil }
        for n in 1...50 {
            let to = folder + "/" + name.deletingPathExtension + (n == 1 ? " (before)" : " (before \(n))") + (name.pathExtension.isEmpty ? "" : "." + name.pathExtension)
            if renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 { return to }
            if errno != EEXIST { return nil }
        }
        return nil
    }

    private func bin(_ k: Kept) -> Bool {
        guard let room = rooms[k.item.disk] else { return false }
        let own = room.appendingPathComponent("t" + (k.copy as NSString).lastPathComponent)
        let named = own.appendingPathComponent(FolderLook.name(k.item.path))
        do {
            try FileManager.default.createDirectory(at: own, withIntermediateDirectories: false)
            try FileManager.default.moveItem(atPath: k.copy, toPath: named.path)
            try FileManager.default.trashItem(at: named, resultingItemURL: nil)
            return true
        } catch {
            Log.info("run: \(error.localizedDescription)", "control")
            return false
        }
    }

    /// The first `size` bytes of `path` are what the copy holds.
    private static func starts(_ path: String, with copy: String, _ size: Int64) -> Bool {
        guard let i = FolderLook.item(path), !i.folder, i.size >= size else { return false }
        guard let a = FileHandle(forReadingAtPath: path), let b = FileHandle(forReadingAtPath: copy) else { return false }
        defer { a.closeFile(); b.closeFile() }
        while true {
            let same: Bool? = autoreleasepool {
                let y = b.readData(ofLength: 1 << 20)
                return y.isEmpty ? nil : a.readData(ofLength: y.count) == y
            }
            guard let s = same else { return true }
            if !s { return false }
        }
    }

    private static func fingerprint(_ path: String) -> Data {
        guard let f = FileHandle(forReadingAtPath: path) else { return Data(path.utf8) }
        defer { f.closeFile() }
        var h = SHA256()
        while autoreleasepool(invoking: { let d = f.readData(ofLength: 1 << 20); h.update(data: d); return !d.isEmpty }) {}
        return Data(h.finalize())
    }

    /// These files, and every file in these folders, the ones lying nearest first; hidden ones too
    /// (`rm -r` takes them along unseen). `cut`: there were more.
    private static func files(in places: [String], most: Int) -> (paths: [String], cut: Bool) {
        var out: [String] = [], queue = places, seen: Set<String> = [], n = 0, wide = false
        while n < queue.count {
            let place = queue[n]; n += 1
            guard seen.insert(place).inserted else { continue }
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: place) else {
                if let i = FolderLook.item(place), !i.folder { out.append(place) }
                continue
            }
            // The home folder and its main folders: only what lies in them directly.
            wide = ShellGuard.isMainFolder(place)
            for name in names where !(name.hasPrefix(".") && (wide || name.hasPrefix("._") || [".DS_Store", ".localized", ".Trash"].contains(name))) {
                let p = place + "/" + name
                var s = stat()
                guard lstat(p, &s) == 0 else { continue }
                if (s.st_mode & S_IFMT) == S_IFDIR { if !wide { queue.append(p) } }
                else if (s.st_mode & S_IFMT) == S_IFREG { out.append(p) }
                if out.count >= most || queue.count >= 4 * most { return (out, true) }
            }
        }
        return (out, false)
    }
}

extension ShellGuard {
    /// The files a line should take away from where they are (mv, rm, trash).
    public static func movedAway(_ command: String) -> [String] {
        guard case .allow = check(command) else { return [] }
        return simpleCommands(command).flatMap { cmd -> [String] in
            let (name, args) = parts(cmd), names = args.filter { !$0.text.hasPrefix("-") && !$0.text.isEmpty }
            return ["mv", "rm", "trash"].contains(name) ? (name == "mv" ? Array(names.dropLast()) : names).flatMap { expand($0) } : []
        }
    }

    static func isMainFolder(_ path: String) -> Bool {
        let home = NSHomeDirectory()
        return path == home || mainFolders.contains { home + "/" + $0 == path }
    }

    /// What an allowed line could write over, or nil when it can't (mkdir, touch, a plain mv or cp,
    /// which never replace, rm alone). When it can, everything it names is in danger, whatever each
    /// program would do with it: where a line writes can depend on what its first half did.
    /// `targets`: files that certainly stand where it writes. `named`: every file and folder named.
    /// `over`: a folder and the place its content is copied to. `unknown`: it unpacks into a main folder.
    static func atRisk(_ command: String) -> (targets: [String], named: [String], over: [(from: String, to: String)], unknown: Bool)? {
        guard case .allow(_, let used) = check(command) else { return nil }
        var targets: [String] = [], named: [String] = [], over: [(from: String, to: String)] = [], unknown = false, writes = false
        let copies = used.contains { ["mv", "cp", "ditto", "ln", "zip", "tar", "sips", "textutil"].contains($0) }
        func isFolder(_ p: String) -> Bool { var d: ObjCBool = false; return FileManager.default.fileExists(atPath: p, isDirectory: &d) && d.boolValue }
        for cmd in simpleCommands(command) {
            for case .file(let w, .write) in cmd { targets.append(absolute(w.text)); writes = true }
            let (name, args) = parts(cmd)
            guard programs[name] == .write, name != "chmod" else { continue }
            let names = args.filter { !$0.text.hasPrefix("-") && !$0.text.isEmpty }
            let flags = args.filter { $0.text.hasPrefix("-") }.map { $0.text }
            for p in names.flatMap({ expand($0) }) where p != NSHomeDirectory() { named.append(p) }
            switch name {
            case "mv", "cp", "ditto", "ln":
                guard name == "ditto" || flags.contains(where: { !$0.hasPrefix("--") && $0.contains("f") }), names.count >= 2, let last = names.last, !last.glob else { break }
                writes = true
                let dest = absolute(last.text), into = name != "ditto" && isFolder(dest)
                for w in names.dropLast() {
                    for source in expand(w) {
                        let target = into ? dest + "/" + FolderLook.name(source) : dest
                        if isFolder(source) { over.append((source, target)); if into && name == "cp" { over.append((source, dest)) } }
                        else if target != source, !sameFile(source, target), !isFolder(target) { targets.append(target) }
                    }
                }
            // Deleted in the same line as a copy: is the copy whole?
            case "rm", "rmdir": if copies { writes = true }
            case "sips":
                // Only asking for the size (-g) changes nothing.
                if !(flags.contains("-g") || flags.contains("--getProperty")) || flags.count > 2 { writes = true }
            case "tar", "unzip":
                guard name == "unzip" || args.first.map({ !$0.text.contains("t") || $0.text.contains("x") || $0.text.contains("c") }) == true else { break }
                writes = true
                if (unpacksIntoHome(name, args) && args.first?.text.contains("c") != true) || names.contains(where: { isMainFolder(absolute($0.text)) }) { unknown = true }
            case "textutil":
                writes = true
                // It writes next to the file it reads, under a name of its own.
                for p in names.flatMap({ expand($0) }) where !isFolder(p) { named.append(contentsOf: beside(p)) }
            case "zip":
                writes = true
                if let z = names.first.map({ absolute($0.text) }), (z as NSString).pathExtension.isEmpty { named.append(z + ".zip") }
            case "screencapture": writes = true
            default: break
            }
        }
        guard writes else { return nil }
        return (targets: targets, named: named, over: over, unknown: unknown)
    }

    /// Where a cp line should have put each file it names, for the ones it names one by one.
    public static func copied(_ command: String) -> [(from: String, to: String)] {
        guard case .allow = check(command) else { return [] }
        var out: [(from: String, to: String)] = []
        for cmd in simpleCommands(command) {
            let (name, args) = parts(cmd)
            let names = args.filter { !$0.text.hasPrefix("-") && !$0.text.isEmpty }
            guard name == "cp", names.count >= 2, let last = names.last else { continue }
            let dest = absolute(last.text), into = FolderLook.item(dest)?.folder == true
            for w in names.dropLast() {
                for source in expand(w) { out.append((from: source, to: into ? dest + "/" + FolderLook.name(source) : dest)) }
            }
        }
        return out
    }

    /// Files in the same folder with the same name and another ending.
    private static func beside(_ path: String) -> [String] {
        let folder = FolderLook.parent(path), stem = (FolderLook.name(path) as NSString).deletingPathExtension
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        return names.filter { ($0 as NSString).deletingPathExtension == stem }.map { folder + "/" + $0 }
    }

    /// "report.txt" and "Report.txt" are one file on a Mac: changing the capitals replaces nothing.
    private static func sameFile(_ a: String, _ b: String) -> Bool {
        guard let x = FolderLook.item(a), let y = FolderLook.item(b) else { return false }
        return x.id == y.id
    }
}
