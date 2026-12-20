// The instant grammar: common requests become actions with no model call (< 5 ms).
// Entry point, compound requests ("open Safari and then search for cats") and helpers.
// The single-command phrases live in InstantPhrases.swift.
// Idea from Freefall (MIT): src/freefall/instant.py — exact short phrases first, anything
// unsure goes to the planner. Written from scratch for VeloDive.

import Foundation
import CoreGraphics
import AppKit
import VeloDiveShared

/// One step of an instant command. Label clicks need the screen, so the Agent resolves them.
enum InstantStep: Equatable {
    case action(Action)
    case clickLabel(String, MouseButton, Int)   // "click Send" -> press the element titled Send
}

/// What the instant grammar may look at besides the words.
struct InstantContext {
    var frontBundleID: String?
    var pointer: CGPoint?          // the user's mouse in global points (for "click here")

    /// The live front app and mouse position.
    static func live() -> InstantContext {
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let pointer = CGEvent(source: nil)?.location
        return InstantContext(frontBundleID: front, pointer: pointer)
    }
}

enum InstantCommands {
    /// Actions for a request, or nil when it needs the planner. Never guesses.
    static func parse(_ raw: String, context: InstantContext) -> [InstantStep]? {
        let cmd = SpokenCommand(raw)
        guard !cmd.lower.isEmpty, cmd.lower.count <= 240 else { return nil }
        // "type jazz piano into the youtube search box": a named field to type into needs the
        // planner (it finds that field and replaces its text). Live: the instant "type" took the
        // whole sentence and typed where the cursor was (nowhere), failing in 66 ms.
        if ["type ", "write ", "enter ", "put "].contains(where: { cmd.lower.hasPrefix($0) }),
           [" into ", " in the ", " in a ", " in my ", " on the "].contains(where: { cmd.lower.contains($0) }),
           ["box", "field", "bar", "search", "address", "form", "input", "document", "note", "email", "message"]
            .contains(where: { cmd.lower.contains($0) }) {
            return nil
        }
        // "go to youtube and search for lo-fi": the search is on that site, not on Google.
        if let s = InstantPhrases.siteSearch(cmd), !s.play { return [.action(.open(s.url))] }
        var steps = parseCompound(cmd, context)
        // "open safari search for cats": the "and" speech left out.
        if steps == nil, let joined = implicitAnd(cmd) { steps = parseCompound(joined, context) }
        guard let all = steps, !all.isEmpty, all.count <= 12 else { return nil }
        // "open a new tab and go to github": opening the address makes the tab; a ⌘T first
        // would leave an empty tab behind.
        return all.enumerated().filter { i, step in
            guard step == .action(.key("cmd+t")), i + 1 < all.count, case .action(.open(let u)) = all[i + 1] else { return true }
            return !u.lowercased().hasPrefix("http")
        }.map { $0.element }
    }

    /// "open notes make a new note", "go to settings turn on dark mode", "text edit write a
    /// poem" (what is left of "I want to text edit write a poem"): an app name right after
    /// open/launch/start/switch to/go to, or at the very start, then another command with no
    /// "and" between (speech-to-text drops it). The request with "open … and" put in, or nil.
    static func implicitAnd(_ cmd: SpokenCommand) -> SpokenCommand? {
        let verb: String
        let words: [String]
        let follows: Set<String>
        if let g = runOnRx.groups(cmd) {
            verb = g[0]
            words = g[1].split(separator: " ").map(String.init)
            follows = followVerbs
        } else {
            // No verb at all: only verbs that clearly start work in that app ("music turn it
            // up" means the volume, not opening Music).
            verb = "open"
            words = cmd.text.split(separator: " ").map(String.init)
            follows = bareFollowVerbs
        }
        guard words.count >= 3 else { return nil }
        for n in stride(from: min(3, words.count - 2), through: 1, by: -1) {
            let tail = Array(words[n...])
            guard tail.count >= 2, follows.contains(tail[0].lowercased()) else { continue }
            let name = words[0..<n].joined(separator: " ")
            // "Open TextEdit. Write …" already has its separator.
            guard name.rangeOfCharacter(from: CharacterSet(charactersIn: ".,;:!?")) == nil,
                  AppIndex.shared.exactAppName(for: name) != nil else { continue }
            return SpokenCommand(text: "\(verb) \(name) and \(tail.joined(separator: " "))")
        }
        return nil
    }

