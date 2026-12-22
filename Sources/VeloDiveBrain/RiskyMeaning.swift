// A question must never come back as something that sends, pays or deletes ("did that work?" → "Send
// Sam the message …": the model repeated the last request, 1 time in 4 in the chain tests). What gives
// it away is an instruction to do that, not the word: "how much do I have to pay?" means "Tell me how
// much I have to pay", and was stopped with "Should I do that again?" because it said "pay" (23 Dec 2026).
//
// So the meaning is read clause by clause: does one of them tell VeloDive to do the risky thing? And
// when the person's own words told it to ("can you send Sam the file?"), it isn't a question at all.

import Foundation

enum RiskyMeaning {
    /// These words were a question, and what they were understood as is a risky thing to do.
    static func answersQuestion(said: String, meant: String) -> Bool {
        guard PlanGate.isQuestion(said), commands(meant, understood: true) else { return false }
        // "Can you email them …?" asks for it to be done; "can you check if it was sent?" still asks.
        let own = unwrapped(said)
        if own.unwrapped, !PlanGate.isQuestion(own.words), !lookers.contains(own.words.split(separator: " ").first.map(String.init) ?? "") { return false }
        return !commands(own.words) && !clauses(own.words).contains { senders.contains($0.split(separator: " ").first { !leadIns.contains(String($0)) }.map(String.init) ?? "") }
    }

    /// Does this text tell someone to do something risky: "Send the draft", "open Mail and delete it",
    /// "Press “Pay now”"? Not: "Tell me how much to pay", "Open the order page", "Check if it was sent".
    static func commands(_ text: String, understood: Bool = false) -> Bool {
        clauses(text).contains { clause in
            let words = clause.split(separator: " ").map(String.init)
            guard let verb = words.first(where: { !leadIns.contains($0) }) else { return false }
            let rest = words.drop { leadIns.contains($0) }
            if Safety.riskWords.matches(verb) || twoWord(rest) { return true }
            if !understood || doers.contains(verb) { return doers.contains(verb) && Safety.riskWords.matches(rest.dropFirst().joined(separator: " ")) }
            guard Safety.riskWords.matches(clause) else { return false }
            // Looking something up or saying it, whatever it is about.
            if tellers.contains(verb) { return false }
            // "Open the order page" looks; "open Mail to send the draft" doesn't.
            if goers.contains(verb) { return clause.range(of: #"(?<!how )(?<!what )(?<!where )\bto (?:"# + riskyVerbs + #")\b"#, options: .regularExpression) != nil }
            return true
        }
    }

    /// "check out the cart", "log out of Gmail", "sign out".
    private static func twoWord(_ words: ArraySlice<String>) -> Bool {
        let two = words.prefix(2).joined(separator: " ")
        return ["check out", "log out", "sign out"].contains(two)
    }

    private static let leadIns: Set<String> = ["now", "please", "again", "also", "just", "next", "finally", "first", "go", "ahead", "try", "to", "so", "ok", "okay",
                                               "quickly", "immediately", "yes"]
    private static let tellers: Set<String> = ["say", "tell", "read", "find", "list", "check", "explain", "compare", "count", "show", "look", "see", "describe", "summarize", "summarise", "search", "answer",
                                               "give", "get", "report", "verify", "calculate", "translate", "work", "figure", "watch", "identify", "add", "take", "who", "what", "when", "where", "which", "how", "why", "whether"]
    private static let goers: Set<String> = ["open", "go", "navigate", "switch", "use", "scroll", "view"]
    private static let riskyVerbs = "send|delete|remove|erase|trash|buy|purchase|pay|order|check out|transfer|submit|post|publish|sign out|log out|uninstall|empty|format|reset|discard|replace|overwrite|clear|revert|leave|block|deactivate"
    private static let doers: Set<String> = ["press", "click", "tap", "hit", "choose", "select", "pick", "use", "confirm", "make", "place", "complete", "finish",
                                             "do", "redo", "repeat", "retry", "approve", "process", "authorize", "authorise", "double-click"]

    /// Asking with these is still asking.
    private static let lookers: Set<String> = ["check", "see", "look", "verify", "confirm", "find", "know", "remind", "say", "make"]
    /// Telling VeloDive to write to someone, or to get rid of something, in words that aren't on the risk list.
    private static let senders: Set<String> = ["email", "e-mail", "mail", "message", "text", "write", "reply", "respond", "answer", "forward", "share", "upload",
                                               "invite", "call", "move", "throw", "cancel", "book", "tell"]

    /// The person's words without the polite wrapping: "hey can you please send it?" → "send it".
    private static func unwrapped(_ said: String) -> (words: String, unwrapped: Bool) {
        var s = said.lowercased().replacingOccurrences(of: "’", with: "'")
        s = s.replacingOccurrences(of: #"\b(?:hey|hi|ok|okay|um+|uh+|please|velo\s?dive|kindly)\b[, ]*"#, with: "", options: .regularExpression)
        // Only a request to do it: "did you send", "how do I send", "should I send" stay questions.
        let bare = s.replacingOccurrences(of: #"(^|[,.;?!]\s*|\b(?:and|then|so|but)\s+)(?:(?:can|could|would|will) you|i (?:want|need|'?d like) you to|go ahead and|let's|you can)\s+"#,
                                          with: "$1", options: .regularExpression)
        guard bare != s else { return (s, false) }
        return (bare.trimmingCharacters(in: CharacterSet(charactersIn: " ?.!")), true)
    }

    /// The parts of an instruction, split where a new one can begin, never inside a quotation.
    private static func clauses(_ text: String) -> [String] {
        var s = ""
        var quoted = false
        for c in text.lowercased() {
            if c == "“" { quoted = true } else if c == "”" { quoted = false } else if c == "\"" { quoted.toggle() }
            // In a quotation a space is kept out of the way of " and ", a comma or a full stop.
            if quoted, c == " " { s.append("\u{a0}") } else if quoted, ",.;:?!".contains(c) { s.append("\u{a0}") } else { s.append(c) }
        }
        for joint in [" and then ", " and ", " then ", " but ", " after that ", " plus ", " & ", " — ", " – ", "\n"] { s = s.replacingOccurrences(of: joint, with: "\u{1}") }
        return s.replacingOccurrences(of: #"[,;:?!]\s+|\.\s+|[?!.]$"#, with: "\u{1}", options: .regularExpression)
            .components(separatedBy: "\u{1}")
            .map { $0.replacingOccurrences(of: "\u{a0}", with: " ").replacingOccurrences(of: #"["“”()]"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}
