// Which files a spoken request is about, as far as its words say: "put the pictures in Images" is
// about pictures, "sort this but leave the PDFs" about everything else. FileBook uses it so that a
// file nobody asked for is never called forgotten: on 22 Dec 2026 its question made the model file
// away five files more than "the pictures and the documents".
//
// It only ever narrows. Words it doesn't know (another language) leave every file covered.

import Foundation

struct FileScope {
    typealias Match = (String) -> Bool
    private var named: [Match] = []
    private var kept: [Match] = []
    private var whole = false

    /// Only files of the kinds they named are meant.
    var byKind: Bool { !whole && !named.isEmpty }

    func covers(_ file: String) -> Bool {
        if kept.contains(where: { $0(file) }) { return false }
        return !byKind || named.contains { $0(file) }
    }

    init(_ request: String) {
        let w = FileScope.words(request)
        var keeping = false, place = -9
        for (i, word) in w.enumerated() {
            if FileScope.leaving.contains(word) { keeping = true; continue }
            if FileScope.doing.contains(word) { keeping = false }
            let next = i + 1 < w.count ? w[i + 1] : ""
            if FileScope.all.contains(word), !keeping { whole = true }
            // "clean up my desktop" is about all of it, "clean up my photos" isn't.
            if FileScope.wide.contains(word), !keeping,
               !w[(i + 1)...].prefix(4).prefix(while: { !FileScope.leaving.contains($0) }).contains(where: { FileScope.meant($0) != nil }) { whole = true }
            guard let match = FileScope.meant(word) else { continue }
            // "into Images", "a folder called Music", "my Documents folder": a place, not the files.
            var back = i - 1, isPlace = ["folder", "folders", "directory"].contains(next)
            while back >= 0, FileScope.small.contains(w[back]) { if FileScope.naming.contains(w[back]) { isPlace = true }; back -= 1 }
            if back >= 0, FileScope.toward.contains(w[back]) { isPlace = true }
            // "into Images, Documents and Music", but not "into Images and documents into Documents".
            if i - place == 1 || (i - place == 2 && w[i - 1] == "and"), !FileScope.toward.contains(next) { isPlace = true }
            if isPlace { place = i } else if keeping { kept.append(match) } else { named.append(match) }
        }
    }

    /// The closing words say themselves that files of this kind stayed: "the PDFs stay where they were".
    static func stays(_ file: String, in said: String) -> Bool {
        said.components(separatedBy: CharacterSet(charactersIn: ",;:!?\n")).flatMap { $0.components(separatedBy: ". ") }.contains { part in
            let w = words(part)
            return w.contains(where: { staying.contains($0) }) && w.contains { meant($0)?(file) == true }
        }
    }

    private static let leaving: Set<String> = ["leave", "except", "excluding", "besides", "keep", "ignore", "skip", "not", "don't", "without", "but"]
    private static let doing: Set<String> = ["move", "put", "sort", "clean", "tidy", "then", "organize", "organise"]
    private static let all: Set<String> = ["everything", "anything", "rest", "etc", "stuff", "mess", "messy", "others"]
    private static let wide: Set<String> = ["all", "every", "clean", "tidy", "organize", "organise", "declutter", "sort", "arrange", "group"]
    private static let small: Set<String> = ["a", "an", "the", "my", "your", "its", "new", "another", "own", "folder", "folders", "subfolder", "called", "named"]
    private static let naming: Set<String> = ["folder", "folders", "subfolder", "called", "named"]
    private static let toward: Set<String> = ["in", "into", "to", "inside", "from", "under", "within", "onto"]
    private static let staying: Set<String> = ["stay", "stays", "stayed", "left", "leave", "leaving", "remain", "remains", "still", "untouched", "kept"]
    private static let endings: Set<String> = ["pdf", "jpg", "jpeg", "png", "heic", "gif", "tiff", "webp", "svg", "psd", "raw", "mp3", "m4a", "wav", "aiff", "flac", "mp4", "mov",
                                               "avi", "mkv", "txt", "rtf", "csv", "xls", "xlsx", "docx", "ppt", "pptx", "zip", "dmg", "pkg", "html", "json", "epub"]

    /// Names of files ("a.wav") stay one word, so they aren't taken for a kind.
    private static func words(_ s: String) -> [String] {
        s.lowercased().replacingOccurrences(of: "’", with: "'").components(separatedBy: .whitespacesAndNewlines)
            .map { $0.trimmingCharacters(in: .punctuationCharacters) }.filter { !$0.isEmpty }
    }

    private static func meant(_ word: String) -> Match? {
        let w = word.count > 3 && word.hasSuffix("s") ? String(word.dropLast()) : word
        func ends(_ e: Set<String>) -> Match { { e.contains(FileBook.ending($0)) } }
        func kind(_ k: String) -> Match { { FileBook.kind($0) == k } }
        switch w {
        case "picture", "photo", "image", "pic", "photograph": return kind("image")
        case "screenshot": return { let n = $0.lowercased(); return n.hasPrefix("screenshot") || n.hasPrefix("screen shot") }
        case "video", "movie", "film", "clip": return kind("film")
        case "song", "music", "audio", "sound", "podcast": return kind("sound")
        case "recording": return { ["film", "sound"].contains(FileBook.kind($0)) }
        case "document", "doc", "paper": return kind("document")
        case "spreadsheet": return ends(["xls", "xlsx", "csv", "numbers", "ods", "tsv"])
        case "presentation", "slide": return ends(["ppt", "pptx", "key", "odp"])
        case "archive": return kind("archive")
        case "installer": return ends(["dmg", "pkg"])
        default: return endings.contains(w) ? ends([FileBook.ending("x." + w)]) : nil
        }
    }
}
