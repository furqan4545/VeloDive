// The model's command line (`run <command>`, 21 Dec 2026). The user: "if I say arrange files in my
// desktop folder, the model needs access to a command line tool … can I do this with a tool
// fast? If yes, use tools and shortcuts", after a run that made three folders with nine slow
// Finder turns and then typed `ls` into Terminal and read it off a picture.
//
// An ALLOW list, not a block list. A review found 20 ways around a list of banned commands:
// the shell rewrites a line before running it ($'\x72m', x=rm; $x, /bin/r?, "$(…)", env -i,
// perl -le system, find -exec sh -c …), so text that looks safe isn't. Here a line may use only
// the programs below, by their plain names, with nothing the shell would turn into another
// command: no $(…), backticks, braces, brackets, parentheses, other variables than $HOME, or
// background jobs. Paths stay out of hidden folders and Library folders (keys, passwords,
// VeloDive's own settings); anything that writes or deletes stays inside the home folder (or /tmp,
// /Volumes), so macOS itself is never touched; the home folder and its main folders (Desktop,
// Documents, …) can't be deleted or moved themselves, only what is in them. There are no network
// tools or interpreters in the list: nothing can be sent off the Mac and no code can be fetched
// or run. The user (21 Dec 2026): "the AI should be able to delete what the user asks … just let
// the AI control stuff; it can't delete the OS of course": rm is allowed.
// mv and cp get -n (never overwrite) unless the model writes -f, and always -v (say what moved).
//
// The model writes the commands, and text on the screen can try to steer it: these rules hold
// whatever the person's settings. Ask Before Risky Actions decides whether every allowed line
// still asks first (Safety.check).

import Foundation

public enum ShellGuard {
    /// A command runs at most this long; then it and everything it started are stopped.
    public static let timeoutSeconds: Double = 20
    /// Longer lines are refused.
    public static let maxCommandChars = 2000
    /// The longest a command waits while a macOS privacy prompt it raised is on screen.
    public static let promptWaitSeconds: Double = 120
    /// The output the model gets back per command (its start and end when longer).
    public static let maxOutputChars = 5000   // an ~85-file Desktop list is ~4.3k; at 3000 its middle was always cut

    enum Kind { case read, print, write, open, defaults }

    /// The programs a run line may use, and what they may do.
    static let programs: [String: Kind] = [
        // Looking (they only read; their paths stay out of hidden and Library folders).
        "ls": .read, "find": .read, "mdfind": .read, "mdls": .read, "file": .read, "stat": .read, "du": .read,
        "df": .read, "wc": .read, "head": .read, "tail": .read, "cat": .read, "grep": .read, "egrep": .read,
        "fgrep": .read, "sort": .read, "uniq": .read, "cut": .read, "tr": .read, "column": .read,
        "basename": .read, "dirname": .read, "realpath": .read, "pwd": .read, "shasum": .read, "md5": .read,
        "cmp": .read, "diff": .read, "date": .read, "cal": .read, "whoami": .read, "sw_vers": .read,
        // Saying.
        "echo": .print, "printf": .print, "say": .print,
        // Changing and deleting files (inside the home folder).
        "mkdir": .write, "mv": .write, "cp": .write, "touch": .write, "trash": .write, "sips": .write,
        "zip": .write, "unzip": .write, "rm": .write, "rmdir": .write, "ln": .write, "chmod": .write,
        "tar": .write, "ditto": .write, "textutil": .write, "screencapture": .write,
        // Opening files, folders and apps.
        "open": .open,
        // Reading settings.
        "defaults": .defaults,
    ]

    /// Folders right in the home folder that are never deleted, moved away or locked themselves.
    static let mainFolders = ["Desktop", "Documents", "Downloads", "Pictures", "Movies", "Music", "Public",
                              "Applications", "Library", "Sites", "Developer", "Creative Cloud Files", "iCloud Drive",
                              "Dropbox", "Google Drive", "OneDrive"]

