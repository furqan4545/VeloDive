// Where files are, in words that tell two of them apart (23 Dec 2026). "Invoices in Documents" says enough about
// one file. With a folder for every client and an Invoices folder in each, two files of one name read the same,
// on the screen, out loud and in VeloDive's own question. The folder they differ in then stands in front:
// "Ann › Invoices in Documents".

import Foundation

public enum FilePlaces {
    /// `place` for each of the files, longer for those that share both their name and their place with another one.
    public static func apart(_ files: [FoundFile]) -> [String] {
        let places = files.map(\.place)
        let alike = Dictionary(grouping: files.indices) { files[$0].name.lowercased() + "\n" + places[$0] }.values.filter { $0.count > 1 }
        guard !alike.isEmpty else { return places }
        var out = places
        let home = NSHomeDirectory().split(separator: "/").count
        for group in alike {
            let folders = group.map { files[$0].folder.split(separator: "/").map(String.init) }
            for (mine, i) in zip(folders, group) {
                // For each of the others: the first folder that differs, going up from the file.
                var telling = Set<Int>()
                for other in folders where other != mine {
                    let same = zip(mine.reversed(), other.reversed()).prefix { $0 == $1 }.count
                    telling.insert(mine.count - 1 - same)
                }
                let names = telling.sorted().compactMap { $0 < home ? nil : name(Array(mine[home...]), $0 - home) }
                out[i] = (names + [places[i]]).joined(separator: " › ")
            }
        }
        return out
    }

    /// The same to be said, by VeloDive's voice or VoiceOver: "Ann, Invoices in Documents".
    public static func aloud(_ place: String) -> String { place.replacingOccurrences(of: " › ", with: ", ") }

    /// The folder at `i` below the home folder, as a person knows it; nil when `place` names it already.
    private static func name(_ parts: [String], _ i: Int) -> String? {
        guard i > 0 else { return nil }
        // "GoogleDrive-someone@mail.com" is whose Google Drive it is; iCloud Drive itself is "com~apple~CloudDocs".
        guard i == 2, parts[0] == "Library", ["CloudStorage", "Mobile Documents"].contains(parts[1]) else { return parts[i] }
        if parts[1] == "CloudStorage" { return parts[i].firstIndex(of: "-").map { String(parts[i][parts[i].index(after: $0)...]) } }
        return parts[i] == "com~apple~CloudDocs" ? nil : parts[i].split(separator: "~").last.map(String.init)
    }
}