    private static let runOnRx = Rx(#"^(open|launch|start|switch to|go to)\s+(.+)$"#)
    /// Words that start the second command of a run-on request.
    private static let followVerbs: Set<String> = commandVerbs.subtracting(["page", "tab", "command", "cmd", "control",
                                                                            "ctrl", "option", "shift", "next", "previous",
                                                                            "right", "double", "escape", "enter", "return"])
        .union(["write", "make", "create", "compose", "add", "draft", "send", "reply", "text", "message", "email",
                "set", "change", "put", "check", "read", "tell", "start"])
    private static let bareFollowVerbs: Set<String> = ["write", "type", "make", "create", "compose", "draft", "add",
                                                       "search", "find", "look", "new", "start"]

    /// Plain actions only (label clicks need the Agent): the public `parseInstant`.
    static func parseActions(_ raw: String, context: InstantContext) -> [Action]? {
        guard let steps = parse(raw, context: context) else { return nil }
        var out: [Action] = []
        for s in steps {
            guard case .action(let a) = s else { return nil }
            out.append(a)
        }
        return out
    }

    /// "open TextEdit and write I am Ali": the request starts by opening (or switching to) an
    /// app, site or folder, and the rest needs the planner. Returns that first step and the
    /// rest, so the app opens at once (no model turn for it, ~1-1.5 s) and the planner starts
    /// on the screen of the app it will work in. nil when the whole request is instant, the
    /// first part is anything else, or there is no rest.
    static func leadingOpen(_ raw: String, context: InstantContext) -> (action: Action, rest: String)? {
        let heard = SpokenCommand(raw)
        guard !heard.lower.isEmpty, heard.lower.count <= 240, parse(raw, context: context) == nil else { return nil }
        // "open youtube and play lofi", "play lofi on youtube": the site's search opens at once;
        // the planner plays a result from it.
        if let s = InstantPhrases.siteSearch(heard) ?? InstantPhrases.playOnSite(heard), s.play {
            return (.open(s.url), "play the first result for “\(s.query)”")
        }
        // "what's the weather like today": the answer is on a results page; the planner reads it.
        if let url = InstantPhrases.weatherSearch(heard) { return (.open(url), "read the weather from the results") }
        // "make a note that says …", "text mom I'm late", "turn on dark mode": the app is clear.
        if let app = InstantPhrases.intentApp(heard) { return (.open(app), heard.text) }
        let cmd = implicitAnd(heard) ?? heard
        let strong = split(cmd, strongSeparator)
        guard let head = strong.first else { return nil }
        let weak = split(head, weakSeparator)
        guard let first = weak.first else { return nil }
        let rest = (weak.dropFirst() + strong.dropFirst()).map { $0.text }
        guard !rest.isEmpty, let steps = InstantPhrases.single(first, context), steps.count == 1,
              case .action(let a) = steps[0] else { return nil }
        switch a {
        case .open(let target):
            // "open youtube, search for lofi music and play the first video": the site's search
            // results open at once and only "play the first video" goes to the planner (live:
            // the planner spent 6 turns clicking the search box, typing and pressing Return).
            if let first = rest.first, let site = KnownSites.all.first(where: { $0.home == target }),
               site.search != nil, let q = searchQuery(first), let url = KnownSites.searchURL(q, on: site) {
                let remaining = rest.dropFirst().joined(separator: ", ")
                if remaining.isEmpty { return nil }   // the whole request was instant
                return (.open(url), remaining)
            }
            return (a, rest.joined(separator: ", "))
        case .switchTo: return (a, rest.joined(separator: ", "))
        default: return nil
        }
    }

    /// "search for lofi music", "search lofi music", "look up cats", "find cats" → the query.
    private static func searchQuery(_ part: String) -> String? {
        let t = part.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " .,!?"))
        for prefix in ["search for ", "search ", "look up ", "look for ", "find "] where t.hasPrefix(prefix) {
            let q = String(t.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            return q.isEmpty ? nil : q
        }
        return nil
    }

    // MARK: - Compound requests