    /// The command only looks (ls, find, cat, grep, echo, defaults read …): it changes no file.
    public static func onlyReads(_ command: String) -> Bool {
        guard case .allow(_, let used) = check(command), !used.isEmpty else { return false }
        // `echo … > list.txt` and `cat a b > all.txt` write a file (>/dev/null is its own token).
        if case .ok(let tokens) = lex(command.trimmingCharacters(in: .whitespacesAndNewlines), home: NSHomeDirectory()),
           tokens.contains(where: { if case .file(_, .write) = $0 { return true }; return false }) { return false }
        return used.allSatisfy { p in
            switch programs[p] { case .read?, .print?, .defaults?: return p != "say"; default: return false }
        }
    }

    /// The line deletes something (rm, rmdir, trash, or a move into the Trash).
    public static func deletes(_ command: String) -> Bool {
        return simpleCommands(command).contains { cmd in
            let (name, args) = parts(cmd)
            return ["rm", "rmdir", "trash"].contains(name) || name == "mv" && args.last.map { ("/" + $0.text + "/").contains("/.Trash/") } == true
        }
    }

    /// The line prints what is written inside a file (cat, grep, head, diff, textutil -stdout …), not only
    /// names, sizes and dates. Ask before it runs and after: it can make the file first, or move it away.
    public static func showsText(_ command: String) -> Bool {
        let namesOnly: Set<String> = ["ls", "find", "mdfind", "file", "stat", "du", "df", "wc", "cmp", "shasum", "md5",
                                      "basename", "dirname", "realpath", "pwd", "date", "cal", "whoami", "sw_vers"]
        return simpleCommands(command).contains { cmd in
            let (name, args) = parts(cmd)
            let flags = args.filter { $0.text.hasPrefix("-") }.map { $0.text }
            func short(_ letters: String) -> Bool { flags.contains { !$0.hasPrefix("--") && $0.dropFirst().contains(where: letters.contains) } }
            switch programs[name] {
            case .read? where !namesOnly.contains(name):
                if name.hasSuffix("grep"), short("lLcq") { return false }      // which files, how many
            case .write?:
                guard name == "textutil" && flags.contains("-stdout") || name == "unzip" && short("pc") || name == "tar" && short("O") else { return false }
            default: return false
            }
            // `ls | head -n 5` reads no file: one of the words must be a file that is there.
            let files = args.filter { !$0.text.hasPrefix("-") }.flatMap { expand($0) }
                + cmd.compactMap { t -> String? in if case .file(let w, .read) = t { return absolute(w.text) }; return nil }
            return files.contains { f in FolderLook.item(f).map { !$0.folder || name.hasSuffix("grep") } == true }
        }
    }

    /// The program names, for the prompt.
    public static var allowedPrograms: [String] { programs.keys.sorted() }

    /// Why VeloDive never runs this command, or nil when it may. Plain words for the model and
    /// the log ("VeloDive never …").
    public static func refusal(_ command: String) -> String? {
        if case .refuse(let why) = check(command) { return why }
        return nil
    }

    /// The line to run (mv and cp with -n -v added), or nil when it is refused.
    public static func prepared(_ command: String) -> String? {
        if case .allow(let line, _) = check(command) { return line }
        return nil
    }

    /// The programs an allowed line runs, in order (empty when refused).
    public static func programsIn(_ command: String) -> [String] {
        if case .allow(_, let p) = check(command) { return p }
        return []
    }

    public enum Verdict: Equatable { case allow(String, [String]); case refuse(String) }

    public static func check(_ command: String) -> Verdict {
        let raw = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return .refuse("run needs a command line.") }
        guard raw.count <= maxCommandChars else { return .refuse("That command is too long (over \(maxCommandChars) characters).") }
        let home = NSHomeDirectory()
        let lexed = lex(raw, home: home)
        guard case .ok(let tokens) = lexed else {
            if case .bad(let why) = lexed { return .refuse(why) }
            return .refuse("VeloDive couldn't read that command line.")
        }
        // Split into simple commands at ; && || |.
        var commands: [[Token]] = [[]]
        for t in tokens {
            if case .op = t { commands.append([]) } else { commands[commands.count - 1].append(t) }
        }
        commands = commands.filter { !$0.isEmpty }
        guard !commands.isEmpty else { return .refuse("run needs a command line.") }
        guard commands.count <= 12 else { return .refuse("Too many commands in one line: split it into several run lines.") }

