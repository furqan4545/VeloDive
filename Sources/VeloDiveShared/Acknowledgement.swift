// Saying "On it" (21 Dec 2026). The user: "when I give it an instruction, the AI should speak back
// to me, on it or some sort of affirmation, so that I know it's gonna work on it now, instead of
// silently starting"; "on it, or ok boss, doing it right now"; and "it should ask me for
// clarification too if it doesn't understand anything".
//
// A clear instruction ("open Safari", "draw an apple in Edge") gets a short reply the moment the
// request is taken; a clear question ("what's on my screen?") gets "Let me check". Words that are
// clearly neither ("um, the thing from before", "open it") get nothing at first: the brain's
// understanding step decides (VeloDiveApp/Controller/Acknowledge.swift). Once it understood, the
// reply comes then; when it asks back, the question is what is heard, never a promise first.
//
// Text only, so velodive-cli can check it (velodive-cli ack "<words>").

import Foundation

public enum Acknowledgement: String {
    /// An instruction: "On it."
    case act
    /// A question: "Let me check."
    case check

    /// What VeloDive says when it takes an instruction. Short (about a second) and in the voice's
    /// own words; never the same line twice in a row (VeloDiveAppController.sayAcknowledgement).
    public static let actLines = [
        "On it.",
        "Okay boss, doing it right now.",
        "Got it, on it now.",
        "Sure thing, working on it.",
        "Right away, boss.",
        "On it, one moment.",
    ]
    /// What it says when it takes a question.
    public static let checkLines = [
        "Let me check.",
        "One sec, let me look.",
        "Checking now.",
    ]
    public static var allLines: [String] { actLines + checkLines }

    public var lines: [String] { self == .act ? Acknowledgement.actLines : Acknowledgement.checkLines }

    /// .act for a clear instruction, .check for a clear question, nil when the words alone don't
    /// say clearly what to do (then the brain's understanding decides, and may ask back).
    public static func kind(_ text: String) -> Acknowledgement? {
        // Several sentences: "There's a mess on my desktop. Can you put the files into folders?"
        // is an instruction, though it has a "?" (live 22 Dec it got "Let me check").
        let parts = sentences(text)
        if parts.count > 1 {
            let kinds = parts.map { kind($0) }
            if kinds.contains(.act) { return .act }
            return kinds.contains(.check) ? .check : nil
        }
        var w = words(text)
        // "Hey Velo, can you please open Safari" -> "open Safari".
        strip: while let first = w.first {
            if leading.contains(first) { w.removeFirst(); continue }
            if ["can", "could", "would", "will"].contains(first), w.count > 1, w[1] == "you" || w[1] == "u" {
                w.removeFirst(2); continue
            }
            for prefix in politePrefixes where w.starts(with: prefix) {
                w.removeFirst(prefix.count); continue strip
            }
            break
        }
        guard let first = w.first else { return nil }
        // Small talk ("hey, what's up?") is answered, not checked.
        if greetings.contains(w.joined(separator: " ")) { return nil }
        let rest = Array(w.dropFirst())
        // "tell Sara I'm late" is an instruction; "tell me about it" is a question.
        if first == "tell" { return rest.first == "me" ? (hasContent(rest.dropFirst(), questionFiller) ? .check : nil)
                                                       : (namesSomething(rest) ? .act : nil) }
        if verbs.contains(first) { return namesSomething(rest) ? .act : nil }
        // "do I have mail?" asks; "do that again" points back at something: the brain decides.
        if first == "do" { return ["i", "you", "we", "they", "my"].contains(rest.first ?? "") && hasContent(rest, questionFiller) ? .check : nil }
        if questionStarts.contains(first) || text.contains("?") {
            return hasContent(questionStarts.contains(first) ? rest : w, questionFiller) ? .check : nil
        }
        return nil
    }

    // MARK: Words

    /// The sentences, each with its ". ? !" (a dot inside "youtube.com" or "2.5" doesn't end one).
    static func sentences(_ text: String) -> [String] {
        var out: [String] = [], cur = ""
        let chars = Array(text)
        for (i, c) in chars.enumerated() {
            cur.append(c)
            if ".?!".contains(c), i + 1 == chars.count || chars[i + 1].isWhitespace {
                if !words(cur).isEmpty { out.append(cur.trimmingCharacters(in: .whitespaces)) }
                cur = ""
            }
        }
        if !words(cur).isEmpty { out.append(cur.trimmingCharacters(in: .whitespaces)) }
        return out
    }

