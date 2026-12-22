// Documents by what is written in them, anywhere on the Mac: macOS keeps an index of that already, and
// answers in about 0.1 s (measured 23 Dec 2026, 676 files with "invoice" in them). It can miss files
// of the last hours and scans, so it only adds to what the list of names finds (FileInside.swift looks
// into those itself).

import Foundation
import VeloDiveShared

public enum FileContent {
    /// Documents that have all of these words in their text, the newest first. Runs mdfind: at most
    /// `seconds`, never on the main thread. No words (letters and digits only) → nothing.
    public static func having(_ words: [String], from: Double? = nil, until: Double? = nil, max: Int = 200, seconds: Double = 1.5) -> [FoundFile] {
        let plain = words.map { String($0.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }) }.filter { $0.count > 1 }
        guard !plain.isEmpty else { return [] }
        var q = plain.prefix(6).map { "kMDItemTextContent == \"\($0)\"cdw" }
        if let a = from { q.append("kMDItemContentModificationDate >= $time.iso(\(iso(a)))") }
        if let b = until { q.append("kMDItemContentModificationDate < $time.iso(\(iso(b)))") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        p.arguments = ["-0", "-onlyin", NSHomeDirectory(), q.joined(separator: " && ")]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return [] }
        let kill = DispatchWorkItem { p.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: kill)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        kill.cancel()
        let library = NSHomeDirectory() + "/Library/"
        var found: [FoundFile] = []
        for piece in data.split(separator: 0) {
            guard let path = String(data: piece, encoding: .utf8), !path.hasPrefix(library), !path.contains("/."), !path.contains("/node_modules/") else { continue }
            let kind = FileKind.of(ending: (path as NSString).pathExtension.lowercased())
            guard [.pdf, .document, .spreadsheet, .presentation].contains(kind) else { continue }
            var s = stat()
            guard lstat(path, &s) == 0, s.st_mode & S_IFMT == S_IFREG else { continue }
            var f = FoundFile(path: path)
            f.changed = Double(s.st_mtimespec.tv_sec)
            f.made = Double(s.st_birthtimespec.tv_sec)
            f.bytes = Int64(s.st_size)
            found.append(f)
        }
        return Array(found.sorted { $0.changed > $1.changed }.prefix(max))
    }

    private static func iso(_ t: Double) -> String {
        let f = ISO8601DateFormatter()
        return f.string(from: Date(timeIntervalSince1970: t))
    }
}
