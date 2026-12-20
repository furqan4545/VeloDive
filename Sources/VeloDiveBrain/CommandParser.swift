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
        case "look":
            let r = trimTrailingPunct(rest).lowercased()
            guard r.isEmpty || r == "at the screen" || r == "at screen" else { return .reject("look takes nothing after it") }
            return .command(.action(.look))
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
    ]

    /// A line of plain words, not a command: "Looking at the screenshot, I can see …",
    /// "**Step 1**", "Okay, let me press #4". The planner ignores these (with one line of
    /// feedback) instead of dropping the rest of the turn. A line that starts like a command,
    /// or with structure (#, <, {, [, `), is a malformed command and is still rejected.
    static func isProse(_ raw: String) -> Bool {
        let line = stripDecoration(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        guard let first = line.first else { return false }
        if "#<{[(`".contains(first) { return false }
        let word = splitVerb(line).0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".,:;!?*\"'"))
        if word.isEmpty || verbs.contains(word) { return false }
        if !line.contains(" "), KeyCombo.parse(word) != nil { return false }   // "enter": a key without its verb
        return true
    }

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

    private static func splitVerb(_ line: String) -> (String, String) {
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
            let text = firstSpace.map { unquote(String(r[r.index(after: $0)...])) } ?? ""
            return .command(.action(.typeInto(n, text == "\"\"" ? "" : text)))
        }
        let text = unquote(r)
        guard !text.isEmpty else { return .reject("type needs text") }
        return .command(.action(.type(text)))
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
