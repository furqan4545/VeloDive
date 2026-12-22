// The planner's line grammar (docs/ARCHITECTURE.md › Command language). One line = one command.
// Strict on purpose: a line with extra words is rejected (and reported back to the model)
// instead of being half-run. Freefall's parser silently dropped a second command on the same
// line (their issues #1052, #1763); we never do that.

import Foundation
import VeloDiveShared

/// A command the planner wrote. Element clicks other than a plain press need the element's
/// frame, so the Agent turns them into a mouse click on the element's centre.
enum PlannerCommand: Equatable {
    case action(Action)
    case elementClick(Int, MouseButton, Int)    // "doubleclick #4", "rightclick #2"
    case waitFor(String, Double)                 // "waitfor Skip 30": until a NEW element with those words appears
    /// "click 412 603 Pause button": a picture point plus the name of what is there; VeloDive moves
    /// the click onto that control when one is near (LabelSnap).
    case labeledClick(Double, Double, String, MouseButton, Int)
}

enum ParsedLine: Equatable {
    case command(PlannerCommand)
    case skip                 // blank line or a ``` fence: not an error
    case reject(String)       // reason, in plain words, for the model's feedback
}

enum CommandParser {
    static let maxWait = 30.0   // "stop it after 15 seconds" waits in one step
    static let maxScroll = 50

