// What this run did to the person's folders, kept by VeloDive from its own comparisons
// (FileChanges.swift) and never from what the model says. At the end VeloDive looks at those folders
// again itself: a done with files left behind is questioned once, and whatever still lies there when
// the run ends is said in VeloDive's own words. The model may leave a file; it can't hide it.
//
// Until 22 Dec 2026 the model was told what was left and its next "done" was simply believed: a
// clean-up ended with two sound files loose and was recorded as a success.

import Foundation
import VeloDiveShared

struct FileBook {
    struct Taken { var files: [String] = []; var to: Set<String> = [] }
    struct Left: Equatable { var folder: String; var files: [String]; var folders: [String] }
    struct Failed { var command: String; var label: String; var sources: [String]; var copies: [(from: String, to: String)] }

    /// Folders files were taken out of: which files, and the folders they went to.
    private(set) var from: [String: Taken] = [:]
    private(set) var failed: [Failed] = []
    /// What the model was already asked about; each thing is asked once.
    private var asked: Set<String> = []

    mutating func note(_ moves: [FileChanges.Move]) {
        for m in moves where !m.folder {
            let folder = FileBook.parent(m.from)
            from[folder, default: Taken()].files.append(FileBook.name(m.from))
            from[folder]!.to.insert(FileBook.parent(m.to))
        }
    }

    /// Commands whose failure leaves part of a job undone. mkdir and rmdir don't count.
    private static let working: Set<String> = ["mv", "cp", "ditto", "trash", "rm", "unzip", "zip", "tar", "sips", "textutil"]

    mutating func note(command: String, label: String, ok: Bool) {
        guard ShellGuard.programsIn(command).contains(where: { FileBook.working.contains($0) }) else { return }
        // A later one that worked put right what named files that weren't there, or was a copy.
        guard !ok else { failed.removeAll { $0.sources.isEmpty && $0.copies.isEmpty }; return }
        failed.append(Failed(command: command, label: label, sources: ShellGuard.movedAway(command).filter { FileBook.there($0) },
                             copies: ShellGuard.copied(command).filter { FileBook.there($0.from) }))
    }

    /// Failed steps nothing has put right: files they should have moved or deleted are still there, or
    /// a copy isn't (one that was there already, the same, is as good).
    var unsettled: [Failed] {
        failed.filter { f in
            if f.sources.isEmpty && f.copies.isEmpty { return true }
            return f.sources.contains { FileBook.there($0) } || f.copies.contains { !FileManager.default.contentsEqual(atPath: $0.from, andPath: $0.to) }
        }
    }

    /// What lies now in the folders this run took files out of, read from the disk. Not the ones it
    /// filled itself, nor the ones that are gone. Second: the ones that can't be read.
    func left() -> (seen: [Left], unread: [String]) {
        let filled = from.values.reduce(into: Set<String>()) { $0.formUnion($1.to) }
        let folders = from.keys.filter { !filled.contains($0) }.sorted()
        guard !folders.isEmpty else { return ([], []) }
        let look = FolderLook.at(folders)
        return (look.folders.map { f in let l = look.lying(in: f); return Left(folder: f, files: l.files, folders: l.folders) }, look.unread)
    }

    /// The left-over files that look forgotten rather than chosen: the rest of a sorting (four or
    /// more files of different kinds went to different folders), or fewer files of the kind that was
    /// moved than went. Files the person picked by name are their choice, and so is the rest.
    /// When their words name kinds ("the pictures"), only files of those kinds can be forgotten.
    func forgotten(_ request: String, _ seen: [Left]) -> [Left] {
        let scope = FileScope(request)
        return seen.compactMap { l in
            guard let t = from[l.folder], t.files.count >= 2 else { return nil }
            let files = l.files.filter { scope.covers($0) }
            let sorting = Set(t.files.map(FileBook.kind)).count >= 2 && t.to.count >= 2
            let endings = Set(t.files.map(FileBook.ending))
            let same = scope.byKind ? files : files.filter { endings.contains(FileBook.ending($0)) }
            let rest = sorting && (t.files.count >= 4 || files.count < t.files.count) ? files : same.count < t.files.count ? same : []
            guard !rest.isEmpty, !FileBook.picked(request, t.files, over: rest) else { return nil }
            return Left(folder: l.folder, files: rest, folders: [])
        }
    }

