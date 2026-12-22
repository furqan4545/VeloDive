// A request that was cut off before it finished, kept so the person's next words can build on it.
//
// The person often pauses mid-sentence ("write I love you in Claude" … "no, wait, write you are
// great"): hands-free hears two phrases, push to talk two presses. Each phrase used to start a
// fresh request that knew nothing of the one it stopped, so the rest of a sentence or a
// correction ran on its own. Now the stopped request's words, what it was understood as and what
// it had already done go with the next words to the understanding step, and the brain decides
// from the meaning (no phrase lists, the user's rule):
//   Earlier: same    the new words finish, extend or correct it: one request, the earlier part
//                    included, with what was already done carried into the turns ("Before the
//                    person added to the request, VeloDive had already done: …") and undone where
//                    they no longer want it;
//   Earlier: new     something else: only the new words; the cut-off request stays stopped;
//   Earlier: ignore  not meant for VeloDive (a video, someone else talking): the cut-off request
//                    goes on where it stopped (only when it was cut off by those words, never
//                    after a stop on purpose: then nothing happens).
// In the memory, a request joined to the one it cut off replaces that one's "stopped" entry, so
// the person's last request reads as one ("write I love you … no wait, write you are great").

import Foundation
import VeloDiveShared

struct CutOffRequest {
    /// The words as heard (several phrases joined with " … " when one cut off another unheard).
    var heard: String
    /// What it was understood as (nil: its understanding hadn't finished).
    var meant: String?
    /// "type #30 I love you -> Typed into textarea #30 [confirmed]", oldest first.
    var history: [String]
    /// What every action that worked did ("typed “I love you” into the message box").
    var doneParts: [String]
    /// The model's own notes for that request.
    var notes: [String]
    var targetPID: pid_t?
    /// Its no-repeat state: texts it typed, its last action, pages it opened (AgentTurn's guards).
    var typedKeys: Set<String> = []
    var lastActionKey: String?
    var openedPages: Set<String> = []
    /// What it did to the person's folders, so what it left there isn't forgotten when it goes on.
    var files = FileBook()
    /// It really changed something, and whether the last thing it did was look (AgentRun.lookedLast).
    var changedSomething = false
    var lookedLast = false
    /// nowMillis() when it stopped.
    var stoppedAt: Double
    /// Cut off by new words (it may go on if they weren't for VeloDive). False after a stop on
    /// purpose ("stop", Esc twice, the person took the mouse): never resumed.
    var resumable: Bool
    /// Its entries in the memory (MemoryEntry.at), replaced when the next request joins it.
    var memoryAt: [Double] = []
    /// A file's own words are in it (AgentRun.alwaysAsk), or at least a file's name: both go on with it.
    var fileWords = false
    var aboutAFile = false
    /// It was a dry run: only a dry run builds on it (a real run never carries a dry one out).
    var dryRun = false

    /// How long a cut-off request stays on offer for the next words.
    static let keepMillis: Double = 60_000

    var isFresh: Bool { nowMillis() - stoppedAt < CutOffRequest.keepMillis }

    /// What it had done, in words for the prompt: what worked, else the steps it tried (with
    /// how each ended, failures included, so nothing is undone that never happened).
    var doneLine: String {
        if !doneParts.isEmpty { return AgentRun.joinSummary(doneParts) }
        if !history.isEmpty {
            return "only tried these steps: " + history.suffix(4).map { PlannerPrompt.clip(PlannerPrompt.oneLine($0), 120) }.joined(separator: "; ")
        }
        return ""
    }

    /// The block the understanding step gets right before "The person just said".
    func promptBlock(now: Double = nowMillis()) -> String {
        let ago = max(1, Int(((now - stoppedAt) / 1000).rounded()))
        var l: [String] = []
        var first = "Cut off: \(ago) s ago the person said \"\(PlannerPrompt.clip(PlannerPrompt.oneLine(heard), 300))\""
        if let m = meant, !TextMatch.same(m, heard) {
            first += " (you understood it as: \(PlannerPrompt.clip(PlannerPrompt.oneLine(m), 240)))"
        }
        first += resumable
            ? " and VeloDive was still working on it when they started talking again, so it stopped."
            : " and they stopped it."
        l.append(first)
        let done = doneLine
        l.append(done.isEmpty ? "VeloDive had not done anything for it yet."
                              : "VeloDive had already done: \(PlannerPrompt.clip(PlannerPrompt.oneLine(done), 300)). The picture shows the screen after that.")
        l.append("The words below came after it. Decide from what they mean, the picture and the earlier requests:")
        l.append("- They finish, extend or correct that request (the rest of a sentence after a pause, \"and then …\", "
                 + "\"no, wait, write … instead\", \"actually make it …\"): Means is the whole request as they want it NOW, "
                 + "the cut-off part included, and it undoes what VeloDive already did that they no longer want (delete the text "
                 + "it typed, close what it opened). Add the line: Earlier: same")
        l.append("- They only stop it or take it back, with nothing new to do yet (\"no, no, wait\", \"hold on\", "
                 + "\"that's wrong\"): reply Answer: Stopped. Their next words may still continue or correct it.")
        l.append("- They ask for something different: Means is only the new request. Add the line: Earlier: new")
        l.append("- They were not talking to you (a video or the TV, someone else in the room, the person talking to "
                 + "someone or thinking aloud, no request in it): reply with the line Earlier: ignore and nothing else"
                 + (resumable ? ", and VeloDive goes on with the cut-off request." : ", and VeloDive does nothing.")
                 + " Words that came in the middle of a task and have nothing to do with it, with the screen or with "
                 + "doing something on this Mac (dialogue, chit-chat, a question that fits a conversation between people "
                 + "better than a request to an assistant) are most likely not for you. The person objecting to what "
                 + "VeloDive is doing (\"no\", \"wait\", \"not that\") is never this: that is stopping, above.")
        return l.joined(separator: "\n")
    }
}

/// The understanding step's verdict on the new words next to a cut-off request.
enum EarlierLink: String {
    case same, new, ignore

    /// "same", "Same.", "the same", "'same'", "new request", "ignore (a video)", "not for VeloDive"
    /// -> the kind; anything else nil. Reads the first few words, skipping little ones.
    static func parse(_ text: String) -> EarlierLink? {
        let w = PlannerPrompt.words(text).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'")) }.filter { !$0.isEmpty }
        let head = Array(w.prefix(5))
        if head.contains("ignore") || head.contains("ignored") { return .ignore }
        let joined = " " + head.joined(separator: " ") + " "
        if joined.contains(" not for ") || joined.contains(" not meant ") || joined.contains(" not talking ") { return .ignore }
        let skip: Set<String> = ["the", "a", "an", "it", "is", "its", "it's", "this", "that", "they", "request", "kind"]
        for word in head where !skip.contains(word) {
            switch word {
            case "same", "continue", "continues", "continued", "joined", "join", "joins", "correct", "corrects",
                 "correction", "corrected", "extend", "extends", "finish", "finishes", "part", "one":
                return .same
            case "new", "different", "separate", "replace", "replaces", "other", "another", "unrelated":
                return .new
            case "noise", "none", "nobody":
                return .ignore
            default:
                return nil
            }
        }
        return nil
    }
}
