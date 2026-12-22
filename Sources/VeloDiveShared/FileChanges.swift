// What a command line really did to the person's files, seen by VeloDive itself: the folders it
// names are listed before and after it, and the two lists are compared.
//
// Until 22 Dec 2026 "exit 0" counted as proof. A clean-up left two sound files loose, the model wrote
// done, and the run was recorded as a success; a rename dropped ".txt" the same way. Rules in the
// prompt fix one case each. The folder itself says what happened, whatever was asked.
//
// Files are followed by their file number (inode), so a move or a rename is known for certain and is
// never guessed from names: the Mac itself says where that file is now, also when it went to a folder
// nobody listed. Listing takes a few milliseconds; nothing is opened or read.
// What a command would destroy is kept first: FileRescue.swift.

import Darwin
import Foundation

public struct FileChanges: Equatable {
    public struct Move: Equatable {
        public var from: String, to: String, folder: Bool
        public init(from: String, to: String, folder: Bool = false) { self.from = from; self.to = to; self.folder = folder }
    }

    /// Items now in another folder. What travelled inside a moved folder is part of that one move.
    public var moved: [Move] = []
    /// Items in the same folder under a new name.
    public var renamed: [Move] = []
    /// New files and folders.
    public var made: [String] = []
    /// Items that exist nowhere any more.
    public var gone: [String] = []
    /// Items the command put in the Trash.
    public var binned: [String] = []
    /// Names whose content is another one now, with the earlier content nowhere.
    public var replaced: [String] = []
    /// The same, or deleted next to a copy or move, but the earlier file is in the Trash (FileRescue).
    public var trashed: [String] = []
    /// The same where there is no Trash: from its old name to where its old version lies now.
    public var setAside: [Move] = []
    /// Files that got more text at their end or were saved again unchanged.
    public var edited: [String] = []
    /// Folders this command made that have nothing in them.
    public var emptyFolders: [String] = []
    /// Folders that couldn't be listed before or after (macOS is asking, too many items).
    public var unread: [String] = []
    /// The line could write over files, and not all of them could be kept or checked.
    public var unkept = false

    public init() {}

    /// Nothing was moved, renamed, added or taken away.
    public var nothing: Bool {
        moved.isEmpty && renamed.isEmpty && made.isEmpty && gone.isEmpty && binned.isEmpty && replaced.isEmpty && trashed.isEmpty && setAside.isEmpty && edited.isEmpty
    }

    /// - writes: the line can write into files that are there already (ShellGuard.overwrites).
    public static func between(_ a: FolderLook, _ b: FolderLook, writes: Bool) -> FileChanges {
        var c = FileChanges()
        c.unread = a.unread + b.unread.filter { !a.unread.contains($0) }
        var now: [String: FolderLook.Item] = [:]
        for item in b.items { now[item.path] = item }
        let byID = Dictionary(b.items.map { ($0.id, $0) }, uniquingKeysWith: { x, _ in x })
        let oldIDs = Set(a.items.map { $0.id }), oldPaths = Set(a.items.map { $0.path })
        // Where a folder went, or "" when it is nowhere: what lay in it is told with it.
        var went: [String: String] = [:]
        for old in a.items.sorted(by: { $0.path.count < $1.path.count }) {
            let same = now[old.path]
            if let s = same, s.id == old.id {
                if writes, !old.folder, s.size != old.size || s.changed != old.changed { c.replaced.append(old.path) }
                continue
            }
            let to = byID[old.id]?.path ?? FolderLook.place(of: old)
            if to == old.path { continue }          // its folder couldn't be listed now, but there it is
            if old.folder { went[old.path] = to ?? "" }
            let parent = FolderLook.parent(old.path)
            if let place = went[parent], to == nil ? place.isEmpty : to == place + "/" + FolderLook.name(old.path) { continue }
            guard let to = to else { c.gone.append(old.path); continue }
            let move = Move(from: old.path, to: to, folder: old.folder && !old.package)
            if to.contains("/.Trash/") || to.contains("/.Trashes/") { c.binned.append(old.path) }
            else if FolderLook.parent(to) == parent { c.renamed.append(move) }
            else { c.moved.append(move) }
        }
        for item in b.items where !oldIDs.contains(item.id) {
            if oldPaths.contains(item.path) { c.replaced.append(item.path) } else { c.made.append(item.path) }
        }
        // To another disk a file gets a new number, but keeps its name, size and date.
        var gone = Set(c.gone), made = Set(c.made)
        let news = Dictionary(grouping: c.made) { FolderLook.name($0) }
        for old in a.items where gone.contains(old.path) {
            guard let to = news[FolderLook.name(old.path)]?.first(where: { p in
                guard made.contains(p), let n = now[p], n.size == old.size, n.folder == old.folder else { return false }
                return n.disk == old.disk ? n.changed == old.changed : abs(n.changed - old.changed) <= 2_000_000_000
            }) else { continue }
            c.moved.append(Move(from: old.path, to: to, folder: old.folder && !old.package))
            gone.remove(old.path); made.remove(to)
        }
        c.made.removeAll { !made.contains($0) }
        // Another file has that name now: replaced, not "gone".
        let over = Set(c.replaced)
        for path in c.gone where gone.contains(path) && now[path] != nil { gone.remove(path); if !over.contains(path) { c.replaced.append(path) } }
        c.gone.removeAll { !gone.contains($0) }
        let had = Set(a.items.filter { $0.folder }.map { $0.path } + a.folders)
        let filled = Set(b.items.map { FolderLook.parent($0.path) })
        c.emptyFolders = b.folders.filter { !had.contains($0) && !filled.contains($0) }.sorted()
        return c
    }
}