    /// "then", "and then", "after that", ";" always separate commands.
    private static let strongSeparator = Rx(#"\s*(?:,\s*)?\b(?:and then|and after that|after that|and also|then)\b\s*,?\s*|\s*;\s*"#)
    /// "and", a comma or a sentence end ("Open TextEdit. Write hello.") separates only when the
    /// next part starts with a command verb (parseWeak), or for the leading open.
    private static let weakSeparator = Rx(#"\s*,?\s+and\s+|\s*,\s+|\s*[.!?]\s+"#)

    static let commandVerbs: Set<String> = [
        "open", "launch", "start", "run", "go", "goto", "visit", "switch", "quit", "close", "exit",
        "press", "hit", "push", "key", "type", "scroll", "search", "google", "look", "click", "double",
        "right", "tap", "take", "mute", "unmute", "volume", "turn", "play", "pause", "resume", "next",
        "previous", "skip", "copy", "paste", "cut", "undo", "redo", "select", "save", "new", "reopen",
        "zoom", "find", "reload", "refresh", "show", "minimize", "hide", "print", "navigate", "bring",
        "focus", "page", "louder", "quieter", "command", "cmd", "control", "ctrl", "option", "shift",
        "escape", "enter", "return", "tab",
    ]

    private static func parseCompound(_ cmd: SpokenCommand, _ ctx: InstantContext) -> [InstantStep]? {
        let strongParts = split(cmd, strongSeparator)
        if strongParts.count > 1 {
            var steps: [InstantStep] = []
            for p in strongParts {
                guard let s = parseWeak(p, ctx) else { return nil }
                steps += s
            }
            return steps
        }
        return parseWeak(cmd, ctx)
    }

    /// "and" / "," split only when every later part is clearly a command of its own: a verb
    /// plus an object ("open Safari and new tab"), or an explicit key ("… and press enter").
    /// After a free-text command (search, type, play X on Y) only an explicit key may follow,
    /// so "search for vim save and quit" stays one search instead of becoming ⌘Q, and
    /// "type hello, copy that" types the whole sentence.
    private static func parseWeak(_ cmd: SpokenCommand, _ ctx: InstantContext) -> [InstantStep]? {
        let parts = split(cmd, weakSeparator)
        if parts.count > 1, let first = parts.first {
            let freeText = isFreeText(first.lower)
            let tailsOK = parts.dropFirst().allSatisfy { p in
                if isExplicitKey(p.lower) { return true }
                return !freeText && startsWithVerb(p.lower) && p.lower.split(separator: " ").count >= 2
            }
            if tailsOK {
                var steps: [InstantStep] = []
                var ok = true
                for p in parts {
                    guard let s = InstantPhrases.single(p, ctx) else { ok = false; break }
                    steps += s
                }
                if ok { return steps }
            }
        }
        // "search for salt and pepper" stays one command.
        return InstantPhrases.single(cmd, ctx)
    }

    static func startsWithVerb(_ lower: String) -> Bool {
        guard let first = lower.split(separator: " ").first else { return false }
        return commandVerbs.contains(String(first))
    }

    /// Commands whose rest is free text (a query, words to type, something to play).
    private static let freeTextPrefixes = [
        "search", "google", "look up", "lookup", "look for", "find ", "type", "dictate", "write ", "play ",
        "watch ", "show me ", "get directions", "directions",
    ]

    static func isFreeText(_ lower: String) -> Bool {
        return freeTextPrefixes.contains { lower.hasPrefix($0) }
    }

    /// "press enter", "hit the tab key", "press command shift 4".
    static func isExplicitKey(_ lower: String) -> Bool {
        for p in ["press the ", "press ", "hit the ", "hit ", "push the ", "push "] where lower.hasPrefix(p) {
            var rest = String(lower.dropFirst(p.count))
            for s in [" keys", " key"] where rest.hasSuffix(s) { rest = String(rest.dropLast(s.count)); break }
            return KeyCombo.parse(rest) != nil
        }
        return false
    }

    /// Splits keeping the user's casing in each part.
    private static func split(_ cmd: SpokenCommand, _ rx: Rx) -> [SpokenCommand] {
        let lower = cmd.lower as NSString
        let cased = (cmd.text.utf16.count == cmd.lower.utf16.count ? cmd.text : cmd.lower) as NSString
        let matches = rx.re.matches(in: cmd.lower, range: NSRange(location: 0, length: lower.length))
        guard !matches.isEmpty else { return [cmd] }
        var parts: [SpokenCommand] = []
        var start = 0
        for m in matches {
            let piece = cased.substring(with: NSRange(location: start, length: m.range.location - start))
            parts.append(SpokenCommand(text: SpeechText.trimEdges(piece)))
            start = m.range.location + m.range.length
        }
        parts.append(SpokenCommand(text: SpeechText.trimEdges(cased.substring(from: start))))
        return parts.filter { !$0.lower.isEmpty }
    }
}

/// A case-insensitive regular expression with capture helpers that keep the user's casing.
struct Rx {
    let re: NSRegularExpression
    init(_ pattern: String) {
        // Patterns are compile-time constants; a bad one is a programming error.
        re = try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    /// Capture groups of a whole-string match, taken from the cased text ("" for missing groups).
    func groups(_ cmd: SpokenCommand) -> [String]? {
        let ns = cmd.lower as NSString
        guard let m = re.firstMatch(in: cmd.lower, range: NSRange(location: 0, length: ns.length)),
              m.range.location == 0, m.range.length == ns.length else { return nil }
        let cased = (cmd.text.utf16.count == cmd.lower.utf16.count ? cmd.text : cmd.lower) as NSString
        var out: [String] = []
        for i in 1..<max(1, m.numberOfRanges) {
            let r = m.range(at: i)
            out.append(r.location == NSNotFound ? "" : cased.substring(with: r).trimmingCharacters(in: .whitespaces))
        }
        return out
    }

    func matches(_ s: String) -> Bool {
        return re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
    }
}