    /// Parses one line. Case-insensitive verbs; strips fences, bullets, numbering, backticks
    /// and trailing punctuation.
    static func parse(_ raw: String) -> ParsedLine {
        var line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.isEmpty { return .skip }
        if line.hasPrefix("```") { return .skip }
        line = stripDecoration(line)
        if line.isEmpty { return .skip }

        let (verbRaw, rest) = splitVerb(line)
        // "Done. Typed it", "key: enter": punctuation stuck to the verb is not part of it.
        let verb = verbRaw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".,:;!"))
        switch verb {
        case "open", "launch":
            if let mail = EmailLink.read(rest) {
                let link = EmailLink.link(mail)
                guard link.count <= EmailLink.longest else { return .reject("that text is too long for a link: open the email without body=, then type the text into it") }
                return .command(.action(.open(link)))
            }
            let target = unquote(trimTrailingPunct(rest))
            guard !target.isEmpty else { return .reject("open needs an app, website or URL") }
            if let why = secondCommand(in: target, verb: "open", list: false) { return .reject(why) }
            return .command(.action(.open(target)))
        case "switch", "activate", "focus":
            var target = unquote(trimTrailingPunct(rest))
            if target.lowercased().hasPrefix("to ") { target = String(target.dropFirst(3)) }
            guard !target.isEmpty, !target.hasPrefix("#") else { return .reject("switch needs an app name") }
            if let why = secondCommand(in: target, verb: "switch", list: true) { return .reject(why) }
            return .command(.action(.switchTo(target)))
        case "quit":
            let target = unquote(trimTrailingPunct(rest))
            guard !target.isEmpty else { return .reject("quit needs an app name") }
            if let why = secondCommand(in: target, verb: "quit", list: true) { return .reject(why) }
            return .command(.action(.quit(target)))
        case "press", "click", "tap":
            return parsePressOrClick(verb: verb, rest: trimTrailingPunct(rest))
        case "rightclick", "right-click":
            return parsePointClick(rest: trimTrailingPunct(rest), button: .right, count: 1, verb: verb)
        case "doubleclick", "double-click", "double":
            let r = rest.lowercased().hasPrefix("click ") ? String(rest.dropFirst(6)) : rest
            return parsePointClick(rest: trimTrailingPunct(r), button: .left, count: 2, verb: "doubleclick")
        case "right" where rest.lowercased().hasPrefix("click "):
            return parsePointClick(rest: trimTrailingPunct(String(rest.dropFirst(6))), button: .right, count: 1, verb: "rightclick")
        case "type", "write":
            return parseType(rest)
        case "key", "keys", "hotkey", "shortcut", "keypress":
            let r = trimTrailingPunct(unquote(rest))
            guard let combo = KeyCombo.parse(r) else {
                return .reject("unknown key \"\(r)\" (write it like: key cmd+t, key enter, key esc)")
            }
            return .command(.action(.key(combo)))
        case "scroll":
            return parseScroll(trimTrailingPunct(rest))
        case "wait", "sleep":
            return parseWait(trimTrailingPunct(rest))
        case "waitfor", "waituntil", "wait-for", "wait_for":
            return parseWaitFor(trimTrailingPunct(rest))
        case "drag":
            return parseDrag(trimTrailingPunct(rest))
        case "draw", "sketch", "trace":
            return parseDraw(trimTrailingPunct(rest))
        case "mousedown", "mousemove", "mouseup", "mouse":
            return parseMouse(verb: verb, rest: trimTrailingPunct(rest))
        case "watch", "observe":
            return parseWatch(trimTrailingPunct(rest))
        case "run", "shell", "terminal", "cmd", "exec", "bash", "zsh":
            // The command line as written (no trailing-punctuation trim: "ls *." is a command).
            var c = rest.trimmingCharacters(in: .whitespaces)
            if c.hasPrefix("$ ") { c = String(c.dropFirst(2)) }
            if c.count >= 2, c.first == "`", c.last == "`" { c = String(c.dropFirst().dropLast()) }
            c = c.trimmingCharacters(in: .whitespaces)
            guard !c.isEmpty else { return .reject("run needs a command line, e.g. run ls -1 ~/Desktop") }
            return .command(.action(.shell(c)))
        case "find", "locate":
            // find supabase invoice pdf: from VeloDive's own list of files (FileCommands.swift).
            let what = unquote(rest.trimmingCharacters(in: .whitespaces))
            guard !what.isEmpty, !isSentence(line) else { return .reject("find needs words, e.g. find lease pdf in downloads") }
            // find "$HOME" -name "x": a command line without its run.
            if findLine.matches(rest) {
                return .command(.action(.shell("find " + rest.trimmingCharacters(in: .whitespaces))))
            }
            return .command(.action(.findFiles(what)))
        case "read":
            let path = FileCommands.expand(rest)
            guard path.hasPrefix("/"), path.count > 1 else { return .reject("read needs a file's full path, e.g. read \"$HOME/Downloads/lease.pdf\"") }
            return .command(.action(.readFile(path)))
        case "look":
            let r = trimTrailingPunct(rest).lowercased()
            if r.isEmpty || r == "at the screen" || r == "at screen" { return .command(.action(.look)) }
            // look "$HOME/Desktop/Screenshots" [27]: that folder's pictures, 26 at a time.
            var spec = rest.trimmingCharacters(in: .whitespaces)
            var from = 1
            if let sp = spec.lastIndex(of: " "), let n = Int(spec[spec.index(after: sp)...]), n >= 1 {
                from = n
                spec = String(spec[..<sp]).trimmingCharacters(in: .whitespaces)
            }
            spec = unquote(spec)
            guard spec.contains("/") || spec.contains("*") || spec.hasPrefix("~") || spec.hasPrefix("$") else {
                return .reject("look takes nothing, or a folder of pictures: look \"$HOME/Desktop/Screenshots\"")
            }
            return .command(.action(.lookFiles(spec, from)))
        case "say", "tell", "answer", "reply":
            let text = unquote(rest.trimmingCharacters(in: .whitespaces))
            guard !text.isEmpty else { return .reject("say needs a message") }
            return .command(.action(.say(text)))
        case "done", "finish", "finished", "complete", "next":
            // `next`: the plan's current step is done (AgentRun.advancePlanStep); without a plan, done.
            let summary = unquote(rest.trimmingCharacters(in: CharacterSet(charactersIn: " :-")))
            return .command(.action(.done(summary.isEmpty ? nil : summary)))
        default:
            return .reject("\"\(String(line.prefix(60)))\" is not a command")
        }
    }

    /// Every verb `parse` knows (the first word of a command line).
    static let verbs: Set<String> = [
        "open", "launch", "switch", "activate", "focus", "quit", "press", "click", "tap", "rightclick",
        "right-click", "doubleclick", "double-click", "double", "right", "type", "write", "key", "keys",
        "hotkey", "shortcut", "keypress", "scroll", "wait", "waitfor", "waituntil", "sleep", "look", "say", "tell", "answer", "reply",
        "done", "finish", "finished", "complete", "next",
        "drag", "draw", "sketch", "trace", "mousedown", "mousemove", "mouseup", "mouse", "watch", "observe",
        "run", "shell", "terminal", "cmd", "exec", "bash", "zsh", "find", "locate", "read",
    ]

    /// The line starts with one of VeloDive's own words (a command, or check / note / thought),
    /// so after " | " it is a new line, not more of the one before it.
    static func startsCommand(_ raw: String) -> Bool {
        let line = stripDecoration(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        let word = splitVerb(line).0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".,:;!?*\"'"))
        return verbs.contains(word) || ["check", "note", "thought", "step"].contains(word)
    }

    /// A line of plain words, not a command: "Looking at the screenshot, I can see …",
    /// "**Step 1**", "Okay, let me press #4". The planner ignores these (with one line of
    /// feedback) instead of dropping the rest of the turn. A line that starts like a command,
    /// or with structure (#, <, {, [, `), is a malformed command and is still rejected.
    static func isProse(_ raw: String) -> Bool {
        let line = stripDecoration(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        guard let first = line.first else { return false }
        if "#<{[(`".contains(first) { return false }
        let word = splitVerb(line).0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".,:;!?*\"'"))
        if word.isEmpty { return false }
        if verbs.contains(word) { return isSentence(line) }
        if !line.contains(" "), KeyCombo.parse(word) != nil { return false }   // "enter": a key without its verb
        return true
    }

    /// "Find the Send button and press it.", "Read the mail first.": the model thinking aloud with a word that
    /// is a command too. Its commands are bare lowercase words, and `read` always names a path.
    private static func isSentence(_ line: String) -> Bool {
        let (verb, rest) = splitVerb(line)
        switch verb.lowercased() {
        case "read": return !FileCommands.expand(rest).hasPrefix("/")
        case "find", "locate": return verb.first?.isUppercase == true && (rest.hasSuffix(".") || joinedCommand.matches(rest))
        default: return false
        }
    }

    /// What follows `find` in a command line: a folder to look in or one of its options. " - " is only a
    /// dash in a name ("Plan - Final.txt").
    private static let findLine = Rx(#"^["']?(?:/|~|\$HOME|\$\{HOME\}|\.\.?[/ ])|(?:^|\s)-(?:i?name|i?path|i?regex|type|size|[acm](?:time|min)|newer\w*|m(?:ax|in)depth|empty|not|print0?|exec|delete)\b"#)

    /// The public, simpler form: an Action or nil (skips and rejects are both nil).
    static func parseAction(_ raw: String) -> Action? {
        guard case .command(let c) = parse(raw) else { return nil }
        switch c {
        case .action(let a): return a
        case .elementClick(let n, .left, 1): return .press(n)
        case .elementClick: return nil   // needs the element's frame from the snapshot
        case .waitFor: return nil
        case .labeledClick(let x, let y, _, let b, let n): return .click(.grid(x, y), b, n)
        }
    }

    // MARK: - Pieces

    /// "open Safari and press #3", "open Notes; key cmd+n": a second command hidden in the
    /// target would be dropped while the line reports ok (Freefall #1052). `list` also refuses
    /// "quit Safari and Chrome" (only the first app would be quit).
    private static let joinedCommand = Rx(#"(?:,|;|\band\b|\bthen\b)\s*(?:then\s+)?(?:press|type|write|key|keys|hit|click|tap|rightclick|right-click|doubleclick|double-click|scroll|open|launch|switch|quit|say|done|wait|look|go|navigate|select|search|find|enter)\b|(?:,\s*|\band\s+)then\b"#)
    private static let appList = Rx(#"\sand\s|,|&"#)

    static func secondCommand(in target: String, verb: String, list: Bool) -> String? {
        let t = target.trimmingCharacters(in: .whitespaces)
        let isURL = (t.lowercased().hasPrefix("http://") || t.lowercased().hasPrefix("https://")) && !t.contains(" ")
        if isURL { return nil }
        let tail = "one command per line: put each command on its own line"
        if t.contains(";") || t.range(of: #"#\d"#, options: .regularExpression) != nil || joinedCommand.matches(t) {
            return "\(verb) takes one target; \(tail)"
        }
        if list && appList.matches(t) { return "\(verb) takes one app; \(tail)" }
        return nil
    }

    /// A number from the model for a message, without ever trapping: nan, inf and 1e20
    /// would crash Int(Double).
    static func fmt(_ d: Double) -> String {
        guard d.isFinite else { return d.isNaN ? "nan" : (d > 0 ? "inf" : "-inf") }
        if abs(d) >= 1e9 { return String(format: "%.3g", d) }
        return String(format: "%.0f", d)
    }

    /// Strips list bullets ("- ", "* ", "• ", "1. ", "2) "), quote markers and wrapping backticks.
    static func stripDecoration(_ s: String) -> String {
        var line = s
        var changed = true
        while changed {
            changed = false
            let before = line
            if line.hasPrefix("`") && line.hasSuffix("`") && line.count >= 2 {
                line = String(line.dropFirst().dropLast())
            }
            for p in ["- ", "* ", "• ", "> ", "→ ", "-> "] where line.hasPrefix(p) {
                line = String(line.dropFirst(p.count))
            }
            // "1. open Safari" / "2) press #3"
            if let r = line.range(of: #"^\d{1,2}[.)]\s+"#, options: .regularExpression) {
                line = String(line[r.upperBound...])
            }
            line = line.trimmingCharacters(in: .whitespaces)
            if line != before { changed = true }
        }
        return line
    }

    static func splitVerb(_ line: String) -> (String, String) {
        guard let sp = line.firstIndex(where: { $0 == " " || $0 == "\t" }) else {
            return (trimTrailingPunct(line), "")
        }
        return (String(line[..<sp]), String(line[line.index(after: sp)...]).trimmingCharacters(in: .whitespaces))
    }

    static func trimTrailingPunct(_ s: String) -> String {
        return s.trimmingCharacters(in: CharacterSet(charactersIn: " .,;:!"))
    }

    /// Removes one pair of matching quotes (straight or curly) around the whole text.
    static func unquote(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard t.count >= 2, let f = t.first, let l = t.last else { return t }
        let pairs: [Character: Character] = ["\"": "\"", "'": "'", "\u{201C}": "\u{201D}", "\u{2018}": "\u{2019}", "`": "`"]
        if let close = pairs[f], close == l { return String(t.dropFirst().dropLast()) }
        return t
    }

    /// "#12" -> 12 (also "12" right after press, and "#12." with stray punctuation).
    static func elementNumber(_ token: String) -> Int? {
        var t = token.trimmingCharacters(in: CharacterSet(charactersIn: " .,;:()[]"))
        if t.hasPrefix("#") { t.removeFirst() } else { return nil }
        guard let n = Int(t), n >= 0, n < 100_000 else { return nil }
        return n
    }

    private static func parsePressOrClick(verb: String, rest: String) -> ParsedLine {
        let tokens = rest.split(separator: " ").map(String.init)
        if tokens.count == 1, let n = elementNumber(tokens[0]) {
            return .command(.action(.press(n)))
        }
        if verb == "click" { return parsePointClick(rest: rest, button: .left, count: 1, verb: verb) }
        // "press 3" almost always means element #3 with the # forgotten: never guess.
        if tokens.count == 1, Int(tokens[0]) != nil {
            return .reject("write press #\(tokens[0]) for element \(tokens[0]), or key \(tokens[0]) for the key")
        }
        // "press enter" / "press cmd+t": models often mean a key.
        if verb == "press", let combo = KeyCombo.parse(unquote(rest)) { return .command(.action(.key(combo))) }
        if tokens.isEmpty { return .reject("\(verb) needs an element like #3") }
        return .reject("\(verb) needs one element number like #3 (got \"\(String(rest.prefix(40)))\")")
    }

    /// "click 500 300", "click (500, 300)", "click x=500 y=300", "doubleclick #4", "rightclick 10 20".
    private static func parsePointClick(rest: String, button: MouseButton, count: Int, verb: String) -> ParsedLine {
        let tokens = rest.split(separator: " ").map(String.init)
        // "doubleclick #43" — also "doubleclick #43 file-b.txt": the words after the number only name
        // the element (live, that form was rejected and the model fell back to guessing a point).
        if let first = tokens.first, let n = elementNumber(first),
           tokens.count == 1 || (tokens.count <= 9 && tokens.dropFirst().allSatisfy({ elementNumber($0) == nil && Double($0) == nil })) {
            if button == .left && count == 1 { return .command(.action(.press(n))) }
            return .command(.elementClick(n, button, count))
        }
        let cleaned = rest.replacingOccurrences(of: "x=", with: " ").replacingOccurrences(of: "y=", with: " ")
            .replacingOccurrences(of: "x:", with: " ").replacingOccurrences(of: "y:", with: " ")
            .replacingOccurrences(of: "(", with: " ").replacingOccurrences(of: ")", with: " ")
            .replacingOccurrences(of: "[", with: " ").replacingOccurrences(of: "]", with: " ")
            .replacingOccurrences(of: ",", with: " ")
        let nums = cleaned.split(separator: " ").map(String.init)
        // "click 412 603 Pause button" / "click 412 603 (the Pause button)": the words after the
        // two numbers name what is there (at most 8 words).
        var label: String?
        if nums.count > 2, Double(nums[0]) != nil, Double(nums[1]) != nil {
            let words = nums.dropFirst(2).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"“”'.:;-")) }
                .filter { !$0.isEmpty && !["on", "the", "at", "a", "an"].contains($0.lowercased()) }
            if !words.isEmpty, words.count <= 8, words.allSatisfy({ Double($0) == nil }) { label = words.joined(separator: " ") }
        }
        guard nums.count == 2 || label != nil, let x = Double(nums[0]), let y = Double(nums[1]) else {
            return .reject("\(verb) needs x y on the 0-1000 grid, or one element like #3")
        }
        // Double() accepts "nan", "inf" and 1e999: check before any Int conversion.
        guard x.isFinite, y.isFinite, (0...1000).contains(x), (0...1000).contains(y) else {
            return .reject("point \(fmt(x)) \(fmt(y)) is outside the 0-1000 grid")
        }
        if let l = label { return .command(.labeledClick(x, y, l, button, count)) }
        return .command(.action(.click(.grid(x, y), button, count)))
    }

    private static func parseType(_ rest: String) -> ParsedLine {
        let r = rest.trimmingCharacters(in: .whitespaces)
        guard !r.isEmpty else { return .reject("type needs text") }
        let firstSpace = r.firstIndex(of: " ")
        let first = firstSpace.map { String(r[..<$0]) } ?? r
        if first.hasPrefix("#") {
            guard let n = elementNumber(first) else { return .reject("type needs an element like #3, then the text") }
            // "type #8" with no text (or "") sets the element's text to empty: it clears the field.
            // Models write this naturally for "clear the search box".
            let text = firstSpace.map { lines(unquote(String(r[r.index(after: $0)...]))) } ?? ""
            return .command(.action(.typeInto(n, text == "\"\"" ? "" : text)))
        }
        let text = lines(unquote(r))
        guard !text.isEmpty else { return .reject("type needs text") }
        return .command(.action(.type(text)))
    }

    /// "Hi Sam,\n\nSee you Monday.": \n is a new line, as in `say`. Never at the end, where it would be Return.
    private static func lines(_ text: String) -> String {
        guard text.contains("\\n") else { return text }
        // A text with backslashes of its own (C:\new, \nabla \times E, print("a\nb")) is typed as it is.
        if text.range(of: #"(?:^|[^A-Za-z])[A-Za-z]:\\|\\[^n"']|\\n(?:abla|eq|ot|otin|ewline|ewcommand|olimits|onumber|earrow)\b|[(=\[,]\s*"[^"]*\\n[^"]*""#, options: .regularExpression) != nil { return text }
        var t = text.replacingOccurrences(of: "\\n", with: "\n")
        while let last = t.last, last.isNewline || last == " " { t.removeLast() }
        return t
    }

    /// "scroll down", "scroll down 5", "scroll down 5 #3", "scroll #3 down 2", "scroll up #4".
    private static func parseScroll(_ rest: String) -> ParsedLine {
        var dir: ScrollDirection?
        var amount: Int?
        var element: Int?
        for t in rest.lowercased().split(separator: " ").map(String.init) {
            if let d = ScrollDirection(rawValue: t), dir == nil { dir = d; continue }
            if let n = elementNumber(t), element == nil { element = n; continue }
            if let n = Int(t), amount == nil { amount = n; continue }
            return .reject("scroll takes a direction (up, down, left, right), an amount and an element: \"\(rest)\"")
        }
        guard let d = dir else { return .reject("scroll needs up, down, left or right") }
        let a = max(1, min(maxScroll, amount ?? 5))
        return .command(.action(.scroll(d, a, element)))
    }

    // MARK: Drawing (21 Dec 2026)

    static let maxPathPoints = 200

    /// Every number in the text ("120 340, 200 360", "(120,340) (200,360)", "x=1 y=2"), or nil when
    /// a word that is not a number is left over (filler words like "from", "to", "then" are fine).
    static func numbers(_ text: String, allowWords: Set<String> = []) -> [Double]? {
        var t = text.lowercased()
        for c in ["x=", "y=", "x:", "y:", "r=", "r:", "(", ")", "[", "]", ",", "->", "→", ";"] { t = t.replacingOccurrences(of: c, with: " ") }
        let filler: Set<String> = ["from", "to", "then", "and", "through", "via", "at", "center", "centre", "radius", "r",
                                   "points", "point", "on", "the", "a", "of", "with"]
        var out: [Double] = []
        for w in t.split(separator: " ").map(String.init) where !w.isEmpty {
            if let d = Double(w) { out.append(d); continue }
            if filler.contains(w) || allowWords.contains(w) { continue }
            return nil
        }
        return out
    }

    /// Grid points from pairs of numbers, each inside 0...1000.
    private static func gridPoints(_ nums: [Double], verb: String) -> ([PointSpec]?, String?) {
        guard nums.count % 2 == 0 else { return (nil, "\(verb) needs x y pairs (an even count of numbers)") }
        var pts: [PointSpec] = []
        var i = 0
        while i + 1 < nums.count {
            let x = nums[i], y = nums[i + 1]
            guard x.isFinite, y.isFinite, (0...1000).contains(x), (0...1000).contains(y) else {
                return (nil, "point \(fmt(x)) \(fmt(y)) is outside the 0-1000 grid")
            }
            pts.append(.grid(x, y))
            i += 2
        }
        return (pts, nil)
    }

    /// "drag 100 200 300 400" (press at the first point, move through the rest, let go at the
    /// last): two or more points; "drag from 100 200 to 300 400"; "rightdrag" is not a thing.
    private static func parseDrag(_ rest: String) -> ParsedLine {
        guard let nums = numbers(rest) else {
            return .reject("drag takes only points: drag x1 y1 x2 y2 (more points for a path)")
        }
        guard nums.count >= 4 else { return .reject("drag needs at least two points: drag x1 y1 x2 y2") }
        guard nums.count / 2 <= maxPathPoints else { return .reject("drag takes at most \(maxPathPoints) points") }
        let (pts, why) = gridPoints(nums, verb: "drag")
        guard let p = pts else { return .reject(why ?? "bad points") }
        return .command(.action(.drag(p, .left)))
    }

    /// "draw circle 500 400 120", "draw ellipse 500 400 200 100", "draw line 100 100 400 400"
    /// (more points: straight lines through them), "draw rect 100 100 400 300", "draw curve x1 y1
    /// x2 y2 x3 y3 …" (a smooth line through them). Bare numbers: a curve.
    private static func parseDraw(_ rest: String) -> ParsedLine {
        let words = rest.split(separator: " ", maxSplits: 1).map(String.init)
        guard let first = words.first?.lowercased() else {
            return .reject("draw needs a shape: draw circle x y r, draw line x1 y1 x2 y2, draw curve x1 y1 x2 y2 x3 y3")
        }
        let shapeWords: [String: String] = ["circle": "circle", "ellipse": "ellipse", "oval": "ellipse", "line": "line",
                                            "lines": "line", "polyline": "line", "rect": "rect", "rectangle": "rect",
                                            "box": "rect", "square": "rect", "curve": "curve", "path": "curve", "stroke": "curve"]
        let shape: String
        let numText: String
        if let s = shapeWords[first.trimmingCharacters(in: CharacterSet(charactersIn: ":"))] {
            shape = s; numText = words.count > 1 ? words[1] : ""
        } else if Double(first.trimmingCharacters(in: CharacterSet(charactersIn: "(,"))) != nil {
            shape = "curve"; numText = rest
        } else {
            return .reject("draw knows circle, ellipse, line, rect and curve (got “\(String(first.prefix(20)))”)")
        }
        guard let nums = numbers(numText) else { return .reject("draw \(shape) takes only numbers after the shape") }
        func inGrid(_ v: [Double]) -> Bool { v.allSatisfy { $0.isFinite && (0...1000).contains($0) } }
        switch shape {
        case "circle":
            guard nums.count == 3 else { return .reject("draw circle needs cx cy r (three numbers)") }
            guard inGrid(Array(nums[0...1])), nums[2] > 0, nums[2] <= 500 else { return .reject("draw circle: the centre is outside the grid or the radius is not 1-500") }
            return .command(.action(.draw(.circle(nums[0], nums[1], nums[2]))))
        case "ellipse":
            guard nums.count == 4 else { return .reject("draw ellipse needs cx cy rx ry (four numbers)") }
            guard inGrid(Array(nums[0...1])), nums[2] > 0, nums[3] > 0, nums[2] <= 500, nums[3] <= 500 else {
                return .reject("draw ellipse: the centre is outside the grid or a radius is not 1-500")
            }
            return .command(.action(.draw(.ellipse(nums[0], nums[1], nums[2], nums[3]))))
        case "rect":
            guard nums.count == 4 else { return .reject("draw rect needs x1 y1 x2 y2 (two opposite corners)") }
            guard inGrid(nums) else { return .reject("draw rect: a corner is outside the 0-1000 grid") }
            return .command(.action(.draw(.rect(nums[0], nums[1], nums[2], nums[3]))))
        case "line":
            guard nums.count >= 4, nums.count % 2 == 0 else { return .reject("draw line needs x1 y1 x2 y2 (more pairs: straight lines through them)") }
            guard inGrid(nums) else { return .reject("draw line: a point is outside the 0-1000 grid") }
            guard nums.count / 2 <= maxPathPoints else { return .reject("draw line takes at most \(maxPathPoints) points") }
            if nums.count == 4 { return .command(.action(.draw(.line(nums[0], nums[1], nums[2], nums[3])))) }
            return .command(.action(.draw(.polyline(nums))))
        default:
            guard nums.count >= 4, nums.count % 2 == 0 else { return .reject("draw curve needs x y pairs: draw curve x1 y1 x2 y2 x3 y3") }
            guard inGrid(nums) else { return .reject("draw curve: a point is outside the 0-1000 grid") }
            guard nums.count / 2 <= maxPathPoints else { return .reject("draw curve takes at most \(maxPathPoints) points") }
            return .command(.action(.draw(.curve(nums))))
        }
    }

    /// "mousedown 100 200", "mousemove 150 220", "mouseup 200 240", "mouse down 100 200".
    private static func parseMouse(verb: String, rest: String) -> ParsedLine {
        var phaseWord = String(verb.dropFirst(5))      // "down" / "move" / "up" / "" for "mouse"
        var r = rest
        if phaseWord.isEmpty {
            let parts = rest.split(separator: " ", maxSplits: 1).map(String.init)
            phaseWord = parts.first?.lowercased() ?? ""
            r = parts.count > 1 ? parts[1] : ""
        }
        guard let phase = MousePhase(rawValue: phaseWord) else { return .reject("write mousedown x y, mousemove x y or mouseup x y") }
        guard let nums = numbers(r), nums.count == 2 else { return .reject("mouse\(phase.rawValue) needs one point: mouse\(phase.rawValue) x y") }
        let (pts, why) = gridPoints(nums, verb: "mouse\(phase.rawValue)")
        guard let p = pts?.first else { return .reject(why ?? "bad point") }
        return .command(.action(.mouse(phase, p)))
    }

    /// "watch", "watch 5", "watch 5 seconds": pictures two a second, shown next turn (1-8 s, default 5).
    private static func parseWatch(_ rest: String) -> ParsedLine {
        var r = rest.lowercased()
        for w in ["the screen", "screen", "for"] { r = r.replacingOccurrences(of: w, with: " ") }
        for suf in ["seconds", "second", "secs", "sec", "s"] where r.trimmingCharacters(in: .whitespaces).hasSuffix(suf) {
            r = String(r.trimmingCharacters(in: .whitespaces).dropLast(suf.count)); break
        }
        r = r.trimmingCharacters(in: .whitespaces)
        if r.isEmpty { return .command(.action(.watch(5))) }
        guard let v = Double(r), v.isFinite, v > 0 else { return .reject("watch takes a number of seconds (1-8), like watch 5") }
        return .command(.action(.watch(max(1, min(8, v)))))
    }

    /// "waitfor Skip 30", "waitfor the Skip button up to 30 seconds" → label + seconds (default 30, max 90).
    private static func parseWaitFor(_ rest: String) -> ParsedLine {
        var words = rest.replacingOccurrences(of: "\"", with: " ").replacingOccurrences(of: "“", with: " ")
            .replacingOccurrences(of: "”", with: " ").split(separator: " ").map(String.init)
        var secs = 30.0
        if let last = words.last?.lowercased(), ["seconds", "second", "secs", "sec", "s"].contains(last) { words.removeLast() }
        if let last = words.last, let v = Double(last.lowercased().replacingOccurrences(of: "s", with: "")), v > 0, v.isFinite {
            secs = min(90, v); words.removeLast()
        }
        let filler: Set<String> = ["the", "a", "an", "button", "to", "appear", "appears", "up", "for", "until", "max", "at", "most"]
        let label = words.filter { !filler.contains($0.lowercased()) }.joined(separator: " ")
        guard !label.isEmpty else { return .reject("waitfor needs the words of the button or text to wait for, like waitfor Skip 30") }
        return .command(.waitFor(label, secs))
    }

    private static func parseWait(_ rest: String) -> ParsedLine {
        // "wait for Skip", "wait until the Skip button appears": wait for something to appear.
        let lower = rest.lowercased().trimmingCharacters(in: .whitespaces)
        for prefix in ["for ", "until ", "till "] where lower.hasPrefix(prefix) {
            let after = String(rest.trimmingCharacters(in: .whitespaces).dropFirst(prefix.count))
            if let first = after.first, !first.isNumber { return parseWaitFor(after) }
            return parseWait(after)
        }
        var r = rest.lowercased()
        var factor = 1.0
        for s in [" seconds", " second", " secs", " sec", "s"] where r.hasSuffix(s) && !r.hasSuffix("ms") {
            r = String(r.dropLast(s.count)); break
        }
        if r.hasSuffix("ms") { r = String(r.dropLast(2)); factor = 0.001 }
        r = r.trimmingCharacters(in: .whitespaces)
        if r.isEmpty { return .command(.action(.wait(1))) }
        guard let v = Double(r), v >= 0, v.isFinite else { return .reject("wait needs a number of seconds") }
        return .command(.action(.wait(min(maxWait, v * factor))))
    }
}

/// Splits streamed text into complete lines as they arrive. Text after the last newline
/// waits for more text (or for `finish`).
struct LineSplitter {
    private var buffer = ""

    /// Adds text; returns every line completed by it (without the newline).
    mutating func feed(_ text: String) -> [String] {
        buffer += text
        var lines: [String] = []
        while let nl = buffer.firstIndex(where: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }) {
            lines.append(String(buffer[..<nl]))
            buffer.removeSubrange(buffer.startIndex...nl)
        }
        return lines
    }

    /// The unfinished last line, if any, and clears it.
    mutating func finish() -> String? {
        let rest = buffer
        buffer = ""
        return rest.trimmingCharacters(in: .whitespaces).isEmpty ? nil : rest
    }
}