/// The items lying directly in some folders, at one moment.
public struct FolderLook {
    public struct Item {
        public var path: String
        public var disk: dev_t
        public var number: ino_t        // stays the same when it is moved or renamed
        public var size: Int64
        public var changed: Int64       // nanoseconds
        public var folder: Bool
        public var package: Bool        // a folder that people see as one file (.band, .rtfd, .app)
        public var id: String { "\(disk):\(number)" }
    }
    public var folders: [String] = []
    public var items: [Item] = []
    /// Folders that are there but couldn't be listed.
    public var unread: [String] = []

    /// More items than this in one folder: not compared (a look must stay quick).
    static let most = 20_000

    static func parent(_ path: String) -> String { (path as NSString).deletingLastPathComponent }
    static func name(_ path: String) -> String { (path as NSString).lastPathComponent }

    /// Files as people see them, and folders, lying directly in one folder.
    public func lying(in folder: String) -> (files: [String], folders: [String]) {
        let here = items.filter { FolderLook.parent($0.path) == folder }
        return (here.filter { !$0.folder || $0.package }.map { FolderLook.name($0.path) }.sorted(),
                here.filter { $0.folder && !$0.package }.map { FolderLook.name($0.path) }.sorted())
    }

    /// Lists the folders; all of them are `unread` when that isn't quick. The first look into Desktop,
    /// Documents or Downloads waits for the person's answer to macOS's question; the command itself
    /// handles that wait.
    public static func at(_ folders: [String], within seconds: Double = 0.8) -> FolderLook {
        final class Box { let lock = NSLock(); var look: FolderLook? }
        let box = Box(), ready = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let l = list(folders)
            box.lock.lock(); box.look = l; box.lock.unlock()
            ready.signal()
        }
        if ready.wait(timeout: .now() + seconds) == .success {
            box.lock.lock(); defer { box.lock.unlock() }
            if let l = box.look { return l }
        }
        var none = FolderLook()
        none.unread = folders
        return none
    }

    private static func list(_ folders: [String]) -> FolderLook {
        var look = FolderLook()
        for folder in folders {
            var st = stat()
            guard stat(folder, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { continue }
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder), names.count <= most else { look.unread.append(folder); continue }
            look.folders.append(folder)
            for name in names where !name.hasPrefix(".") && name != "Icon\r" {
                if let i = item(folder == "/" ? "/" + name : folder + "/" + name) { look.items.append(i) }
            }
        }
        return look
    }

    static func item(_ path: String) -> Item? {
        var s = stat()
        guard lstat(path, &s) == 0 else { return nil }
        let folder = (s.st_mode & S_IFMT) == S_IFDIR
        return Item(path: path, disk: s.st_dev, number: s.st_ino, size: Int64(s.st_size),
                    changed: Int64(s.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(s.st_mtimespec.tv_nsec), folder: folder,
                    package: folder && !(path as NSString).pathExtension.isEmpty
                        && (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isPackageKey]).isPackage) == true)
    }

    /// Where the file with this number is now, whatever its name; nil when it no longer exists.
    static func whereIs(_ disk: dev_t, _ number: ino_t) -> String? {
        let fd = open("/.vol/\(disk)/\(number)", O_EVTONLY | O_SYMLINK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &path) == 0 else { return nil }
        return String(cString: path)
    }

    /// The same, written the way the run line wrote it when it is still in that folder (a folder can
    /// be reached through a link, /tmp is /private/tmp).
    static func place(of old: Item) -> String? {
        guard let p = whereIs(old.disk, old.number) else { return nil }
        if let real = realpath(parent(old.path), nil) {
            defer { free(real) }
            if String(cString: real) == parent(p) { return parent(old.path) + "/" + name(p) }
        }
        return p.hasPrefix("/private/tmp/") ? String(p.dropFirst("/private".count)) : p
    }
}

