// Finding and reading the person's files without the big model (23 Dec 2026, the user: "it should be able
// to search automatically from all over the mac within milliseconds … if I tell the wrong file or the
// closest file name, suggest the closest names and ask if they meant one of these … read any file directly").
//
// The types every module shares. The work is in VeloDiveFiles: FileIndex.swift (every file name, kept
// up to date), FileReader.swift (the text inside a file), FileWords.swift (what the person's words ask for).
// VeloDiveBrain/FileJob.swift puts them together; the window shows the files as buttons.

import Foundation

public enum FileKind: String, CaseIterable, Codable {
    case pdf, document, spreadsheet, presentation, image, video, audio, archive, code, app, folder, other

    /// By the name's ending (no dot, any case).
    public static func of(ending: String) -> FileKind { table[ending.lowercased()] ?? .other }

    /// What a person calls it: "PDF", "spreadsheet".
    public var word: String {
        switch self {
        case .pdf: return "PDF"
        case .image: return "picture"
        case .audio: return "sound file"
        case .archive: return "zip file"
        case .code: return "code file"
        case .other: return "file"
        default: return rawValue
        }
    }

    /// Files with words in them that a person would ask about: bills, letters, lists.
    public var hasWords: Bool { [.pdf, .document, .spreadsheet, .presentation].contains(self) }

    private static let table: [String: FileKind] = {
        var t: [String: FileKind] = [:]
        func add(_ k: FileKind, _ endings: String) { endings.split(separator: " ").forEach { t[String($0)] = k } }
        add(.pdf, "pdf")
        add(.document, "doc docx docm dot dotx odt rtf rtfd pages txt text md markdown tex wpd eml emlx html htm webarchive epub")
        add(.spreadsheet, "xls xlsx xlsm xlsb ods numbers csv tsv")
        add(.presentation, "ppt pptx pps ppsx odp key")
        add(.image, "png jpg jpeg jpe heic heif gif webp tif tiff bmp svg avif psd ai sketch fig xcf raw cr2 cr3 nef arw dng ico icns")
        add(.video, "mov mp4 m4v avi mkv webm mpg mpeg wmv flv 3gp prproj aep fcpxml")
        add(.audio, "mp3 m4a wav aif aiff aac flac ogg opus wma caf mid midi")
        add(.archive, "zip rar 7z tar gz tgz bz2 xz dmg iso pkg")
        add(.code, "swift py js mjs cjs ts tsx jsx c h cc cpp hpp m mm java kt rs go rb php sh zsh bash pl lua sql css scss less vue svelte json yaml yml toml xml plist ini cfg conf lock log ipynb r dart gradle")
        add(.app, "app")
        return t
    }()
}

/// One file or folder on this Mac.
public struct FoundFile: Equatable {
    public var path: String
    public var isFolder: Bool
    /// Seconds since 1970; 0 = not known.
    public var changed: Double
    public var made: Double
    /// -1 = not known (the index keeps no sizes; FileFinder fills it in for the files it hands out).
    public var bytes: Int64
    /// How well it fits what was asked, 0...1.
    public var fit: Double
    /// The words around what was looked for inside the file, on one line ("… invoice for Glow Beauty …"); nil = not looked inside.
    public var inside: String?
    /// It was asked for by a time, and it was made then, not changed then: the date to show is `made`.
    public var madeThen = false

    public init(path: String, isFolder: Bool = false, changed: Double = 0, made: Double = 0, bytes: Int64 = -1,
                fit: Double = 0, inside: String? = nil) {
        self.path = path; self.isFolder = isFolder; self.changed = changed; self.made = made
        self.bytes = bytes; self.fit = fit; self.inside = inside
    }

    public var name: String { (path as NSString).lastPathComponent }
    public var folder: String { (path as NSString).deletingLastPathComponent }
    public var kind: FileKind { isFolder ? .folder : FileKind.of(ending: (path as NSString).pathExtension) }