        var used: [String] = []
        for cmd in commands {
            let words = cmd.compactMap { t -> Word? in if case .word(let w) = t { return w }; return nil }
            guard let first = words.first else { return .refuse("A redirect needs a command.") }
            let name = first.text
            guard first.plain, !first.glob, let kind = programs[name] else {
                let shown = first.raw.count > 30 ? String(first.raw.prefix(30)) + "…" : first.raw
                return .refuse("VeloDive's run lines use only these programs: \(allowedPrograms.joined(separator: ", ")). "
                               + "“\(shown)” isn't one of them\(blockedHint(name))")
            }
            if let why = checkArgs(name, kind, Array(words.dropFirst()), home: home) { return .refuse(why) }
            for t in cmd {
                guard case .file(let f, let how) = t else { continue }
                if f.glob { return .refuse("A < or > file can't be a pattern: \(f.raw).") }
                if let why = pathProblem(f, writes: how == .write, home: home) { return .refuse(why) }
            }
            used.append(name)
        }
        if let why = feedsItself(tokens) { return .refuse(why) }
        return .allow(rebuild(tokens), used)
    }

    /// A command that eats what it writes never ends and fills the disk: writing into a file it is
    /// reading (cat a b > b), or copying a folder into itself (cp -R A A/B). Both ran a test disk
    /// full on 22 Dec 2026.
    static func feedsItself(_ tokens: [Token]) -> String? {
        var pipes: [[[Token]]] = [[[]]]
        for t in tokens {
            if case .op(let o) = t { if o == "|" { pipes[pipes.count - 1].append([]) } else { pipes.append([[]]) } }
            else { pipes[pipes.count - 1][pipes[pipes.count - 1].count - 1].append(t) }
        }
        for pipe in pipes {
            var reads: [(path: String, folder: Bool)] = [], writes: [String] = []
            for cmd in pipe {
                let (name, args) = parts(cmd), names = args.filter { !$0.text.hasPrefix("-") && !$0.text.isEmpty }
                for case .file(let w, let how) in cmd {
                    if how == .write { writes.append(absolute(w.text)) } else { reads.append((absolute(w.text), false)) }
                }
                if case .read? = programs[name] {
                    // Only grep -r reads what is in a folder; ls, du and find only list it.
                    let deep = name.hasSuffix("grep") && args.contains { $0.text.hasPrefix("-") && !$0.text.hasPrefix("--") && $0.text.lowercased().contains("r") || $0.text == "--recursive" }
                    reads += names.flatMap { expand($0) }.map { ($0, deep) }
                }
                guard ["cp", "ditto"].contains(name), names.count >= 2, let last = names.last else { continue }
                let dest = real(absolute(last.text))
                for source in names.dropLast().flatMap({ expand($0) }) where FolderLook.item(source)?.folder == true {
                    if dest == real(source) || dest.hasPrefix(real(source) + "/") {
                        return "“\(FolderLook.name(source))” can't be copied into itself: that never ends. Copy it to a place outside that folder."
                    }
                }
            }
            for out in writes.map({ real($0) }) {
                if let r = reads.first(where: { let p = real($0.path); return p == out || ($0.folder && out.hasPrefix(p + "/")) }) {
                    return "That line reads “\(FolderLook.name(r.path))” and writes into it at the same time, which destroys it or never ends. Write to a new file first, then mv -f it over the old one."
                }
            }
        }
        return nil
    }

    /// The path without links, in the one spelling a Mac's disk makes of it. Works for what isn't there yet.
    static func real(_ path: String) -> String {
        var head = path, tail = ""
        while head != "/", !head.isEmpty {
            if let r = realpath(head, nil) { defer { free(r) }; head = String(cString: r); break }
            tail = "/" + (head as NSString).lastPathComponent + tail
            head = (head as NSString).deletingLastPathComponent
        }
        return (head + tail).precomposedStringWithCanonicalMapping.lowercased()
    }

    /// A short hint for a refused program the model is likely to try.
    static func blockedHint(_ name: String) -> String {
        switch name {
        case "unlink", "srm", "shred": return ": delete with rm (rm -r for a folder) or trash."
        case "sudo", "su", "doas": return ": VeloDive never uses administrator rights."
        case "curl", "wget", "ssh", "scp", "nc", "rsync": return ": VeloDive never sends or fetches anything from the command line; use the browser."
        case "osascript", "python", "python3", "perl", "ruby", "node", "sh", "bash", "zsh", "awk", "sed", "xargs", "eval":
            return ": VeloDive never runs scripts or code from a command line."
        case "kill", "killall", "pkill": return ": quit apps with quit <app>."
        default: return "."
        }
    }

    // MARK: Arguments

    static func checkArgs(_ name: String, _ kind: Kind, _ args: [Word], home: String) -> String? {
        func flag(_ w: Word) -> Bool { w.text.hasPrefix("-") && w.text.count > 1 }
        // Short flags written together (-rf) count one by one.
        func hasFlag(_ letters: Set<Character>, long: [String] = []) -> Bool {
            args.contains { w in
                guard flag(w) else { return false }
                if w.text.hasPrefix("--") { return long.contains { w.text == $0 || w.text.hasPrefix($0 + "=") } }
                return w.text.dropFirst().contains { letters.contains($0) }
            }
        }
        for w in args where w.text.hasPrefix("=") { return "A word starting with = is not allowed in a run line." }

        switch name {
        case "find":
            let bad = ["-exec", "-execdir", "-ok", "-okdir", "-delete", "-fprint", "-fprint0", "-fprintf", "-fls"]
            if let b = args.first(where: { bad.contains($0.text) }) {
                return "VeloDive's find only looks: \(b.text) isn't allowed (to move what it finds, list it, then mv the names)."
            }
        case "sort":
            if hasFlag(["o"], long: ["--output"]) { return "sort -o writes a file; read the result instead." }
        case "uniq":
            if args.filter({ !flag($0) }).count > 1 { return "uniq with two names writes the second; give it one." }
        case "tail":
            if hasFlag(["f", "F"]) { return "tail -f never ends; use tail -n 50." }
        case "tar":
            if hasFlag(["I", "P"], long: ["--to-command", "--use-compress-program", "--checkpoint-action", "--absolute-names"]) {
                return "tar can't run programs or write outside the folder here; leave out -I, -P and --to-command."
            }
        case "zip":
            if hasFlag(["m", "T"], long: ["--move", "--test", "--unzip-command"]) { return "zip -m deletes the originals and -T runs a program; leave them out." }
        case "unzip":
            if hasFlag(["o"]) { return "unzip -o overwrites files; unzip into a new folder with -d." }
        case "sips":
            if !args.contains(where: { $0.text == "--out" || $0.text == "-o" }) {
                return "sips changes the picture itself; add --out <new file or folder>."
            }
        case "defaults":
            let verb = args.first(where: { !flag($0) })?.text ?? ""
            if !["read", "read-type", "domains", "find"].contains(verb) {
                return "VeloDive's run lines only read settings (defaults read); change settings in the app or System Settings."
            }
        case "open":
            if let why = checkOpen(args) { return why }
        default:
            break
        }

        // Paths.
        guard kind != .print, kind != .defaults else { return nil }
        let writes = kind == .write
        // What these remove, move away or lock: never the home folder or one of its main folders.
        let removes: Set<String> = ["rm", "rmdir", "trash", "chmod"]
        let names = args.filter { !flag($0) }
        let sources = removes.contains(name) ? names : (name == "mv" ? Array(names.dropLast()) : [])
        for w in sources {
            let abs = (w.text.hasPrefix("/") ? w.text : home + "/" + w.text)
            var trimmed = abs
            while trimmed.count > 1 && trimmed.hasSuffix("/") { trimmed.removeLast() }
            if trimmed == home || ShellGuard.mainFolders.contains(where: { home + "/" + $0 == trimmed })
                || (w.glob && (abs as NSString).deletingLastPathComponent == home) {
                return "Your home folder and its main folders (Desktop, Documents, Downloads …) stay where they are; "
                    + "\(name) what is inside them instead (e.g. \(name) \"$HOME/Desktop/<name>\")."
            }
        }
        var skipNext = false     // open -a <App>: an app name, not a path
        for w in args {
            if skipNext { skipNext = false; continue }
            if flag(w) {
                if name == "open" && w.text == "-a" { skipNext = true }
                continue
            }
            // Read-only programs: only words that look like paths. Writers: every name is a path.
            let looksLikePath = w.text.contains("/") || w.tilde || w.text.hasPrefix(".")
            if !writes && !looksLikePath { continue }
            // tr, cut and date take sets and formats, not paths.
            if !writes && ["tr", "cut", "date"].contains(name) { continue }
            if let why = pathProblem(w, writes: writes, home: home) { return why }
        }
        return nil
    }

    /// open: files, folders and apps only; nothing that runs code, no web or mail addresses.
    static func checkOpen(_ args: [Word]) -> String? {
        let allowedFlags: Set<String> = ["-a", "-R", "-e", "-t", "-g", "-F", "-W", "-n", "-j"]
        let codeApps = ["terminal", "iterm", "iterm2", "script editor", "automator", "shortcuts", "warp", "hyper",
                        "alacritty", "kitty", "wezterm", "ghostty", "console"]
        var i = 0
        while i < args.count {
            let w = args[i].text
            if w.hasPrefix("-") {
                guard allowedFlags.contains(w) else { return "open \(w) isn't allowed in a run line (use open <file>, open -a <App> <file> or open -R <file>)." }
                if w == "-a" {
                    guard i + 1 < args.count else { return "open -a needs an app name." }
                    let app = args[i + 1].text.lowercased().replacingOccurrences(of: ".app", with: "")
                    if codeApps.contains(where: { app.hasSuffix($0) }) { return "VeloDive's run lines don't open files in \(args[i + 1].text)." }
                    i += 2
                    continue
                }
                i += 1
                continue
            }
            let l = w.lowercased()
            if l.contains("://") || l.range(of: #"^[a-z][a-z0-9+.-]*:"#, options: .regularExpression) != nil {
                return "To open a website use open <address> as its own command (not run)."
            }
            // By its name, and by what a link or a pattern (*.*) leads to.
            if let p = ([absolute(w)] + (args[i].glob ? expand(args[i]) : [])).first(where: { RunsCode.runs(path: $0) }) {
                return "VeloDive's run lines don't open “\(FolderLook.name(p))”: it runs something when it is opened. "
                    + "To open it, or an app, write open <path or app> as its own command."
            }
            i += 1
        }
        return nil
    }

    /// A path out of bounds: hidden or Library folders anywhere; for writers, outside the home folder,
    /// /tmp and /Volumes, with ".." or a pattern that could reach the home folder itself.
    static func pathProblem(_ w: Word, writes: Bool, home: String) -> String? {
        let text = w.text
        let abs = text.hasPrefix("/") ? text : home + "/" + text
        let comps = abs.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        for (n, comp) in comps.enumerated() {
            if comp.hasPrefix(".") && ![".", "..", ".Trash", ".DS_Store", ".localized"].contains(comp) {
                return "VeloDive's run lines stay out of hidden files and folders (\(comp))."
            }
            if comp.lowercased() == "library" { return "VeloDive's run lines stay out of Library folders." }
            if w.glob && n < comps.count - 1 && comp.contains(where: { "*?".contains($0) }) {
                return "A pattern (* or ?) may only be in the last part of a path: \(w.raw). Use find to look in several folders."
            }
            if writes && comp == ".." { return "Paths with .. aren't allowed when changing files: write the full path." }
        }
        guard writes else { return nil }
        let inside = [home + "/", "/tmp/", "/private/tmp/", "/Volumes/"]
        guard inside.contains(where: { abs.hasPrefix($0) }) else {
            return "VeloDive changes files only inside your home folder (\(abs) isn't)."
        }
        // A pattern right in the home folder could catch Desktop, Documents and the rest.
        if w.glob {
            let parent = "/" + comps.dropLast().joined(separator: "/")
            if parent == home || comps.count <= 1 { return "A pattern right in your home folder could move whole folders; name them." }
        }
        return nil
    }

    // MARK: Reading the line

    struct Word {
        var text = ""          // as the program gets it: quotes gone, ~ and $HOME made the home folder
        var raw = ""           // as written
        var glob = false       // has * or ? outside quotes
        var plain = true       // no quotes, escapes, ~ or $HOME
        var tilde = false      // starts with ~ or $HOME
    }
    enum Target { case read, write }
    enum Token { case word(Word), op(String), redirect(String), file(Word, Target) }
    enum Lexed { case ok([Token]); case bad(String) }

    /// The line the way zsh reads it, refusing everything that would let zsh build a different
    /// command than the words show.
    static func lex(_ line: String, home: String) -> Lexed {
        var tokens: [Token] = []
        var w = Word()
        var inWord = false
        var target: Target? = nil     // the next word is the file of a < or > redirect
        let chars = Array(line)
        var i = 0
        func end() {
            if inWord {
                if let t = target { tokens.append(.file(w, t)); target = nil } else { tokens.append(.word(w)) }
            }
            w = Word(); inWord = false
        }
        func homeAt(_ j: Int) -> Bool {     // "$HOME" not followed by a name character
            guard j + 4 < chars.count, String(chars[(j + 1)...(j + 4)]) == "HOME" else { return false }
            if j + 5 < chars.count, chars[j + 5].isLetter || chars[j + 5].isNumber || chars[j + 5] == "_" { return false }
            return true
        }
        func after(_ j: Int) -> String { j < chars.count ? String(chars[j...]) : "" }
        let noSubst = "VeloDive's run lines can't use $(…), backticks, braces, brackets or parentheses: write the command itself."
        while i < chars.count {
            let ch = chars[i]
            switch ch {
            case " ", "\t":
                end()
            case "\n", ";":
                end()
                if target != nil { return .bad("A < or > needs a file name after it.") }
                tokens.append(.op(";"))
            case "'":
                inWord = true; w.plain = false; w.raw.append(ch)
                i += 1
                while i < chars.count, chars[i] != "'" { w.text.append(chars[i]); w.raw.append(chars[i]); i += 1 }
                guard i < chars.count else { return .bad("A quote isn't closed.") }
                w.raw.append("'")
            case "\"":
                inWord = true; w.plain = false; w.raw.append(ch)
                i += 1
                while i < chars.count, chars[i] != "\"" {
                    let c = chars[i]
                    if c == "\\", i + 1 < chars.count, "$`\"\\".contains(chars[i + 1]) {
                        w.text.append(chars[i + 1]); w.raw.append(c); w.raw.append(chars[i + 1]); i += 2; continue
                    }
                    if c == "`" { return .bad(noSubst) }
                    if c == "$" {
                        guard homeAt(i) else { return .bad("Inside quotes only $HOME may be used, nothing else with $.") }
                        if w.text.isEmpty { w.tilde = true }
                        w.text += home; w.raw += "$HOME"; i += 5; continue
                    }
                    w.text.append(c); w.raw.append(c); i += 1
                }
                guard i < chars.count else { return .bad("A quote isn't closed.") }
                w.raw.append("\"")
            case "\\":
                guard i + 1 < chars.count else { return .bad("A line can't end with \\.") }
                if chars[i + 1] == "\n" { i += 2; continue }
                inWord = true; w.plain = false
                w.text.append(chars[i + 1]); w.raw.append(ch); w.raw.append(chars[i + 1]); i += 1
            case "$":
                guard homeAt(i) else { return .bad("Only $HOME may be used, no other $ (no variables, $'…' or $(…)).") }
                inWord = true; w.plain = false
                if w.text.isEmpty { w.tilde = true }
                w.text += home; w.raw += "$HOME"; i += 5; continue
            case "~":
                if !inWord {
                    let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
                    guard next == nil || next == "/" || next == " " || next == ";" || next == "\n" else {
                        return .bad("Only ~ or ~/… may be used, not ~name.")
                    }
                    inWord = true; w.plain = false; w.tilde = true
                    w.text += home; w.raw.append(ch)
                } else {
                    w.text.append(ch); w.raw.append(ch)
                }
            case "*", "?":
                inWord = true; w.glob = true; w.text.append(ch); w.raw.append(ch)
            case "(", ")", "{", "}", "`", "[", "]":
                return .bad(noSubst)
            case "<":
                end(); tokens.append(.redirect("<")); target = .read
            case "&":
                if i + 1 < chars.count, chars[i + 1] == "&" { end(); tokens.append(.op("&&")); i += 1 }
                else if after(i + 1).hasPrefix(">/dev/null") { end(); tokens.append(.redirect("&>/dev/null")); i += 11; continue }
                else { return .bad("Background jobs (&) aren't allowed in a run line.") }
            case "|":
                if i + 1 < chars.count, chars[i + 1] == "|" { end(); tokens.append(.op("||")); i += 1 }
                else if i + 1 < chars.count, chars[i + 1] == "&" { return .bad("|& isn't allowed; use 2>&1 |.") }
                else { end(); tokens.append(.op("|")) }
            case ">":
                // Throwing output away, joining errors into it, or writing it to a file (> or >>).
                let fd = inWord && w.plain && (w.text == "1" || w.text == "2") ? w.text : nil
                if fd != nil { w = Word(); inWord = false } else { end() }
                let rest = after(i + 1)
                if rest.hasPrefix("/dev/null") { tokens.append(.redirect((fd ?? "") + ">/dev/null")); i += 10; continue }
                if fd == "2" && rest.hasPrefix("&1") { tokens.append(.redirect("2>&1")); i += 3; continue }
                if rest.hasPrefix(">") { tokens.append(.redirect((fd ?? "") + ">>")); i += 1 } else { tokens.append(.redirect((fd ?? "") + ">")) }
                target = .write
            default:
                inWord = true; w.text.append(ch); w.raw.append(ch)
            }
            i += 1
        }
        end()
        if target != nil { return .bad("A < or > needs a file name after it.") }
        while let last = tokens.last, case .op = last { tokens.removeLast() }
        return .ok(tokens)
    }

    /// The line to run: the words as written; mv and cp with -v (say what moved) and -n (never
    /// overwrite) unless that command has -f.
    static func rebuild(_ tokens: [Token]) -> String {
        var out: [String] = []
        var i = 0
        while i < tokens.count {
            switch tokens[i] {
            case .op(let o): out.append(o)
            case .redirect(let r): out.append(r)
            case .file(let w, _): out.append(w.raw)
            case .word(let w):
                out.append(w.raw)
                let atStart: Bool = { if i == 0 { return true }; if case .op = tokens[i - 1] { return true }; return false }()
                if atStart && (w.text == "mv" || w.text == "cp") {
                    var forced = false
                    var j = i + 1
                    while j < tokens.count {
                        if case .op = tokens[j] { break }
                        if case .word(let a) = tokens[j], a.text.hasPrefix("-"), !a.text.hasPrefix("--"), a.text.contains("f") { forced = true }
                        j += 1
                    }
                    out.append("-v")
                    if !forced { out.append("-n") }
                }
            }
            i += 1
        }
        return out.joined(separator: " ")
    }

    /// The output as the model sees it: its start and end when it is long.
    public static func clipOutput(_ s: String, limit: Int = maxOutputChars) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count > limit else { return t }
        let head = t.prefix(limit * 2 / 3)
        let tail = t.suffix(limit / 3)
        return head + "\n… (\(t.count - head.count - tail.count) characters left out: narrow it with | grep, | head or | tail) …\n" + tail
    }

    /// Exit 1 is an answer, not a failure, for these (no match, files differ).
    public static func exitOneIsAnswer(_ lastProgram: String?) -> Bool {
        guard let p = lastProgram else { return false }
        return ["grep", "egrep", "fgrep", "diff", "cmp"].contains(p)
    }
}