extension ShellGuard {
    /// The folders whose contents an allowed line can change: every path a changing program or a
    /// `> file` names, and the folder it is in. Empty for a line that only looks.
    public static func foldersTouched(_ command: String) -> [String] {
        guard case .allow = check(command) else { return [] }
        var out: [String] = [], seen: Set<String> = []
        // A plain file is no folder: naming a hundred files must not push their destination off the list.
        func add(_ path: String) {
            guard !path.isEmpty, path != "/", seen.insert(path).inserted else { return }
            var folder: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &folder), !folder.boolValue { return }
            out.append(path)
        }
        for cmd in simpleCommands(command) {
            for case .file(let w, .write) in cmd { add(FolderLook.parent(absolute(w.text))) }
            let (name, args) = parts(cmd)
            guard programs[name] == .write, name != "chmod", name != "screencapture" else { continue }
            for w in args where !w.text.hasPrefix("-") && !w.text.isEmpty {
                let p = absolute(w.text)
                add(FolderLook.parent(p))
                if !w.glob { add(p) }
            }
            if unpacksIntoHome(name, args) { add(NSHomeDirectory()) }
        }
        return out
    }

    static func parts(_ cmd: [Token]) -> (name: String, args: [Word]) {
        let words = cmd.compactMap { t -> Word? in if case .word(let w) = t { return w }; return nil }
        return (words.first?.text ?? "", Array(words.dropFirst()))
    }

    /// unzip and tar without a place to unpack to: into the folder run lines start in.
    static func unpacksIntoHome(_ name: String, _ args: [Word]) -> Bool {
        (name == "unzip" && !args.contains { $0.text.hasPrefix("-d") }) || (name == "tar" && !args.contains { $0.text.hasPrefix("-C") })
    }

    static func simpleCommands(_ command: String) -> [[Token]] {
        guard case .ok(let tokens) = lex(command.trimmingCharacters(in: .whitespacesAndNewlines), home: NSHomeDirectory()) else { return [] }
        var commands: [[Token]] = [[]]
        for t in tokens { if case .op = t { commands.append([]) } else { commands[commands.count - 1].append(t) } }
        return commands.filter { !$0.isEmpty }
    }

    /// The full path without a slash at its end (run lines start in the home folder).
    static func absolute(_ text: String) -> String {
        var p = text.hasPrefix("/") ? text : NSHomeDirectory() + "/" + text
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        while p.contains("//") { p = p.replacingOccurrences(of: "//", with: "/") }
        return p
    }

    /// The files a name with * or ? stands for (a pattern is only ever in the last part of a path).
    static func expand(_ w: Word) -> [String] {
        let p = absolute(w.text)
        guard w.glob else { return [p] }
        let folder = FolderLook.parent(p), pattern = (p as NSString).lastPathComponent
            .replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        return names.filter { fnmatch(pattern, $0, FNM_PERIOD) == 0 }.map { folder + "/" + $0 }
    }
}