    static func words(_ text: String) -> [String] {
        let t = text.lowercased().replacingOccurrences(of: "’", with: "'")
        return t.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'") })
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "'")) }
            .filter { !$0.isEmpty }
    }

    /// What follows the verb says what to act on: a word that names something ("open Safari",
    /// "turn on wifi"), or only a direction ("go back", "scroll up", "zoom in"). Not when it only
    /// points ("call her", "send it to him", "turn it off", "check this out"): the brain decides.
    static func namesSomething(_ rest: [String]) -> Bool {
        if hasContent(rest, vague.union(particles)) { return true }
        return !rest.isEmpty && rest.allSatisfy { particles.contains($0) }
    }
    static let particles: Set<String> = [
        "up", "down", "off", "on", "out", "back", "over", "in", "at", "into", "from", "of", "with", "away",
        "forward", "around", "through", "left", "right",
    ]

    /// At least one word that names something (not "it", "that", "the" …).
    static func hasContent<S: Sequence>(_ words: S, _ empty: Set<String>) -> Bool where S.Element == String {
        return words.contains { !empty.contains($0) }
    }

    /// Wake words, fillers and politeness before the instruction.
    static let leading: Set<String> = [
        "hey", "hi", "hello", "yo", "ok", "okay", "so", "uh", "uhh", "um", "umm", "erm", "er", "hmm", "mm", "well",
        "alright", "right", "oh", "now", "please", "kindly", "just", "and", "let's", "lets",
        "velo", "vello", "veilo", "vela", "velow", "vélo", "bello", "fellow",
    ]
    static let politePrefixes: [[String]] = [
        ["i", "want", "you", "to"], ["i", "need", "you", "to"], ["i'd", "like", "you", "to"],
        ["i", "would", "like", "you", "to"], ["go", "ahead", "and"], ["i", "want", "to"], ["help", "me"],
    ]
    static let greetings: Set<String> = [
        "what's up", "whats up", "sup", "how are you", "how are you doing", "how's it going", "hows it going",
        "how is it going", "what's new", "how do you do", "who are you", "what are you",
    ]
    /// Words that point at something without naming it: "open it", "send that" need the brain.
    static let vague: Set<String> = [
        "it", "that", "this", "them", "those", "these", "one", "ones", "the", "a", "an", "thing", "things",
        "stuff", "something", "again", "there", "here", "please", "now", "for", "me", "to", "and", "so", "same",
        "uh", "um", "like", "whatever", "him", "her", "his", "hers", "he", "she", "they", "their", "theirs",
        "us", "our", "its", "someone", "somebody", "everything", "all", "anything", "what", "which",
    ]
    static let questionFiller: Set<String> = vague.union([
        "is", "are", "was", "were", "am", "be", "been", "my", "your", "i", "you", "we", "they", "he", "she",
        "on", "in", "at", "of", "do", "does", "did", "about", "what's", "who", "where", "how", "why",
        "huh", "then", "help", "with", "can", "could", "up", "going", "happening", "happened", "wrong",
    ])
    static let questionStarts: Set<String> = [
        "what", "what's", "whats", "which", "who", "who's", "whose", "where", "where's", "when", "why", "how",
        "how's", "is", "isn't", "are", "aren't", "was", "were", "am", "does", "did", "have", "has", "should",
        "can", "could", "would", "will", "explain", "describe", "summarize", "summarise",
    ]
    /// Verbs that start an instruction to the Mac.
    static let verbs: Set<String> = [
        "open", "close", "quit", "launch", "start", "play", "pause", "resume", "mute", "unmute", "search", "google",
        "find", "look", "go", "navigate", "visit", "browse", "draw", "sketch", "paint", "write", "type", "send",
        "reply", "email", "message", "text", "call", "delete", "remove", "trash", "erase", "clear", "create",
        "make", "add", "set", "turn", "switch", "change", "move", "drag", "copy", "paste", "cut", "save",
        "download", "upload", "install", "uninstall", "click", "press", "tap", "scroll", "select", "rename",
        "edit", "fix", "show", "take", "book", "buy", "order", "post", "share", "schedule", "remind", "sign",
        "fill", "translate", "check", "compose", "forward", "archive", "star", "pin", "bookmark",
        "refresh", "reload", "zoom", "increase", "decrease", "raise", "lower", "maximize", "minimise", "minimize",
        "hide", "enable", "disable", "connect", "disconnect", "put", "record", "convert", "export", "import",
        "print", "sort", "organize", "organise", "run", "empty", "watch", "listen", "mark", "label", "attach",
        "insert", "replace", "undo", "redo", "update", "apply", "submit", "accept", "decline", "join", "leave",
        "follow", "like", "subscribe", "comment", "read", "note", "remember", "stop", "skip", "shuffle", "repeat",
        "duplicate", "split", "merge", "resize", "crop", "rotate", "flip", "upgrade",
    ]
}
