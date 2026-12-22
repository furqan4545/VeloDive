// What the model is told after a command changed files: what really happened in the folders
// (FileChanges.swift), and what is still open. It decides what that means for the request; that a
// file left behind can't go unsaid is FileBook.swift's part.
//
// Only what VeloDive has seen is said: "nothing is left" only when the folder is empty.

import Foundation
import VeloDiveShared

struct FileFacts: Equatable {
    /// For the model's next turn.
    var text: String
    /// Something the person may not have wanted: a done written before reading this isn't accepted.
    var open: Bool

    /// - left: what lies now in the folders this run has taken files out of; `forgotten`: the part of
    ///   it that looks forgotten (FileBook).
    static func about(_ c: FileChanges, left: [FileBook.Left], forgotten: [FileBook.Left], programs: [String], ok: Bool) -> FileFacts? {
        let changes = programs.contains { ["mv", "cp", "ditto", "rm", "rmdir", "trash"].contains($0) }
        if c.nothing {
            guard ok, changes, c.unread.isEmpty else { return nil }
            return FileFacts(text: "VeloDive compared the folders before and after: that command moved, renamed, added and removed nothing.", open: true)
        }
        var did: [String] = [], open: [String] = [], more: [String] = []

        if !c.moved.isEmpty {
            let by = Dictionary(grouping: c.moved) { FileBook.parent($0.to) }
            let folders = by.keys.sorted().prefix(12).map { "“\(FileBook.name($0))” (\(by[$0]!.count))" }.joined(separator: ", ")
            did.append("\(FileBook.count(c.moved.count, "item")) moved into \(folders)\(by.count > 12 ? " and \(by.count - 12) more folders" : "")")
        }
        if !c.renamed.isEmpty { did.append("renamed: " + few(c.renamed.map { "“\(FileBook.name($0.from))” to “\(FileBook.name($0.to))”" })) }
        // Folders that things were moved into are told already.
        let into = Set(c.moved.map { FileBook.parent($0.to) })
        let new = c.made.filter { !into.contains($0) && (c.moved.isEmpty || !c.emptyFolders.contains($0)) }
        if !new.isEmpty { did.append("new: " + quoted(new)) }
        if !c.edited.isEmpty { did.append("text added to: " + quoted(c.edited)) }
        if !c.binned.isEmpty { did.append("put in the Trash: " + quoted(c.binned)) }
        if !c.gone.isEmpty { did.append("deleted for good: " + quoted(c.gone)) }
        let over = c.trashed.filter { FileBook.there($0) }, away = c.trashed.filter { !FileBook.there($0) }
        if !over.isEmpty {
            did.append("replaced: " + quoted(over) + " (what it was before is in the Trash)")
            open.append("Tell them that what \(over.count == 1 ? "that file" : "those files") held before is in the Trash.")
        }
        if !away.isEmpty {
            did.append("no longer there: " + quoted(away) + " (VeloDive put it in the Trash, so it isn't lost)")
            if !programs.contains(where: { ["rm", "rmdir"].contains($0) }) { open.append("Two files may have had one name: get it back under another name, or tell them it is in the Trash.") }
        }
        for m in c.setAside.prefix(6) { open.append("“\(FileBook.name(m.from))” was written over; what it held before is now in “\(FileBook.name(m.to))” next to it. Tell them.") }
        if c.setAside.count > 6 { open.append("The same for \(c.setAside.count - 6) more files.") }
        if !c.replaced.isEmpty { open.append("Written over, and what was in it before is lost: \(quoted(c.replaced)). Tell them.") }

        // A name that lost its ending or got another kind's: the Mac may not open it any more.
        for m in (c.renamed + c.moved).filter({ !$0.folder && !FileBook.ending($0.from).isEmpty && FileBook.ending($0.from) != FileBook.ending($0.to) }).prefix(6) {
            open.append("“\(FileBook.name(m.to))” no longer ends in .\((m.from as NSString).pathExtension), so the Mac may not know how to open it. Unless they asked for that, give it its ending back.")
        }
        for l in forgotten {
            open.append("Still lying in “\(FileBook.name(l.folder))”: \(few(l.files, most: 25)) (\(FileBook.count(l.files.count, "file"))). "
                        + "If what they asked for covers these too, take care of them now. If it doesn't, they stay.")
        }
        for l in left where !forgotten.contains(where: { $0.folder == l.folder }) {
            let what = [l.files.isEmpty ? "" : FileBook.count(l.files.count, "file") + " (\(few(l.files, most: 6)))",
                        l.folders.isEmpty ? "" : FileBook.count(l.folders.count, "folder") + " (\(few(l.folders, most: 6)))"].filter { !$0.isEmpty }
            more.append(what.isEmpty ? "Nothing is left in “\(FileBook.name(l.folder))”." : "“\(FileBook.name(l.folder))” now holds \(what.joined(separator: " and ")).")
        }
        // Only next to a move: "make a new folder" alone is meant to leave it empty.
        if !c.emptyFolders.isEmpty, !c.moved.isEmpty {
            open.append("Empty: \(quoted(c.emptyFolders)). If nothing will go in and they didn't ask for it, remove it (rmdir).")
        }
        if !c.unread.isEmpty { open.append("VeloDive couldn't list \(quoted(c.unread)): check it yourself (ls … | head).") }
        if c.unkept { open.append("There were more files than VeloDive could keep copies of, so it can't tell whether something was written over.") }
        if !ok { open.append("The command stopped with an error, so part of it may not have happened.") }

        var text = "VeloDive compared the folders before and after" + (did.isEmpty ? ". " : ": \(did.joined(separator: "; ")). ")
        text += (open + more).joined(separator: " ")
        if !open.isEmpty || !more.isEmpty { text += " " }
        text += open.isEmpty ? "If that was all they asked for, write done now with a short summary."
                             : "When everything they asked for is done, write done with a short summary that says what you left and why."
        return FileFacts(text: text, open: !open.isEmpty)
    }

    private static func quoted(_ paths: [String]) -> String { few(paths.map { "“\(FileBook.name($0))”" }) }
    static func few(_ names: [String], most: Int = 12) -> String {
        names.prefix(most).joined(separator: ", ") + (names.count > most ? " and \(names.count - most) more" : "")
    }
}