    /// Asked when the model says done; nil when nothing is open or it was asked already.
    mutating func question(_ request: String) -> String? {
        guard !from.isEmpty || !failed.isEmpty else { return nil }
        var open: [String] = []
        for l in forgotten(request, left().seen) where asked.insert(l.folder + "\n" + l.files.joined(separator: "\n")).inserted {
            open.append("VeloDive looked into “\(FileBook.name(l.folder))” itself: still loose there: \(FileFacts.few(l.files, most: 25)) "
                        + "(\(FileBook.count(l.files.count, "file"))). Read their request again: if it covers these too, take care of them now. "
                        + "If it names other files only, don't touch these: write done again and say they stayed.")
        }
        for f in unsettled where asked.insert("failed\n" + f.command).inserted {
            open.append("This step failed and nothing has put it right: \(PlannerPrompt.clip(f.command, 200)). Do it now another way, or write done again and say plainly what didn't work.")
        }
        return open.isEmpty ? nil : open.joined(separator: " ")
    }

    /// The closing words with what VeloDive itself found added, when the model left it out.
    func closing(_ said: String, request: String) -> String {
        guard !from.isEmpty || !failed.isEmpty else { return said }
        var out = said.trimmingCharacters(in: .whitespacesAndNewlines)
        func add(_ s: String) {
            if let c = out.last, !".!?…".contains(c) { out += "." }
            out += (out.isEmpty ? "" : " ") + s
        }
        let l = left(), words = out.lowercased()
        for f in forgotten(request, l.seen) {
            let untold = f.files.filter { !words.contains($0.lowercased()) && !words.contains(($0 as NSString).deletingPathExtension.lowercased()) && !FileScope.stays($0, in: words) }
            guard !untold.isEmpty else { continue }
            add("Still in \(FileBook.name(f.folder)): \(FileBook.list(untold)).")
        }
        if let f = unsettled.first, !AgentRun.reportsFailure(out) { add("One step didn't work: \(f.label.prefix(1).lowercased() + f.label.dropFirst()).") }
        for u in l.unread { add("I couldn't check \(FileBook.name(u)) myself.") }
        return out
    }

    // MARK: Words

    static func name(_ p: String) -> String { (p as NSString).lastPathComponent }
    static func parent(_ p: String) -> String { (p as NSString).deletingLastPathComponent }
    static func there(_ p: String) -> Bool { (try? FileManager.default.attributesOfItem(atPath: p)) != nil }
    static func count(_ n: Int, _ what: String) -> String { "\(n) \(what)\(n == 1 ? "" : "s")" }

    /// "a.m4a, b.mp3 and c.wav", "a, b, c and 9 more".
    static func list(_ names: [String]) -> String {
        if names.count > 4 { return names.prefix(3).joined(separator: ", ") + " and \(names.count - 3) more" }
        return names.count < 2 ? names.joined() : names.dropLast().joined(separator: ", ") + " and " + names.last!
    }

    /// The ending, with its other spellings made one ("" for none; "Shot at 10.32" has none).
    static func ending(_ file: String) -> String {
        let e = (file as NSString).pathExtension.lowercased()
        guard e.count <= 8, e.contains(where: { $0.isLetter }), !e.contains(" ") else { return "" }
        return ["jpeg": "jpg", "jpe": "jpg", "htm": "html", "tiff": "tif", "mpeg": "mpg", "yaml": "yml", "aiff": "aif", "markdown": "md"][e] ?? e
    }

    static func kind(_ file: String) -> String {
        switch ending(file) {
        case "jpg", "png", "heic", "heif", "gif", "tif", "webp", "bmp", "svg", "raw", "dng", "cr2", "nef", "arw", "psd", "ico", "avif": return "image"
        case "mp3", "m4a", "wav", "aif", "flac", "aac", "ogg", "opus", "caf", "band", "mid": return "sound"
        case "mov", "mp4", "m4v", "avi", "mkv", "webm", "mpg": return "film"
        case "zip", "dmg", "pkg", "tar", "gz", "rar", "7z", "iso", "tgz": return "archive"
        default: return "document"
        }
    }

    /// The person named the files they meant ("move the March report"): half of them or more have a
    /// word in the request that the left-over ones don't.
    private static func picked(_ request: String, _ taken: [String], over rest: [String]) -> Bool {
        // "my screenshots" names Screenshot 1.png.
        func words(_ s: String) -> Set<String> {
            Set(s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 3 }.map { $0.count > 3 && $0.hasSuffix("s") ? String($0.dropLast()) : $0 })
        }
        let asked = words(request), common = rest.reduce(into: Set<String>()) { $0.formUnion(words(($1 as NSString).deletingPathExtension)) }
        let named = taken.filter { !words(($0 as NSString).deletingPathExtension).subtracting(common).isDisjoint(with: asked) }
        return named.count * 2 >= taken.count
    }
}