    /// What a person calls a folder in another one. Cloud disks have names of their own on the Mac:
    /// "com~apple~CloudDocs" is iCloud Drive, "GoogleDrive-someone@mail.com" is Google Drive.
    private static func called(_ folder: String, in above: String) -> String {
        if above == "Mobile Documents" { return "iCloud Drive" }
        guard above == "CloudStorage" else { return folder }
        let name = folder.split(separator: "-").first.map(String.init) ?? folder
        return name == "GoogleDrive" ? "Google Drive" : name
    }
    /// All the folders it is in, the outermost first, each as a person calls it.
    public var folders: [String] {
        let steps = folder.split(separator: "/").map(String.init)
        return steps.indices.map { $0 == 0 ? steps[0] : FoundFile.called(steps[$0], in: steps[$0 - 1]) }
    }
    /// "Downloads", "Old downloads in Documents": where it is, in words.
    public var place: String {
        let home = NSHomeDirectory()
        if folder == home { return "your home folder" }
        guard folder.hasPrefix(home + "/") else { return folder }
        let parts = folder.dropFirst(home.count + 1).split(separator: "/").map(String.init)
        // "~/Library/CloudStorage/GoogleDrive-someone@…/My Drive/Taxes" is "Taxes in Google Drive" to a person.
        if parts.count > 2, parts[0] == "Library", ["Mobile Documents", "CloudStorage"].contains(parts[1]) {
            let cloud = FoundFile.called(parts[2], in: parts[1])
            return parts.count > 3 ? "\(parts[parts.count - 1]) in \(cloud)" : cloud
        }
        guard parts.count > 1, let last = parts.last else { return parts.first ?? folder }
        return "\(last) in \(parts[0])"
    }
    /// "~/Downloads/Bills".
    public var shortFolder: String {
        let home = NSHomeDirectory()
        return folder == home ? "~" : folder.hasPrefix(home + "/") ? "~" + folder.dropFirst(home.count) : folder
    }
}

/// What to look for. Empty parts ask for nothing.
public struct FileSearch: Equatable {
    /// The words of the name, as said, lowercase ("supabase", "invoice").
    public var words: [String] = []
    /// Other ways the name may be written, each a list of words (the AI's guesses, "cv" for "resume").
    public var others: [[String]] = []
    /// "a file that starts with …".
    public var startsWith = false
    public var kinds: Set<FileKind> = []
    /// "a PNG": exactly these endings, no dot, lowercase. Wins over kinds.
    public var endings: Set<String> = []
    /// Folder words ("downloads", "client work"): the file is somewhere inside a folder of that name.
    public var folders: [String] = []
    /// Changed or made between these (seconds since 1970, `until` not included); nil = any time.
    public var from: Double?
    public var until: Double?
    /// Words that need not be in the name but may be inside the file ("beauty", "client").
    public var about: [String] = []
    /// "my latest screenshot": the newest first, whatever fits equally well.
    public var newest = false
    public var limit = 24
    public init() {}

    public var isEmpty: Bool {
        words.isEmpty && others.isEmpty && kinds.isEmpty && endings.isEmpty && folders.isEmpty && from == nil && until == nil && about.isEmpty
    }
}

public struct FileFindings {
    /// Best first.
    public var files: [FoundFile] = []
    /// How many fit in all (`files` holds at most FileSearch.limit of them).
    public var total = 0
    /// true: they fit everything that was asked. false: nothing did, and these are the closest names.
    public var fits = false
    /// The others that fit, when looking for the name again wouldn't find them (they have it written inside).
    public var rest: [FoundFile] = []
    /// The first one fits and stands out: nothing else could be meant.
    public var clear = false
    /// What was asked for but had to be let go to find these ("PNG", "Downloads", "November"), in the person's kind of words.
    public var letGo: [String] = []
    /// Every word is a whole word of the first name (or its plural, or another word for the same, as cv is for
    /// resume) or of a folder it is in; not a part of a longer one. Only said when they fit.
    public var whole = true
    /// Whole, or at least hardly there by chance: six letters and more inside a longer word ("bank statement" in
    /// bankstatementnovember.pdf, but not "board" in boarding-pass.pdf). Only said when they fit.
    public var holds = true
    public var millis: Double = 0
    /// The list of files is still being made for the first time: some may be missing.
    public var unfinished = false
    public init() {}
}

/// The text inside a file.
public struct FileText {
    public enum How: String { case text, recognised, none }     // recognised = read off a picture of the page
    public var text = ""
    public var how: How = .none
    public var pages = 0
    /// There is more in the file than `text` holds.
    public var cut = false
    /// Why there is no text, in plain words for the person ("It is locked with a password.").
    public var problem: String?
    public var millis: Double = 0
    public init() {}
}
