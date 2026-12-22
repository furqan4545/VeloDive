// What the window calls a step while it happens. A person reads it, so it names what they can see
// ("Pressing “Cancel”", "Moving files"), never a list number, a web address or a command line:
// "Pressing #48" and "Running “mkdir -p "$HOME/…”" were on screen in the clips of 22 Dec 2026.

import Foundation
import VeloDiveShared

enum StepLabel {
    static func of(_ a: Action, _ snapshot: ScreenSnapshot?) -> String {
        switch a {
        case .press(let n):
            guard let e = snapshot?.element(n) else { return "Pressing a button" }
            let title = e.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return title.isEmpty ? "Pressing a button" : "Pressing “\(title)”"
        case .open(let s):
            if EmailLink.read(s) != nil { return "Writing the email" }
            if let search = AgentRun.searchWords(s) { return "Searching \(search.site) for “\(search.query.replacingOccurrences(of: "+", with: " "))”" }
            if s.hasPrefix("http"), let host = URL(string: s)?.host { return "Opening \(host.replacingOccurrences(of: "www.", with: ""))" }
            if s.hasPrefix("/") || s.hasPrefix("~") { return "Opening \((s as NSString).lastPathComponent)" }
            return a.humanDescription
        case .key(let k):
            let names = ["tab": "Tab", "enter": "Return", "return": "Return", "esc": "Esc", "escape": "Esc", "space": "the space bar",
                         "delete": "Delete", "up": "the up arrow", "down": "the down arrow", "left": "the left arrow",
                         "right": "the right arrow", "home": "Home", "end": "End", "pageup": "Page Up", "pagedown": "Page Down"]
            return "Pressing \(names[k.lowercased()] ?? Safety.pretty(k))"
        case .shell(let c): return files(c)
        case .findFiles(let what): return "Looking for \(what)"
        default: return a.humanDescription
        }
    }

    /// A command line in words, by the most telling program in it (what changes something first).
    static func files(_ command: String) -> String {
        let bare = command.replacingOccurrences(of: #""[^"]*"|'[^']*'"#, with: "x", options: .regularExpression)
        let programs = Set(bare.replacingOccurrences(of: #"&&|\|\||[;|\n]"#, with: "\u{1}", options: .regularExpression)
            .components(separatedBy: "\u{1}").compactMap { $0.split(separator: " ").first.map(String.init) })
        func has(_ names: String...) -> Bool { !programs.isDisjoint(with: names) }
        if has("rm", "rmdir", "trash") { return "Deleting files" }
        if has("mv") { return renames(command) ? "Renaming a file" : "Moving files" }
        if has("cp") { return "Copying files" }
        if has("mkdir") { return "Making folders" }
        if has("zip", "tar") { return "Packing files" }
        if has("unzip") { return "Unpacking files" }
        if has("sips", "textutil") { return "Converting files" }
        if has("touch") || bare.range(of: #"(^|[^2&>])>\s*x"#, options: .regularExpression) != nil { return "Writing a file" }
        if has("open") { return "Opening a file" }
        if has("cat", "head", "tail", "grep") && !has("ls", "find", "mdfind") { return "Reading a file" }
        if has("ls", "find", "mdfind", "mdls", "file", "du", "wc") { return "Looking through files" }
        return "Running a command"
    }

    /// mv "a/b.txt" "a/c.txt": two names in one folder, the second with an ending or none taken as a folder.
    private static func renames(_ command: String) -> Bool {
        guard let r = try? NSRegularExpression(pattern: #"^mv (?:-\w+ )*"([^"]+)" "([^"]+)"$"#),
              let m = r.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)),
              let a = Range(m.range(at: 1), in: command), let b = Range(m.range(at: 2), in: command) else { return false }
        let from = String(command[a]) as NSString, to = String(command[b]) as NSString
        return !String(command[b]).hasSuffix("/") && from.deletingLastPathComponent == to.deletingLastPathComponent
            && (from.pathExtension == to.pathExtension)
    }
}
