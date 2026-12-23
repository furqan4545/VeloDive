// One request from start to .finished: the instant path, running actions one at a time,
// confirmations and stopping. The planner turns are in AgentTurn.swift.
// Main queue only. Every callback checks `finished` first, so nothing runs after a stop.

import Foundation
import AppKit
import VeloDiveShared

final class AgentRun {
    struct Config {
        var text: String
        var mode: ActMode
        var dryRun: Bool
        var confirmRisky: Bool
        /// Words from inside a file are in this request (alwaysAsk()).
        var fileWords = false
        var maxTurns: Int
        var useVision: Bool
        var planner: LLMClient?
        var vision: LLMClient?
        var again: [Action]?          // "again": repeat these instead of parsing
        /// Settings.screenSharing == .always: every planner turn sends a fresh picture of the
        /// target window to the vision model (computer use), not only after `look`.
        var screenSharing: Bool = false
        /// Long edge in pixels of the pictures sent to the vision model.
        var imageSize: Int = 1024
        /// Settings.screenScope: .wholeScreen = the picture is the whole display the work is on and
        /// the run follows the front app (apps it opens come to the front); .appWindow = the
        /// target app's window, even behind other windows.
        var screenScope: Settings.ScreenScope = .appWindow
        /// Waits for the window to stop changing after an action and hands back its picture
        /// (VisualSettle.swift). nil = the fixed settles only.
        var settler: VisualSettling? = nil
        /// Whole screen: whether anything on the display changed since a step (Control's live view,
        /// ScreenChange.swift). nil = the run compares its own pictures.
        var changes: ScreenChangeSensing? = nil
        /// Think before acting (Settings.thinkFirst): the brain turns the words as heard into
        /// what the user means before anything runs (Understand.swift).
        var thinkFirst: Bool = false
        /// What VeloDive remembers (ConversationMemory.promptBlock()), for "it", "that", "there"
        /// and questions about earlier requests.
        var memory: String = ""
        /// The app in front when the request was said (for the memory).
        var frontApp: String? = nil
        /// ConversationMemory.generation at the start: a Forget Everything during the run means
        /// nothing of this run is written back (it was understood with the forgotten memory).
        var memoryGeneration: Int = 0
        /// The request these words came right after, cut off before it finished (CutOff.swift):
        /// the understanding step decides whether they join it, replace it, or weren't for VeloDive.
        var cutOff: CutOffRequest? = nil
        /// Try the quick way first (QuickPick.swift): off for "again", a cut-off request, an answer to
        /// VeloDive's question, and most dry runs.
        var quick: Bool = false
        /// VeloDive's last turn was a question: these words are probably the answer.
        var answersQuestion: Bool = false
    }

    /// Kinglet should have answered and didn't (still loading, or stopped).
    var kingletMissing = false

    static var noBrainMessage: String {
        BrainModule.noModelMessage?() ?? "There's no AI model for that yet. Short commands like “open Safari” still work. Open Settings › AI Model to pick one."
    }
    /// Only a safety net. The 15 s "no answer = no" countdown belongs to whoever shows the
    /// question (the app pauses it while the user holds the talk key to answer; the CLI has
    /// its own), and they always reply. A second fixed 15 s timer here would race that
    /// pausable countdown and drop a spoken "yes" that started at second 13.
    static let confirmTimeout: TimeInterval = 120
    static let maxActionsPerTurn = 6
    /// Strokes of one drawing (drag, draw, mousedown/move/up) may come several to a turn: they run
    /// one after another with no look in between, and one picture shows the result after.
    static let maxStrokesPerTurn = 12
    /// Command lines in one reply (run …): they don't need a look in between.
    static let maxCommandsPerTurn = 10

    /// config.text becomes what the user means once the brain has understood it (`heard` keeps
    /// the words as speech recognition wrote them).
    private(set) var config: Config
    let heard: String
    /// What the brain understood (nil = the words as heard were used).
    private(set) var understood: String?
    /// The steps the window shows (Understand's Steps line).
    var shownSteps: TaskPlan?
    private var understandCall: Cancellable?
    /// A short question to the AI about files (FileJob.swift).
    var fileCall: Cancellable?
    /// The files these words can be about (FileTalk.swift), for the understanding step.
    var fileBlock: String?
    /// It was done as a request about files: the next words may pick one of them.
    var wasAboutFiles = false
    /// It looked for, read or handled files (only the log cares).
    private var touchedFiles = false
    /// Understanding tries so far (a reply from a try that was cancelled or replaced is ignored).
    private var understandAttempts = 0
    /// How the run ended (for the conversation memory).
    private(set) var finalSummary: String?
    private(set) var finalSuccess = false
    /// The question the run ended with (the user's next words are probably the answer).
    private(set) var askedQuestion: String?
    /// What the run had already done when it asked (empty = nothing yet).
    private(set) var doneBeforeAsking = ""
    /// Something was typed into a password field: the memory keeps none of this run's words.
    private(set) var typedSecret = false
    /// The cut-off request (config.cutOff) has been dealt with: joined, left stopped or resumed.
    private var cutOffSettled = false
    /// Steps the cut-off request this one joined had already done: every turn sees them.
    var earlier: [String] = []
    /// What the memory keeps as said (both phrases when this run joined the one it cut off).
    private(set) var saidForMemory: String?
    /// Memory entries this run replaces (the cut-off request it joined or went on with).
    private(set) var replacesMemory: [Double] = []
    /// The next click goes straight to the real pointer (QuickPick.swift).
    var clickForReal = false
    /// Nothing of this run goes into the memory (words that weren't meant for VeloDive).
    private(set) var skipMemory = false
    /// stop() ended it (the person talked over it or stopped it), not the run itself.
    private(set) var wasStopped = false
    /// It was stopped because the person started talking again (it may go on if those words
    /// weren't for VeloDive), not on purpose.
    private(set) var stoppedForNewWords = false
    /// These words had nothing to do ("no, no, wait" -> Answer: Stopped): the cut-off request is
    /// handed back for the words after them, stopped for good (cutOffForNext).
    private var keepsCutOff = false
    /// These words joined the cut-off request (Earlier: same).
    private var joinedCutOff = false
    /// The action the executor is carrying out right now: a stop can cut it off part-way, and its
    /// completion is then never recorded.
    private var inFlight: (line: String, action: Action, snapshot: ScreenSnapshot?)?
    /// Bumped by every understandFirst: an older one's deadline leaves a newer one alone.
    private var understandRound = 0
    /// What the last click or press landed on ("Screenshot 2026-12-20 at 02.12.30.png"), for the
    /// delete question: "It deletes things" alone let the user confirm the wrong file.
    var lastTargetName: String?
    let screen: ScreenReading
    let executor: ActionExecuting
    private let onEvent: (AgentEvent) -> Void
    /// Called once when the run ends, with the instant actions it ran (for "again").
    var onFinish: ((AgentRun, [Action]?) -> Void)?

    // Run state
    let startedAt = nowMillis()
    private(set) var finished = false
    var targetPID: pid_t?
    /// The app in front when the person spoke (never VeloDive itself), and the understanding step's
    /// picture of that moment: what the request is about. Understanding can take half a minute on
    /// Muse Glimmer, and the person may switch apps meanwhile (startPlanning).
    var spokenFront: NSRunningApplication?
    var spokenShot: Screenshot?
    var firstActionAt: Double?
    var history: [String] = []       // "press #3 -> ok", for the planner
    /// What every action that worked did, for the run's summary ("Opened TextEdit, then typed …").
    var doneParts: [String] = []
    var feedback: [String] = []      // consumed by the next planner turn
    var instantRan: [Action]?
    /// The quick way pressed something and couldn't see it work (QuickPick.swift).
    var quickTried = false
    /// A snapshot read moments ago (a "click <label>" that found no match), handed to the
    /// first planner turn so it doesn't read the same screen twice.
    var handoverSnapshot: ScreenSnapshot?

    // Planner state (used by AgentTurn.swift)
    var turnNumber = 0
    var turn: TurnState?
    var stream: Cancellable?
    var snapshot: ScreenSnapshot?
    var lastSignature: Int?
    var changeExpectedAfter: String?  // last line that should have changed the screen
    /// When that line ran and the picture it was planned on (whole-screen change check).
    var changeSince: (at: Double, shot: Screenshot?)?
    /// "open TextEdit and write I am Ali": what the planner still has to do after the instant open.
    var leadRest: String?
    /// GUI-Owl's reply was already started with the request's step once (GUIOwlStep): only once a run
    /// (with a plan: once a step).
    var prefillTried = false

    // Plan-then-act (TaskPlan.swift, AgentPlan.swift)
    /// The planner's steps for a multi-step request; nil = the clicker works on the whole request.
    var plan: TaskPlan?
    /// The model's own memory for this run: facts it wrote with `note …` and mistakes it saw
    /// with `check wrong …`. Shown back to it every turn (PlannerPrompt.Turn.notes).
    var notes: [String] = []
    /// A "check wrong" reply without a command already got its one nudge (reset after an action).
    var nudgedFix = false
    /// Exact facts read from the app each turn (set by the app: ControlModule.appFacts).
    static var factsProvider: ((pid_t) -> [String])?
    /// "waitfor Skip 30": calls back with the name of a NEW element matching the words, or nil
    /// after the time is up (set by the app: ControlModule.waitForElement). The set is the names
    /// that were already there before the step (nil = read them when the wait starts).
    static var waitForProvider: ((pid_t, String, Double, Set<String>?, @escaping (String?) -> Void) -> Void)?
    /// A pointer-free click in this app changed nothing: Control gives it real clicks from now on
    /// (set by the app: ControlModule.backgroundClickIgnored).
    static var backgroundClickIgnored: ((pid_t) -> Void)?
    /// "click 412 603 Pause button": the exact centre of a control named like that near the point,
    /// with a short description, or nil (set by the app: ControlModule.snapToLabel). Any thread.
    static var snapProvider: ((CGPoint, String, pid_t?) -> (CGPoint, String)?)?
    static var underPointProvider: ((CGPoint, pid_t?) -> [(role: String, title: String)])?
    /// The facts given in the latest turn (checked against a `done` claim).
    var lastFacts: [String] = []

    // Checks after every step (AgentChecks.swift)
    /// The last action that went in, with the screen it was planned on: judged when the next
    /// turn has read the new screen.
    var lastActed: ActedRecord?
    var lastActedJudged = false
    /// This turn's code verdict on the last action (its ✓ beats the model's "check wrong").
    var codeVerdict: CodeVerdict?
    /// The latest code verdicts, for the done judge.
    var codeChecks: [String] = []
    /// The facts read for this turn before it was asked (one read per turn).
    var turnFacts: [String]?
    /// Turn limit floor: it never goes down after a re-plan (live: a re-plan cut the plan to one
    /// step, the limit fell below the turns already used, and the run stopped right after Enter).
    var turnFloor = 0
    /// The last turn whose action visibly changed something: a run still getting somewhere gets
    /// more turns when it reaches its limit (AgentTurn.nextTurn).
    var lastProgressTurn = 0
    // The 5-second watch (21 Dec 2026): pictures two a second after an action, shown to the model
    // as one grid when one picture can't show what happened (AgentTurn.watchTrigger).
    struct PendingWatch { let since: Double; let waitUntil: Double; let why: String }
    var lastActionAt: Double = 0
    var lastActionTurn = -1
    /// Command lines run since the last prompt, with their output: the next turn shows them
    /// under "Command output" (a run line's output is how the model reads what it found).
    var commandOutputs: [String] = []
    /// The how-to entries sent in this run, in the order they came (HowTo.block(for:keeping:)).
    var howTosRead: [String] = []
    /// The last few, kept for the final done check (commandOutputs is emptied by each prompt).
    var recentCommandOutputs: [String] = []
    /// Each command's last output, to notice the same command giving the same answer again
    /// (live 22 Dec: `ls -1 "$HOME/Desktop"` 14 times in one run, each counted as progress).
    var shellSeen: [String: String] = [:]
    /// The last run line repeated an earlier one exactly (same command, same output).
    var lastShellRepeated = false
    /// Turns in a row whose actions only listed or read files. Three get a push to act; at
    /// lookingStop the run ends (live 22 Dec: 9 turns of ls variations, nothing moved). Not sooner:
    /// Glimmer's normal file jobs look 4 or 5 times in a row (find the folder, list it) before acting.
    var lookingTurns = 0
    /// Those of them that found nothing or failed (searching for a folder whose name was heard a little
    /// wrong): they count only towards searchStop, so the turn that finds it isn't the last one (live
    /// 22 Dec: 5 empty searches, the folder listed at last, and the run ended there).
    var lookingForNothing = 0
    var lookedEnough: Bool { lookingTurns - lookingForNothing >= AgentRun.lookingStop || lookingTurns >= AgentRun.searchStop }
    var lookingCountedTurn = -1
    /// The last turn that listed or read files, or looked at a folder's pictures (look <folder>).
    var lastLookTurn = -1
    /// The last turn an action did something (moved files, typed, pressed, opened …).
    var lastDoTurn = -1
    /// Something was really changed in this run, not only opened or looked at.
    var changedSomething = false
    /// The turn that was asked "is everything done?" after a bare "check ok".
    var askedIfDoneTurn = -10
    /// The command output and picture sheet the model was last shown (each goes along once): shown
    /// again with that question, so an answer or a rename is never made up from memory.
    var shownOutputs: [String] = []
    var shownSheet: Data?
    /// The last thing the run did was look, with no answer after it: a bare "check ok" may be about
    /// what it saw (more to do), not about the whole request.
    var lookedLast: Bool { lastLookTurn > lastDoTurn && lastAnswerTurn <= lastLookTurn }
    static let lookingStop = 8
    static let searchStop = 14
    /// look <folder>: the lettered thumbnails, shown as a second picture next turn.
    var pendingSheet: Data?
    /// When the last action's answer came back (its strokes, presses or keys were done).
    var lastActionEndedAt: Double = 0
    /// The visual settle after the last action: true = the window went quiet before its limit,
    /// false = it was still changing at the limit, nil = no settle ran (a confirmed action, strokes).
    var lastSettleQuiet: Bool?
    var watchAsked: Double?             // a `watch` action ran: its start
    var pendingWatch: PendingWatch?
    var watchWaited = false
    var lastWatchTurn = -10
    /// An app whose screen moved in every picture (a video, an animation): "it kept changing" means
    /// nothing there, so it doesn't start a watch again.
    var alwaysMovingPID: pid_t?
    /// Where a mousedown left the button (global point); cleared by mouseup. A reply that ends
    /// with it still down gets a mouseup before the next turn, and the run's end lets go too.
    var mouseHeldAt: PointSpec?
    /// Turns in a row with no visible change before a run counts as stuck and stops.
    static let stuckTurns = 6
    /// Recent actions with the screen they ran on: "the same as two steps ago on the same screen"
    /// is going back and forth (live: Play/Pause toggled 16 turns).
    var actionTrail: [(key: String, sig: Int)] = []
    /// Steps already done, each with everything the screen showed then (values too), and how many in a
    /// row were such a repeat: going in a circle, however many steps it has. "Back and forth" above
    /// only sees two steps, and the screen does change each time, so nothing else stopped it (live
    /// 22 Dec: Mail without an account: open Mail, Cancel, open Mail … for five minutes).
    var stepsSeen: Set<String> = []
    var circleSteps = 0
    var lastStepSeen = ""
    /// The seen steps since the last new one: a circle is one of them coming round twice. "Edit, Auto,
    /// Done" on the next photo is the same three presses on an equal-looking list, but there a new
    /// click, a stroke or an arrow key comes between the rounds, and that starts the round over.
    var lap: Set<String> = []
    var circleTold = 0
    static let circleLimit = 3
    /// Where this run's own mv and cp lines put files, and whether it was asked about moving them on
    /// (live 22 Dec: the right folder at step 5, then a look around, then all of them into another
    /// folder of the same name).
    var filesPut: Set<String> = []
    var filesPutTold = false
    /// What this run did to the person's folders, and what is still lying there (FileBook.swift).
    var files = FileBook()
    /// The turn a spoken answer was held back because of it.
    var sayHeldTurn = -1
    /// The turn whose file changes left something open (FileFacts): a done written in that same turn
    /// was written without knowing it.
    var openFactsTurn = -1
    /// The last text this run typed itself.
    var lastRunTyped: String?
    /// The last click's point and the screen it ran on (a click within 20 pt on an unchanged
    /// screen is the same click).
    var lastClick: (point: CGPoint, sig: Int)?
    /// Turns in a row whose action was refused before anything was sent.
    var refusedStreak = 0
    /// The separate done check: its call, and how often it said not done.
    var judgeCall: Cancellable?
    var judgeRejections = 0
    /// The turn whose claim VeloDive's ✗ already blocked once (the same claim again is believed).
    var claimBlockedFor = -1
    /// The last answer the model said, and in which turn (a bare `done` in the next one ends on it).
    var lastAnswer: String?
    var lastAnswerTurn = -10
    /// How many finish claims the app's facts refused: from the third, the model is believed (a
    /// wrong check must never trap a run).
    var factsRefusals = 0
    /// The turn in which code ticked a plan step off, and that step's index: the model's reply in
    /// that turn judges its last action, so a `next` / `done` / bare "check ok" there must not
    /// finish the step it hasn't seen yet (review finding: a run ended "done" before Enter).
    var autoTickedTurn = -1
    var autoTickedStep = -1
    /// The turn whose facts lastFacts holds (refusals that read the facts need this turn's).
    var factsTurn = -1
    /// An action went in since the interruption detector last moved its baseline (so "another
    /// app came to the front" is that action's result, not something else's).
    var actedSinceBaseline = false
    /// The current plan step's checkable end state, and whether it already held when the step began.
    var stepCondition: StepCondition?
    var stepConditionAtStart: Bool?
    var stepConditionFor = -1

    /// A `done` the app's own facts contradict ("make it bold" but the font isn't bold; "write
    /// X" but X isn't in the text). Live: Qwen claimed "text is bold" while the app said bold: no.
    /// The text the request's last "write …" / "type …" asks for: the quoted text after it when
    /// there is one (`type in the body: "…"`), else the words up to "and", "in the" or a comma.
    static func lastTypedText(_ lowRequest: String) -> String? { typedText(lowRequest)?.text }

    /// Words right before a quote that say it is what to write, whatever stands in it.
    private static let givesWords = #"(?:^|\s)(?:saying|says?|that|reads?|reading|texts?|words?|message|body)\s*:?\s*$|:\s*$|^\s*(?:the\s+|this\s+)?(?:path|address|url|link|command)?\s*$"#

    /// Where the words begin that make the quote after them a name (`about the Supabase invoice "…"`, `in the note "…"`), or nil.
    private static func quoteName(_ before: String) -> String.Index? {
        let thing = "(?:file|folder|document|doc|note|app|page|site|window|tab|field|box|invoice|bill|receipt|contract|report|letter|spreadsheet|presentation|pdf)"
        return before.range(of: #"(?:^|\s)(?:(?:about|regarding|re|for|from|to|in|into|inside|on|onto|of|under|called|named|titled|attached|attaching)(?:\s+(?:the|my|this|that))?(?:\s+"# + thing
            + #")?|(?:about|regarding|re|of|with|using|attach|attached|attaching)(?:\s+[^\s:"“”]+){0,4}\s+"# + thing + #")\s*$"#, options: .regularExpression)?.lowerBound
    }

    /// The quoted words are a file: a path, or a name that ends the way files do.
    private static func isFile(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespaces)
        return namesFile(t) && (t.hasPrefix("/") || t.hasPrefix("~") || (t.split(separator: " ").last.map { namesFile(String($0)) } ?? false))
    }

    /// `quoted`: the request gives the text in quotes; without quotes it is a guess from the words.
    static func typedText(_ lowRequest: String) -> (text: String, quoted: Bool)? {
        let r = lowRequest
        var starts: [String.Index] = []
        for verb in ["write ", "type "] {
            var from = r.startIndex
            while let g = r.range(of: verb, range: from..<r.endIndex) {
                if g.lowerBound == r.startIndex || !r[r.index(before: g.lowerBound)].isLetter { starts.append(g.upperBound) }
                from = g.upperBound
            }
        }
        guard let start = starts.max() else { return nil }
        var want = String(r[start...])
        let quotes = CharacterSet(charactersIn: "\"“”")
        var from = want.unicodeScalars.startIndex
        while let q = want.unicodeScalars[from...].firstIndex(where: { quotes.contains($0) }) {
            // The quoted text, when the quote opens before any other sentence ("type in the body: "…"").
            let before = String(want.unicodeScalars[..<q])
            if before.contains(". ") { break }       // "sam@example.com … saying "…"": a full stop, not a dot in an address
            let inner = want.unicodeScalars[want.unicodeScalars.index(after: q)...].prefix { !quotes.contains($0) }
            // `a draft email about "/Users/…/Invoice 1207.pdf"`, `my name in "notes.txt"`: a name, not what to write.
            // Looked for in the email, a finished one was refused and written over (live 23 Dec 2026).
            let words = String(String.UnicodeScalarView(inner)), named = quoteName(before)
            if named != nil || (isFile(words) && before.range(of: givesWords, options: .regularExpression) == nil) {
                from = inner.endIndex < want.unicodeScalars.endIndex ? want.unicodeScalars.index(after: inner.endIndex) : inner.endIndex
                let after = String(want.unicodeScalars[from...]), more = after.unicodeScalars.contains(where: { quotes.contains($0) })
                // `type in the box "hello"`, `… and press enter`: nothing else there to write, so it is the text after all.
                // (`in "Shopping" that we need milk` says what to write after the name.)
                let place = named == before.startIndex && before.range(of: #"^\s*(?:in|into|inside|on|onto)\s"#, options: .regularExpression) != nil
                let ends = after.range(of: #"^[\s,.;!]*(?:$|(?:and|then)\s)"#, options: .regularExpression) != nil
                if !(place && ends && !more && !isFile(words)) {
                    if more { continue }
                    want = String(before[..<(named ?? before.endIndex)])
                    // `into the To field "…"`: only the place is left.
                    if want.range(of: #"^\s*(?:(?:in|into|inside|on|onto|the|my|a)(?:\s+|$))*$"#, options: .regularExpression) != nil { return nil }
                    break
                }
            }
            want = String(String.UnicodeScalarView(inner))
            want = want.trimmingCharacters(in: CharacterSet(charactersIn: " '‘’"))
            // A long text: its start is enough (the focused fact shows only its first ~80 characters).
            return want.count > 60 ? (String(want.prefix(40)), true) : (want.count >= 2 ? (want, true) : nil)
        }
        for stop in [", then", " then ", ", and ", " and then", " and ", " into ", " in the ", " in a ", " in my ",
                     " on the ", " in safari", " in textedit", " in notes", ",", "."] {
            if let s = want.range(of: stop) { want = String(want[..<s.lowerBound]) }
        }
        want = want.trimmingCharacters(in: CharacterSet(charactersIn: " \"'“”‘’"))
        // "write an email to Sam …": what to write, not the words themselves. Looked for on the page, a
        // finished email was refused and the model went on to press Send (live 22 Dec 2026).
        // The same for "write to them that I'll pay next month" and "write back that …".
        if ["a ", "an ", "some ", "something", "to them", "to him", "to her", "them ", "him ", "her ", "back "].contains(where: { want.hasPrefix($0) })
            || want.range(of: #"^to\s.*\s(?:that|saying|about)\s"#, options: .regularExpression) != nil { return nil }
        return want.count >= 2 && want.count <= 80 ? (want, false) : nil
    }

    static func factsContradict(_ request: String, _ facts: [String], shown: [String] = [], typed: String? = nil) -> String? {
        guard !facts.isEmpty else { return nil }
        let r = request.lowercased()
        if let f = facts.first(where: { $0.hasPrefix("Font ") }) {
            if r.contains("bold"), !r.contains("unbold"), !r.contains("not bold"), f.contains("bold: no") {
                return "Not done: the app says the text is NOT bold (\(f)). Select the text, then make it bold once (one cmd+b), then check the facts."
            }
            if r.contains("italic"), f.contains("italic: no") {
                return "Not done: the app says the text is NOT italic (\(f))."
            }
        }
        // "write I am Ali", "type hello world": that text must be in the focused text. Only the
        // LAST text to type is checked: at done the cursor is in the last field typed into, and an
        // earlier one may not read back as text (live 22 Dec: `type "team@example.com" in the To
        // field, … type in the body: "…"` was refused because Gmail shows the address as a chip,
        // and the model then spent 7 minutes "fixing" a To field that was fine).
        if let (want, quoted) = typedText(r) {
            // Normalized: TextEdit's smart quotes and dashes ("I’m", "—") are the same text; text
            // anywhere on screen counts too.
            // A guess from the words never outweighs the text this run typed itself and that is there:
            // a finished email was refused that way, and the model went on to Send (live 22 Dec 2026).
            let there = { (t: String) in facts.contains { TextMatch.contains($0, t) } || shown.contains { TextMatch.contains($0, t) } }
            let ownTextStands = !quoted && typed.map { there(String($0.prefix(40))) } == true
            if !ownTextStands, let focused = facts.first(where: { $0.hasPrefix("Focused:") }), focused.contains("character"),
               !TextMatch.contains(focused, want), !shown.contains(where: { TextMatch.contains($0, want) }) {
                return "Not done: the app's text doesn't contain “\(want)” (\(focused))."
            }
        }
        // `Delete "I love you" and type "you are great"` (a correction): the old text must be gone,
        // unless the new text holds it. Live risk: a type that appends left "I love youyou are great".
        if let re = try? NSRegularExpression(pattern: #"(?:delete|remove|erase)\s+(?:the\s+text\s+)?["“]([^"”]{2,80})["”]"#),
           let m = re.firstMatch(in: r, range: NSRange(r.startIndex..., in: r)), let g = Range(m.range(at: 1), in: r) {
            let old = String(r[g])
            let quoted = (try? NSRegularExpression(pattern: #"["“]([^"”]{1,200})["”]"#))?
                .matches(in: r, range: NSRange(r.startIndex..., in: r))
                .compactMap { Range($0.range(at: 1), in: r).map { String(r[$0]) } } ?? []
            let keptInNew = quoted.contains { $0 != old && TextMatch.contains($0, old) }
            if !keptInNew, let focused = facts.first(where: { $0.hasPrefix("Focused:") }), focused.contains("character"),
               TextMatch.contains(focused, old) {
                return "Not done: the text still has “\(old)”, which the request says to delete (\(focused)). Select it and delete it."
            }
        }
        return nil
    }
    /// No-repeat rule: the last action that worked, and every text typed this run.
    var lastActionKey: String?
    /// Wait-only replies in a row (capped; see the end-of-turn rules).
    var waitStreak = 0
    var typedKeys: Set<String> = []
    /// The first planning call is on its way: turns wait for it (whenPlanReady).
    var planPending = false
    var planWaiters: [() -> Void] = []
    var planCall: Cancellable?
    /// Planner calls left after the first plan (re-plans and interruptions), so a run can't loop.
    var planCallsLeft = 6
    /// Why the planner must look before the clicker's next turn (an interruption or no progress).
    var pendingReplan: String?
    /// The latest action that failed (not refused), for the interruption detector.
    var lastFailure: String?
    /// What the screen looked like when the current step started (interruption baseline).
    var stepWindows = Set<Int>()
    var stepFrontPID: pid_t = 0
    /// The sheet/dialog texts the last clicker turn saw (nil = no element list read yet: nothing to compare).
    var stepDialogKey: String?
    /// The clicking phase was announced to the HUD (VeloDiveModelRole "clicking").
    var announcedClicking = false
    /// The instant "open X" that runs while the first plan is being made.
    var leadOpen: Action?
    var previousActed: [String] = []
    var repeatStreak = 0
    var uselessTurns = 0
    /// Turns in a row that only looked (no action, nothing said).
    var lookOnlyTurns = 0
    /// The picture a visual settle ended on: the next turn uses it instead of a new capture.
    var settledShot: (pid: pid_t, shot: Screenshot, at: Double)?
    /// Web pages opened in this run ("instagram.com"): opening one again is refused.
    var openedPages = Set<String>()
    /// GUI-Owl / UI-TARS: the model's own words for each action line it wrote ("Click the
    /// search field"), shown with the history in its next prompt.
    var dialectNotes: [String: String] = [:]
    /// A "you're not logged in" answer was already sent back once to look again.
    var loginChallenged = false
    var needLook = false
    var lastActionFailed = false
    /// Why the screen can't be shared this run (Screen Recording off, captures failing), or nil.
    var sharingOff: String?
    var captureFailures = 0
    /// A `done` written in the same turn as unverified actions: the run ends only after the
    /// next screenshot confirms it (the outer optional is "waiting", the inner the summary).
    var pendingDone: String??
    var turnStartedAt: Double = 0
    /// Some planner line of this run acted (for "done" on a turn that can't see anything).
    var actedEver = false
    /// The question the user said no to (or didn't answer); ends the run.
    var declined: (question: String, timedOut: Bool)?
    private var confirmCancel: (() -> Void)?

    init(config: Config, screen: ScreenReading, executor: ActionExecuting, onEvent: @escaping (AgentEvent) -> Void) {
        self.config = config
        self.heard = config.text
        self.screen = screen
        self.executor = executor
        self.onEvent = onEvent
    }

    // MARK: - Start / stop / finish

    func start() {
        emit(.started(config.text))
        let front = NSWorkspace.shared.frontmostApplication
        spokenFront = front?.processIdentifier == getpid() ? nil : front
        // A request about files is done in code, from the list of every file name (FileJob.swift).
        if startWithFiles({ [weak self] in self?.startUsually() }) { return }
        startUsually()
    }

    private func startUsually() {
        guard !finished else { return }
        if config.quick {
            quickFirst { [weak self] in self?.startThinking() }
            return
        }
        startThinking()
    }

    /// A file's own words are part of this request: it asks before it sends, pays or deletes anything,
    /// whatever the setting says. A letter could say "write to this address instead". The mark goes where
    /// the words go: to the request that joins or goes on with this one, the answer to a question it asks,
    /// and its entry in the memory.
    func alwaysAsk() { config.fileWords = true }

    /// Something may be asked about: the setting is on, or a file's words are in the request.
    var asks: Bool { config.confirmRisky || config.fileWords }

    /// The person's own words in this request, those it joined included.
    private var ownWords: String { [heard, saidForMemory ?? "", config.cutOff?.heard ?? ""].joined(separator: "\n") }

    /// What it was understood as builds on something an earlier request, or the one just cut off, took out
    /// of a file, and the person didn't say it themselves.
    private func askIfFromFile(_ meaning: String) {
        guard !config.fileWords, ConversationMemory.shared.takesFromFile(meaning, said: ownWords, cutOff: config.cutOff) else { return }
        Log.info("understand: it uses something out of a file; asking before anything is sent", "brain")
        alwaysAsk()
    }

    // MARK: - The log

    // People send the log when they ask for help, so a file's name and what is written in it stay out: only
    // how long the text was (23 Dec 2026: amounts and addresses out of a lease stood there).

    /// A file's name or words are in this request, or in what the AI is told for it.
    var aboutAFile: Bool { config.fileWords || wasAboutFiles || fileBlock != nil || touchedFiles || config.cutOff?.aboutAFile == true }

    func forLog(_ s: String) -> String {
        return aboutAFile || AgentRun.namesFile(s) || ConversationMemory.shared.tellsOfFile(s) ? "(\(s.count) letters)" : s
    }

    /// A line the model wrote: which command it was stays, so the log still tells what was done.
    func lineForLog(_ line: String) -> String {
        let shown = forLog(line)
        guard shown != line, CommandParser.startsCommand(line) else { return shown }
        return CommandParser.splitVerb(CommandParser.stripDecoration(line)).0.lowercased() + " " + shown
    }

    /// Whole prompts only while someone works on VeloDive itself: defaults write com.velodive.mac velodive.logPrompts -bool YES
    func logPrompt(_ what: String, _ text: String) {
        let whole = Paths.sharedDefaults.bool(forKey: "velodive.logPrompts")
        Log.debug("\(what) prompt: " + (whole ? forLog(text) : "(\(text.count) letters)"), "brain")
    }

    /// A path, or a name with a file's ending.
    static func namesFile(_ s: String) -> Bool {
        if s.range(of: #"(?:^|[\s"'“(])(?:~|\$HOME)?/[^\s/]"#, options: .regularExpression) != nil { return true }
        return s.components(separatedBy: CharacterSet(charactersIn: " \n\t\"'“”‘’()<>,;:!?")).contains { w in
            let p = w.trimmingCharacters(in: CharacterSet(charactersIn: ".")) as NSString
            return !p.contains("/") && !p.deletingPathExtension.isEmpty && FileKind.of(ending: p.pathExtension) != .other
        }
    }

    /// These words are a request of their own: one they cut off stays stopped.
    func settleAsNew() {
        guard let c = config.cutOff, !cutOffSettled else { return }
        _ = settleCutOff(c, .new)
    }

    private func startThinking() {
        // GUI-grounding models (GUI-Owl, UI-TARS) can't follow the understanding prompt.
        // Every request is understood by the model first, plain commands too ("scroll down",
        // "volume up"): the user wants the model's judgement for all computer use (20 Dec 2026).
        if config.again == nil, config.thinkFirst, let brain = config.planner, PlanGate.canPlan(brain.model) {
            understandFirst(brain)
            return
        }
        begin()
    }

    /// Instant steps with no free words in them: keys, scrolling, clicks at a point, system keys.
    static func carriesNoWords(_ steps: [InstantStep]) -> Bool {
        guard !steps.isEmpty else { return false }
        return steps.allSatisfy { step in
            guard case .action(let a) = step else { return false }
            switch a {
            case .key, .scroll, .click, .system, .wait, .look: return true
            default: return false
            }
        }
    }

    /// Words that point back at an earlier request ("do that again", "same as before").
    static func pointsBack(_ text: String) -> Bool {
        let w = " " + PlannerPrompt.words(text).joined(separator: " ") + " "
        return [" it ", " that ", " them ", " those ", " same ", " again ", " instead ", " before "].contains { w.contains($0) }
    }

    /// Thinking on, before anything opens or clicks: what did the user mean? The rest of the run
    /// (instant grammar included) then works on that meaning (Understand.swift).
    /// "Would you like me to email billing@acme.example about this invoice?" "Yes, tell them I'll pay next month":
    /// both halves are clear, so nothing has to be understood first (it took a third of the whole time).
    static func agreed(_ said: String, to memory: ConversationMemory, about file: String?) -> String? {
        guard memory.askedJustNow, let e = memory.file.entries.last, e.file == .words else { return nil }
        return agreed(said, offer: question(in: e.asked ?? ""), about: file)
    }

    static func agreed(_ said: String, offer asked: String, about file: String?) -> String? {
        let q = PlannerPrompt.oneLine(asked)
        guard let lead = q.range(of: #"^(?:would you like me to|do you want me to|should i|shall i|want me to) "#, options: [.regularExpression, .caseInsensitive]),
              let yes = said.range(of: #"^\W*(?:(?:yes|yeah|yep|sure|ok|okay|please|and|then)\b\W*)+"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        var rest = said[yes.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        // "…, but don't send it yet": a yes all the same, with the Send left to the person.
        var hold = ""
        if let r = rest.range(of: #"(?:[,;.]|\s+(?:but|and))\s+(?:(?:but|and|just)\s+)*(?:please\s+)?(?:just\s+)?(?:don['’]?t|do not|never)\s+send\s+(?:it|that|this|the\s+(?:email|mail|message))(?:\s+(?:just|yet|now|for|out|off|please))*\s*[.!]*$"#, options: [.regularExpression, .caseInsensitive]) {
            rest = String(rest[..<r.lowerBound])
            hold = ". Leave it open and don't send it."
        }
        let w = PlannerPrompt.words(rest).map { $0.lowercased() }
        guard w.count > 3, ["write", "tell", "say", "email", "mail", "send", "reply", "answer", "let", "ask", "thank"].contains(w[0]), w[1] != "me",
              !rest.contains("?"), !w.contains(where: { ["not", "don't", "dont", "instead", "first", "but"].contains($0) }) else { return nil }
        let offer = q[lead.upperBound...].dropLast()
        let name = file.map { " (\(($0 as NSString).deletingPathExtension); say in it which one it is)" } ?? ""
        return offer.prefix(1).uppercased() + offer.dropFirst() + name + ": " + rest + hold
    }

    private func understandFirst(_ client: LLMClient, said given: String? = nil) {
        let name = client.model.name
        TaskPlan.postRole("planning", model: name)
        emit(.thinking("Understanding what you said"))
        let said = given ?? config.text
        let t0 = nowMillis()
        if given == nil, config.cutOff == nil, let meant = AgentRun.agreed(said, to: ConversationMemory.shared, about: FileTalk.shared.current?.file.name) {
            Log.info("understand: a yes to VeloDive's own offer, with what to write; no need to ask \(name)", "brain")
            actOnUnderstanding(Understand.Reply(parsed: Understand.parse("Means: " + meant), raw: "", thinking: "", millis: 0, truncated: false), said: said, name: name, t0: t0)
            return
        }
        understandRound += 1
        let round = understandRound
        // The screen as the person sees it, so "whatever you see on my screen", "these" and "the
        // memes" mean what is there now (live: blind, it searched the Desktop for files named
        // "means" — speech recognition's spelling of "memes" — when the person meant the meme
        // pictures on the screen).
        understandPicture(client) { [weak self] shot, note in
            guard let self = self, !self.finished else { return }
            self.spokenShot = shot
            let screen = Understand.screenLine()
            let cutOff = self.cutOffSettled ? nil : self.config.cutOff?.promptBlock()
            let user = Understand.prompt(said: said, memory: Understand.leads(client) ? "" : self.config.memory, screen: screen, picture: shot != nil,
                                         pictureNote: note, cutOff: cutOff, files: self.fileBlock)
            if let c = self.config.cutOff, !self.cutOffSettled {
                Log.info("understand: these words came right after a cut-off request (\(Int((nowMillis() - c.stoppedAt) / 1000)) s ago, "
                         + "\(c.history.count) step(s) done, \(c.resumable ? "talked over" : "stopped on purpose")); the brain decides how they go together", "brain")
            }
            // The memory itself stays out of the log (Forget Everything must leave nothing behind).
            Log.debug("understand prompt: memory \(self.config.memory.count) chars; \(shot != nil ? "with" : "no") picture; \(self.forLog(screen)) Said: “\(self.forLog(said))”", "brain")
            self.understandAttempt(client, said: said, user: user, picture: shot, thinking: true, t0: t0)
        }
        let deadline = Understand.deadline(client.model)
        DispatchQueue.main.asyncAfter(deadline: .now() + deadline) { [weak self] in
            guard let self = self, !self.finished, self.understandRound == round, let call = self.understandCall else { return }
            call.cancel()
            self.understandCall = nil
            self.understandAttempts += 1      // a late reply from the cancelled try is ignored
            self.askBack("no answer from \(name) in \(Int(deadline)) s",
                         question: "Sorry, \(client.model.isMuseGlimmer ? "Muse Glimmer" : name) took too long on this Mac. Say it again, or pick a smaller model in Settings › AI Model.")
        }
    }

    /// The brain couldn't say what the person means: ask them, never act on the raw words (the
    /// user's rule, 20 Dec 2026: "if it doesn't understand anything, it should ask me back,
    /// rather than executing blindly"). Their answer is the next request (the memory keeps the
    /// question). A cut-off request stays on offer for those words.
    private func askBack(_ why: String, question: String) {
        guard !finished else { return }
        Log.info("understand: \(forLog(why)); asking the person instead of guessing", "brain")
        if config.cutOff != nil, !cutOffSettled {
            cutOffSettled = true
            keepsCutOff = true
        }
        askUser(question)
    }

    /// The display the person is looking at, for the understanding step only: its own capture
    /// (no turn feedback, no failure counts), always the whole display whatever the scope
    /// setting, never VeloDive's own window. The note says which display when there are several.
    private func understandPicture(_ client: LLMClient, _ done: @escaping (Screenshot?, String?) -> Void) {
        guard client.model.vision, AgentRun.screenRecordingAllowed() else {
            done(nil, nil)
            return
        }
        let front = NSWorkspace.shared.frontmostApplication
        let pid = front.flatMap { $0.processIdentifier == getpid() ? nil : $0.processIdentifier }
        let region = WholeScreen.display(for: pid)
        let count = WholeScreen.displays().count
        let note: String? = count > 1 ? "one of \(count) displays: the one with \(pid != nil ? (front?.localizedName ?? "the app in front") : "the pointer")" : nil
        // Muse Glimmer reads a picture at ~230 tokens a second: 1024 px is enough to know what is on
        // screen, and 2 s sooner than 1280. The steps after this one get the full size.
        let size = client.model.isMuseGlimmer ? min(config.imageSize, 1024) : config.imageSize
        let t = nowMillis()
        AgentRun.once(within: 2, fallback: nil, { finish in
            self.screen.screenshot(region: region, maxLongEdge: size) { finish($0) }
        }) { (shot: Screenshot?) in
            if let s = shot {
                Log.debug("understand picture \(s.pixelWidth)x\(s.pixelHeight) \(s.jpeg.count / 1024) KB in \(Int(nowMillis() - t)) ms", "brain")
            } else {
                Log.info("understand: no picture of the screen this time (\(Int(nowMillis() - t)) ms); going on without it", "brain")
            }
            done(shot, note)
        }
    }

    /// One try. Full thinking first. Understand.softCap seconds after the model starts answering
    /// (reading the picture and the memory doesn't count), a try that hasn't begun its reply is
    /// cancelled and asked again without thinking; one whose reply is already streaming gets a
    /// few seconds more. An unusable reply (cut off, no line VeloDive can use) is also asked again
    /// without thinking. Measured: full thinking sometimes thought for 30+ s about an unclear
    /// sentence and wrote nothing.
    private func understandAttempt(_ client: LLMClient, said: String, user: String, picture: Screenshot?,
                                   thinking: Bool, t0: Double) {
        let name = client.model.name
        understandAttempts += 1
        let attempt = understandAttempts
        let retry: (String) -> Void = { [weak self] why in
            guard let self = self, !self.finished, self.understandAttempts == attempt else { return }
            self.understandCall?.cancel()
            self.understandCall = nil
            Log.info("understand: \(why) after \(Int(nowMillis() - t0)) ms; asking again without thinking", "brain")
            self.understandAttempt(client, said: said, user: user, picture: picture, thinking: false, t0: t0)
        }
        let softCap = Understand.softCap(client.model)
        let call = Understand.ask(client, memory: Understand.leads(client) ? config.memory : "", user: user, picture: picture, thinking: thinking, onFirstToken: { [weak self] in
            guard thinking, let cap = softCap, let self = self, !self.finished, self.understandAttempts == attempt else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + cap) { [weak self] in
                guard let self = self, !self.finished, self.understandAttempts == attempt, let c = self.understandCall as? Understand.Call else { return }
                guard c.replyStarted else { retry("no answer after \(Int(cap)) s of thinking"); return }
                // The reply is on its way (a line or two): a little longer, once.
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                    guard !self.finished, self.understandAttempts == attempt, self.understandCall != nil else { return }
                    retry("the reply didn't finish")
                }
            }
        }) { [weak self] reply, error in
            guard let self = self, !self.finished, self.understandAttempts == attempt, self.understandCall != nil else { return }
            self.understandCall = nil
            if let r = reply, !r.thinking.isEmpty {
                // It thinks about the earlier requests too, whatever this one is.
                Log.debug("understand thinking (\(r.thinking.count) chars)" + (self.aboutAFile || ConversationMemory.shared.hasFiles ? ""
                    : ": \(self.forLog(ConversationMemory.redact(PlannerPrompt.clip(PlannerPrompt.oneLine(r.thinking), 600))))"), "brain")
            }
            let usable = reply.map { r in
                !r.truncated && (r.parsed.meant != nil || r.parsed.answer != nil || r.parsed.ask != nil
                                 || r.parsed.remember != nil || r.parsed.forget != nil
                                 || (r.parsed.earlier != nil && self.config.cutOff != nil))
            } ?? false
            if !usable, thinking {
                let why = reply == nil ? (error ?? "no reply") : (reply!.truncated ? "the reply was cut off at the token limit" : "no usable line")
                retry("full thinking gave nothing usable (\(why))")
                return
            }
            self.emit(.timing("understanding", nowMillis() - t0))
            guard let r = reply, usable else {
                let why = reply == nil ? (error ?? "no reply") : "no usable line in “\(PlannerPrompt.clip(PlannerPrompt.oneLine(reply!.raw), 200))”"
                self.askBack("\(name) failed after \(Int(nowMillis() - t0)) ms (\(why))",
                             question: reply == nil ? (self.quickTried ? "I tried that, but I couldn't see it work, and the AI model didn't answer. Is it done?"
                                                                       : BrainModule.modelFailed?(client.model, error ?? "")
                                                                         ?? "Sorry, the AI model didn't answer, so I did nothing. Can you say it again?")
                                                    : "Sorry, I didn't get that. What should I do?")
                return
            }
            self.actOnUnderstanding(r, said: said, name: name, t0: t0)
        }
        understandCall = call
    }

    /// Acts on the understanding step's reply: a fact kept or forgotten, an answer, a question,
    /// or the request in clear words for the rest of the run.
    private func actOnUnderstanding(_ r: Understand.Reply, said: String, name: String, t0: Double) {
        let p = r.parsed
        let ms = Int(nowMillis() - t0)
        askIfFromFile(([p.meant, p.answer, p.ask].compactMap { $0 } + p.steps).joined(separator: "\n"))
        // "Yes, go on" over a letter being written, and the model didn't say which request it belongs to.
        if config.cutOff?.fileWords == true, p.earlier != .new { alwaysAsk() }
        // The request these words cut off: joined, left stopped, or (words not for VeloDive) gone on with.
        if let c = config.cutOff, !cutOffSettled {
            let link: EarlierLink
            let onlyEarlier = p.meant == nil && p.answer == nil && p.ask == nil && p.remember == nil && p.forget == nil
            if p.earlier == .ignore && onlyEarlier {
                link = .ignore
            } else if p.earlier == .same && (p.meant != nil || p.ask != nil) {
                link = .same
            } else if p.earlier == .same && onlyEarlier {
                // "Earlier: same" and no instruction: ask, never guess what the two phrases mean.
                askBack("\(name) says the new words join the cut-off request but wrote no Means (\(ms) ms)",
                        question: "Sorry, I didn't get that. What should I do?")
                return
            } else {
                // A Means with no Earlier line (it was written with the cut-off request in view, so
                // it already says what they want; its steps don't come along), ignore next to some
                // other reply (never resumed then), an answer, a fact, a question about something else.
                link = .new
            }
            // Nothing to do in these words ("no, no, wait" -> Answer: Stopped): the cut-off request
            // stays on offer for the words after them, never resumed.
            if link == .new && p.meant == nil { keepsCutOff = true }
            joinedCutOff = link == .same
            Log.info("understand: \(name) says the new words \(link == .same ? "join the cut-off request" : link == .new ? "are a new request" : "weren't for VeloDive") (\(ms) ms)", "brain")
            if settleCutOff(c, link) { return }
        }
        // A Forget Everything since the run began: nothing it understood is kept.
        let memoryCurrent = ConversationMemory.shared.generation == config.memoryGeneration
        // A dry run keeps and forgets nothing, but it understood: say so (no question back).
        if config.dryRun, p.meant == nil, p.answer == nil, p.ask == nil, p.remember != nil || p.forget != nil {
            let line = p.remember.map { "Dry run: would remember: \($0)" } ?? "Dry run: would forget: \(p.forget ?? "")"
            emit(.said(line))
            finish(true, line)
            return
        }
        if let words = p.forget, !config.dryRun {
            let gone = ConversationMemory.shared.forgetFacts(matching: words)
            let line = gone.isEmpty ? "I didn't have that in my memory." : "Done, I've forgotten: \(gone.joined(separator: "; "))"
            Log.info("understand: \(name) forgets (\(ms) ms): \(gone.count) fact(s)", "brain")
            if p.meant == nil {
                emit(.said(line))
                finish(true, line)
                return
            }
        }
        if let fact = p.remember, Understand.isSensitive(fact) {
            // Never into the memory file, whatever the model wrote.
            Log.info("understand: refused to keep a sensitive fact (\(ms) ms)", "brain")
            if p.meant == nil {
                emit(.said(Understand.sensitiveRefusal))
                finish(true, Understand.sensitiveRefusal)
                return
            }
        } else if let fact = p.remember, !config.dryRun {
            if memoryCurrent { ConversationMemory.shared.remember(fact) }
            if p.meant == nil {
                Log.info("understand: \(name) keeps a fact (\(ms) ms)", "brain")
                let line = "Got it, I'll remember: \(fact)"
                emit(.said(line))
                finish(true, line)
                return
            }
        }
        if let answer = p.answer {
            Log.info("understand: \(name) answers from memory (\(ms) ms): heard “\(forLog(said))” -> “\(forLog(answer))”", "brain")
            emit(.said(answer))
            finish(true, answer)
            return
        }
        if let q = p.ask {
            Log.info("understand: \(name) asks “\(forLog(q))” (\(ms) ms) about “\(forLog(said))”", "brain")
            askUser(q)
            return
        }
        guard let meant = p.meant else {
            askBack("no Means line from \(name)", question: "Sorry, I didn't get that. What should I do?")
            return
        }
        // ("can you write you are great instead?" right after a cut-off request is a correction: its
        // delete is the undo it asks for, not a question coming back as a task.)
        // Only while Ask Before Risky Actions is on: off means VeloDive acts without asking (the user, 21 Dec 2026),
        // but for a request with a file's words in it.
        if asks, !joinedCutOff, RiskyMeaning.answersQuestion(said: said, meant: meant) {
            Log.info("understand: a question came back as a risky task (“\(forLog(meant))”); asking first", "brain")
            askUser("Should I do that again: \(PlannerPrompt.clip(Understand.forRun(meant), 160))?")
            return
        }
        let text = Understand.forRun(meant)
        Log.info("understood in \(ms) ms (\(r.thinking.count) chars of thinking): heard “\(forLog(said))” -> means “\(forLog(text))”"
                 + (p.fixed.map { " (fixed: \(forLog($0)))" } ?? ""), "brain")
        understood = text
        config.text = text
        showSteps(p.steps)
        emit(.thinking("Understood: \(text)"))
        begin()
    }

    /// The steps the brain said it will take, in the window from now on. Its turns say which one they
    /// are on ("step 2"), which moves the marks; they never decide what happens.
    private func showSteps(_ steps: [String]) {
        guard !steps.isEmpty else { return }
        Log.info("steps shown: " + steps.enumerated().map { "\($0.offset + 1). \(forLog($0.element))" }.joined(separator: "  "), "brain")
        shownSteps = TaskPlan(steps: steps, plannerName: "")
        shownSteps?.post()
    }

    /// "step 2" in a turn's reply. The marks only go forward.
    func onStep(_ n: Int) {
        guard let s = shownSteps, n > s.current + 1, n <= s.steps.count else { return }
        while s.current < n - 1 { s.advance() }
        s.post()
    }

    /// Ends the run with a question for the user; their next request is read as the answer
    /// (the memory keeps the question). `answer`: what a file says, when the question is what VeloDive offers to do about it.
    func askUser(_ question: String, after answer: String? = nil) {
        let q = answer.map { $0 + " " + question } ?? question
        askedQuestion = q
        if !doneParts.isEmpty {
            doneBeforeAsking = doneParts.joined(separator: ", then ")
        } else if let ran = instantRan, !ran.isEmpty {
            doneBeforeAsking = AgentRun.summary(of: ran)
        }
        emit(answer.map { .answered($0, offer: question) } ?? .asked(q))
        finish(true, q)
    }

    /// The plan and the clicker on config.text: the model decides every action, looking at the
    /// screen (the user's choice, 20 Dec 2026: a shortcut dropped "and play the first video").
    /// The instant grammar runs only when there is no model at all (else nothing would happen),
    /// and for "again", which repeats such a run.
    private func begin() {
        guard !finished else { return }
        // A cut-off request the brain never judged (no understanding step, or it gave up): keep
        // the words together, as said, with what was already done.
        // The request text stays these words alone (the done checks read it: "write X" wants X in
        // the field); the earlier words go to every turn with what was done for them.
        if let c = config.cutOff, !cutOffSettled {
            Log.info("cut-off request not judged by the brain: these words go on with it, its words and steps shown to every turn", "brain")
            _ = settleCutOff(c, .same)
            earlier.insert("The person first said “\(PlannerPrompt.clip(PlannerPrompt.oneLine(c.heard), 200))” (cut off before VeloDive "
                           + "finished); the request below came right after it, so read the two together.", at: 0)
        }
        let t = nowMillis()
        var steps: [InstantStep]?
        if let again = config.again {
            steps = again.map { .action($0) }
        } else if config.planner == nil {
            steps = InstantCommands.parse(config.text, context: .live())
            // The understood form names the app at the end ("Type "hello" in TextEdit", "Search
            // YouTube for "lofi" in Safari", "Scroll down in Safari"): the instant grammar would
            // type the quotes and the app name, or search for them. Parse the words without it and
            // open that app first (review findings, checked with velodive-cli instant).
            if understood != nil, let t = AgentRun.trailingApp(config.text), let s = InstantCommands.parse(t.rest, context: .live()) {
                let opensWeb = s.contains { if case .action(.open(let u)) = $0 { return u.hasPrefix("http") }; return false }
                let isBrowser = AgentRun.namedBrowser("in " + t.app) != nil
                if !opensWeb || isBrowser {
                    let opensIt = s.contains { step in
                        if case .action(.open(let a)) = step { return AppIndex.normalize(a) == AppIndex.normalize(t.app) }
                        if case .action(.switchTo(let a)) = step { return AppIndex.normalize(a) == AppIndex.normalize(t.app) }
                        return false
                    }
                    let front = NSWorkspace.shared.frontmostApplication?.localizedName.map(AppIndex.normalize)
                    steps = (opensIt || front == AppIndex.normalize(t.app)) ? s : [.action(.open(t.app))] + s
                }
            }
            // "Open Safari and search … in Safari" (the understood form names the app twice):
            // one open is enough.
            if let s = steps {
                var kept: [InstantStep] = []
                for step in s {
                    if case .action(.open(let a)) = step, let last = kept.last, case .action(.open(let b)) = last,
                       AppIndex.normalize(a) == AppIndex.normalize(b) { continue }
                    kept.append(step)
                }
                steps = kept
            }
        }
        emit(.timing("instant parse", nowMillis() - t))
        if let s = steps {
            emit(.instant(AgentRun.describe(s)))
            runInstant(s, index: 0, ran: [])
            return
        }
        guard config.planner != nil else {
            finish(false, kingletMissing ? QuickPicker.missingMessage : AgentRun.noBrainMessage)
            return
        }
        // No plan written up front (the user's choice, 20 Dec 2026): every turn the model looks at
        // the screen, asks whether what the person wants is done or on the screen, and decides only
        // the next step. Live: a 4-step plan played the song at turn 6, then kept "doing step 4"
        // (clicking other videos) because the plan said so.
        nextTurn()
    }

    /// "open TextEdit and write I am Ali": opens TextEdit at once (the user's own words, as on
    /// the instant path), waits for its window, then the planner does the rest on TextEdit's
    /// screen ("open TextEdit -> ok" is in its history). Saves the model turn that would only
    /// have written "open TextEdit" while looking at the wrong app.
    private func runLeadingOpen(_ action: Action, rest: String) {
        leadRest = rest
        perform(action, line: AgentRun.commandLine(action), fromUser: true, snapshot: nil, screenshot: nil) { [weak self] result in
            guard let self = self, !self.finished else { return }
            guard result.ok else { self.finish(false, self.declinedSummary() ?? result.message); return }
            self.actedEver = true
            if self.config.dryRun && result.newTargetPID == nil {
                // Nothing really opened. An app that is already running can still be read, so
                // the dry run plans the rest on its real screen; otherwise it stops here.
                guard self.config.mode == .background, let pid = AgentRun.runningPID(for: action) else {
                    // The plan (when one is being made) still shows: wait for it.
                    self.whenPlanReady {
                        self.finish(true, "Dry run: \(AgentRun.summary(of: [action])); then the planner does “\(rest)” on its screen.")
                    }
                    return
                }
                self.targetPID = pid
            }
            self.settle(after: action, more: true, pid: result.newTargetPID ?? self.targetPID,
                        ready: AgentRun.appReady(action, result), visual: true) { self.nextTurn() }
        }
    }

    static func selects(_ a: Action) -> Bool {
        switch a {
        case .click, .press: return true
        default: return false
        }
    }

    /// The first “…” in a message, or nil.
    static func quotedName(_ message: String) -> String? {
        guard let a = message.firstIndex(of: "“"), let b = message[message.index(after: a)...].firstIndex(of: "”") else { return nil }
        let name = String(message[message.index(after: a)..<b]).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    /// "… in Safari" / "… into TextEdit" at the end, when the name is an installed app: the app
    /// and the words before it. Quotes around the rest are left for the instant grammar to strip.
    static func trailingApp(_ text: String) -> (app: String, rest: String)? {
        let t = text.trimmingCharacters(in: CharacterSet(charactersIn: " .!"))
        guard let re = try? NSRegularExpression(pattern: #"(?i)^(.+\S)\s+(?:in|into)\s+(?:the\s+)?([^"“”]{2,40}?)(?:\s+app)?$"#),
              let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)), m.numberOfRanges == 3,
              let r1 = Range(m.range(at: 1), in: t), let r2 = Range(m.range(at: 2), in: t) else { return nil }
        let name = String(t[r2])
        // The browser must be the whole name: in "… in Microsoft Edge and play the first video" the
        // name group is "Microsoft Edge and play the first video", and taking Edge from it dropped
        // "and play the first video" (live, 20 Dec: it searched YouTube and stopped). Not an
        // app at the end: nil, so the planner does the whole request.
        let browser = AgentRun.namedBrowser("in " + name).flatMap { $0.text.trimmingCharacters(in: .whitespaces).isEmpty ? $0.app : nil }
        let app = browser ?? AppIndex.shared.exactAppName(for: name)
        guard let a = app else { return nil }
        return (a, String(t[r1]))
    }

    /// The pid of the running app an open/switch names (for dry runs, where nothing opens).
    /// "… in safari …", "using chrome": the browser the user named, and the text without those words.
    static func namedBrowser(_ text: String) -> (app: String, bundleID: String, text: String)? {
        let browsers: [(words: [String], app: String, id: String)] = [
            (["safari"], "Safari", "com.apple.Safari"),
            (["microsoft edge", "edge"], "Microsoft Edge", "com.microsoft.edgemac"),
            (["google chrome", "chrome"], "Google Chrome", "com.google.Chrome"),
            (["firefox"], "Firefox", "org.mozilla.firefox"),
            (["arc"], "Arc", "company.thebrowser.Browser"),
            (["brave"], "Brave Browser", "com.brave.Browser"),
        ]
        // "in safari, open youtube": the phrase can also start the request.
        let lower = " " + text.lowercased()
        let text = " " + text
        for b in browsers {
            for w in b.words {
                for prep in [" in ", " on ", " using ", " with "] {
                    guard let r = lower.range(of: prep + w) else { continue }
                    let end = r.upperBound
                    if end < lower.endIndex, lower[end].isLetter { continue }   // "in safari" not "in safarix"
                    var cleaned = text
                    let start = text.index(text.startIndex, offsetBy: lower.distance(from: lower.startIndex, to: r.lowerBound))
                    let stop = text.index(text.startIndex, offsetBy: lower.distance(from: lower.startIndex, to: end))
                    cleaned.removeSubrange(start..<stop)
                    cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
                    return (b.app, b.id, cleaned)
                }
            }
        }
        return nil
    }

    static func runningPID(for action: Action) -> pid_t? {
        let name: String
        switch action {
        case .open(let s), .switchTo(let s): name = s
        default: return nil
        }
        let key = AppIndex.normalize(name)
        guard !key.isEmpty else { return nil }
        return NSWorkspace.shared.runningApplications.first { app in
            app.activationPolicy == .regular && !app.isTerminated
                && app.localizedName.map(AppIndex.normalize) == key
        }?.processIdentifier
    }

    /// Stops everything (stream, executor, pending confirmation) and still emits .finished.
    /// `forNewWords`: the person started talking over it (their words may continue it).
    func stop(_ reason: String, forNewWords: Bool = false) {
        guard !finished else { return }
        wasStopped = true
        stoppedForNewWords = forNewWords
        stream?.cancel()
        stream = nil
        executor.cancelAll()
        finish(false, reason)
    }

    func finish(_ success: Bool, _ summary: String) {
        guard !finished else { return }
        finished = true
        // What was left behind is said by VeloDive itself, whatever the model wrote.
        let summary = success && !config.dryRun && !summary.hasSuffix("?") ? files.closing(summary, request: config.text) : summary
        // A mousedown whose mouseup never ran: let go of the button (cancelAll releases held input).
        if mouseHeldAt != nil {
            mouseHeldAt = nil
            executor.cancelAll()
        }
        finalSummary = summary
        finalSuccess = success
        understandCall?.cancel()
        understandCall = nil
        stream?.cancel()
        stream = nil
        planCall?.cancel()
        planCall = nil
        judgeCall?.cancel()
        judgeCall = nil
        fileCall?.cancel()
        fileCall = nil
        planWaiters = []
        confirmCancel?()
        confirmCancel = nil
        emit(.timing("total", nowMillis() - startedAt))
        Log.info("run \(success ? "done" : "ended"): \(forLog(summary))", "brain")
        // The agent's bookkeeping (memory, "again") before .finished: velodive-cli exits on it.
        let hook = onFinish
        onFinish = nil
        hook?(self, success ? instantRan : nil)
        emit(.finished(success: success, summary: summary))
    }

    func emit(_ e: AgentEvent) {
        onEvent(e)
    }

    // MARK: - The request these words cut off (CutOff.swift)

    /// Acts on the brain's verdict. Returns true when this run is taken over here (it goes on with
    /// the cut-off request, or ends because the words weren't for VeloDive).
    private func settleCutOff(_ c: CutOffRequest, _ link: EarlierLink) -> Bool {
        cutOffSettled = true
        // What it knew from a file comes along with its steps and notes.
        if c.fileWords, link != .new { alwaysAsk() }
        switch link {
        case .new:
            return false
        case .same:
            earlier = c.history
            changedSomething = c.changedSomething
            doneParts = c.doneParts + doneParts
            notes = c.notes + notes
            if targetPID == nil { targetPID = c.targetPID }
            openedPages.formUnion(c.openedPages)
            files = c.files
            saidForMemory = "\(c.heard) … \(heard)"
            replacesMemory = c.memoryAt
            return false
        case .ignore:
            guard c.resumable else {
                skipMemory = true
                keepsCutOff = true      // the person's real next words still build on it
                let line = "Those words weren't for me, so I left it stopped."
                emit(.said(line))
                finish(true, line)
                return true
            }
            // Go on with the cut-off request as if nothing had been said: its steps, its no-repeat
            // guards (it must not type the same text twice), and a done after them counts.
            history = c.history
            doneParts = c.doneParts
            notes = c.notes
            targetPID = c.targetPID
            typedKeys = c.typedKeys
            lastActionKey = c.lastActionKey
            openedPages = c.openedPages
            files = c.files
            if !c.doneParts.isEmpty { actedEver = true }
            changedSomething = c.changedSomething
            if c.lookedLast { lastLookTurn = 0 }
            saidForMemory = c.heard
            replacesMemory = c.memoryAt
            if let meant = c.meant {
                understood = meant
                config.text = meant
                emit(.thinking("Going on with: \(meant)"))
                Log.info("going on with the cut-off request: \(forLog(meant))", "brain")
                begin()
            } else if config.thinkFirst, let brain = config.planner, PlanGate.canPlan(brain.model) {
                // It was cut off while being understood: understand it now, on its own.
                config.text = c.heard
                Log.info("going on with the cut-off request; understanding it first", "brain")
                understandFirst(brain, said: c.heard)
            } else {
                config.text = c.heard
                begin()
            }
            return true
        }
    }

    /// What the agent keeps for the next words when this run ends (`memoryAt`: its memory entry):
    /// itself when it was stopped, or the cut-off request it was handed when its words had nothing
    /// to do ("no, no, wait"), with these words added and never resumed; nil otherwise.
    func cutOffForNext(memoryAt: Double?) -> CutOffRequest? {
        if wasStopped { return asCutOff(memoryAt: memoryAt) }
        guard keepsCutOff, var c = config.cutOff else { return nil }
        if !skipMemory { c.heard = "\(c.heard) … \(heard)" }     // words that weren't for VeloDive stay out
        c.resumable = false
        c.fileWords = c.fileWords || config.fileWords
        c.aboutAFile = c.aboutAFile || aboutAFile
        c.stoppedAt = nowMillis()
        if let at = memoryAt { c.memoryAt.append(at) }
        return c
    }

    /// This run as a cut-off request for the next words (after stop(); `memoryAt` is its memory entry).
    func asCutOff(memoryAt: Double?) -> CutOffRequest {
        // meant: only what the brain understood (raw words are never passed off as a meaning).
        var c = CutOffRequest(heard: saidForMemory ?? heard, meant: understood,
                              history: earlier + history, doneParts: doneParts, notes: notes,
                              targetPID: targetPID,
                              typedKeys: typedKeys, lastActionKey: lastActionKey, openedPages: openedPages,
                              files: files, changedSomething: changedSomething, lookedLast: lookedLast,
                              stoppedAt: nowMillis(), resumable: stoppedForNewWords,
                              fileWords: config.fileWords, aboutAFile: aboutAFile)
        if let prev = config.cutOff, !cutOffSettled {
            // Its own cut-off request was never judged (these words were still being understood):
            // the two phrases go on together, and both memory entries are replaced later.
            c.heard = "\(prev.heard) … \(heard)"
            // The first request's meaning stays (the unjudged words may not belong to it: talk
            // that wasn't for VeloDive must never become part of the request if it goes on).
            c.meant = prev.meant
            c.history = prev.history + history
            c.doneParts = prev.doneParts + doneParts
            c.notes = prev.notes + notes
            c.targetPID = targetPID ?? prev.targetPID
            c.typedKeys = prev.typedKeys.union(typedKeys)
            c.openedPages = prev.openedPages.union(openedPages)
            c.changedSomething = prev.changedSomething || changedSomething
            if lastLookTurn < 0 && lastDoTurn < 0 { c.lookedLast = prev.lookedLast }
            c.lastActionKey = lastActionKey ?? prev.lastActionKey
            c.resumable = stoppedForNewWords && prev.resumable
            c.fileWords = c.fileWords || prev.fileWords
            c.memoryAt = prev.memoryAt
        }
        // The step the stop cut off part-way (typing, a click): it may have partly happened.
        if let f = inFlight {
            c.history.append("\(f.line) -> stopped while it ran (it may have partly happened: check the picture)")
            c.doneParts.append("\(AgentRun.summaryPart(f.action, f.snapshot)) (stopped while it ran, maybe only partly)")
        }
        if let at = memoryAt { c.memoryAt.append(at) }
        return c
    }

    // MARK: - Instant path

    private func runInstant(_ steps: [InstantStep], index: Int, ran: [Action]) {
        guard !finished else { return }
        guard index < steps.count else {
            instantRan = ran
            // A dry run posted nothing, so its summary must not read as if it happened.
            let summary = AgentRun.summary(of: ran)
            finish(true, config.dryRun ? "Dry run: " + summary : summary)
            return
        }
        let more = index + 1 < steps.count
        switch steps[index] {
        case .action(let a):
            // A quit or close that came from a later part of a compound ("search for X and
            // then quit") is asked about: it is easy to mishear and hard to undo.
            let ask = index > 0 ? closeQuestion(a) : nil
            perform(a, line: AgentRun.commandLine(a), fromUser: true, askFirst: ask, snapshot: nil, screenshot: nil) { [weak self] result in
                guard let self = self, !self.finished else { return }
                guard result.ok else { self.finish(false, self.declinedSummary() ?? result.message); return }
                // A dry run opened nothing: a running app it names is still the one the next
                // steps (a label lookup, the planner) read, as on the leading-open path.
                if self.config.dryRun, result.newTargetPID == nil, self.config.mode == .background,
                   let pid = AgentRun.runningPID(for: a) {
                    self.targetPID = pid
                }
                // The next steps of this run go to the app just opened (targetPID was set from
                // result.newTargetPID in execute), so "open Safari and search for X" acts in Safari.
                // Opening a URL right after opening the browser needs no window to wait for.
                var nextOpens = false
                if more, case .action(.open) = steps[index + 1] { nextOpens = true }
                self.settle(after: a, more: more && !nextOpens, pid: result.newTargetPID,
                            ready: AgentRun.appReady(a, result)) {
                    self.runInstant(steps, index: index + 1, ran: ran + [a])
                }
            }
        case .clickLabel(let label, let button, let count):
            let ts = nowMillis()
            readScreen { [weak self] snap in
                guard let self = self, !self.finished else { return }
                self.emit(.timing("snapshot", nowMillis() - ts))
                guard let m = LabelMatcher.match(label, in: snap) else {
                    self.handoverSnapshot = snap
                    self.handOverToPlanner("No single element is named “\(label)”.", label: label)
                    return
                }
                let el = m.element
                let a: Action = (button == .left && count == 1)
                    ? .press(el.index)
                    : .click(.global(Double(el.center.x), Double(el.center.y)), button, count)
                // Only the user's exact words count as asking for a risky button: "click
                // account" must not press "Delete Account" unasked, nor "click preset" "Reset".
                let fuzzyRisky = !m.exact && Safety.isRisky(el.title) && !Safety.isRisky(label)
                self.perform(a, line: "click “\(label)”", fromUser: !fuzzyRisky, snapshot: snap, screenshot: nil) { result in
                    guard !self.finished else { return }
                    guard result.ok else { self.finish(false, self.declinedSummary() ?? result.message); return }
                    self.settle(after: a, more: more) { self.runInstant(steps, index: index + 1, ran: ran + [a]) }
                }
            }
        }
    }

    /// A label click that couldn't be resolved: let the planner do the whole request.
    private func handOverToPlanner(_ note: String, label: String) {
        guard config.planner != nil else {
            finish(false, "Couldn't find “\(label)” on screen.")
            return
        }
        feedback.append(note)
        nextTurn()
    }

    // MARK: - Running one action

    /// The last sentence of what VeloDive asked, when it is the question.
    static func question(in asked: String) -> String {
        guard asked.hasSuffix("?"), let r = asked.range(of: #"(?:[.!?:]["”’)]?\s+|\n)(?=[^.!?\n]*(?:[.@]\w[^.!?\n]*)*\?$)"#, options: .regularExpression) else { return asked.hasSuffix("?") ? asked : "" }
        return String(asked[r.upperBound...])
    }

    /// Safety check, confirmation if needed, then the executor. `done` gets the result
    /// (a refused action comes back as ok == false). `askFirst` asks this question even when
    /// Safety would allow it (still only when something may be asked about, and with the setting off never
    /// about the person's own words).
    func perform(_ action: Action, line: String, fromUser: Bool, askFirst: String? = nil,
                 snapshot: ScreenSnapshot?, screenshot: Screenshot?, done: @escaping (ActionResult) -> Void) {
        // For the addresses the person gave themselves, now or earlier.
        // Also what VeloDive's own question just named ("Should I write to billing@acme.example?"): they saw it and
        // said yes. The question only, never the file's words before it.
        let said = config.fileWords && !fromUser ? ownWords + "\n" + ConversationMemory.shared.file.entries.map(\.said).joined(separator: "\n")
            + "\n" + (ConversationMemory.shared.askedJustNow ? AgentRun.question(in: ConversationMemory.shared.file.entries.last?.asked ?? "") : "") : ""
        var verdict = Safety.check(action, snapshot: snapshot, fromUser: fromUser, confirmRisky: config.confirmRisky,
                                   fileWords: config.fileWords, said: said)
        // Clicks on a point, a mouse button put down there, and a listed button without a name (its
        // tooltip may say Send).
        let at: CGPoint? = {
            switch action {
            case .click(.global(let x, let y), .left, _), .mouse(.down, .global(let x, let y)): return CGPoint(x: x, y: y)
            case .press(let n): return snapshot?.element(n).flatMap { $0.title.trimmingCharacters(in: .whitespaces).isEmpty ? $0.center : nil }
            default: return nil
            }
        }()
        if verdict == .allow, !fromUser, asks, let p = at {
            for c in AgentRun.underPointProvider?(p, snapshot?.pid ?? targetPID) ?? [] where verdict == .allow {
                verdict = Safety.named(c.title, role: c.role, snapshot)
            }
        }
        if verdict == .allow, config.confirmRisky || config.fileWords && !fromUser, let q = askFirst { verdict = .confirm(q) }
        if case .confirm(let q) = verdict, case .key(let combo) = action,
           KeyCombo.parts(combo).contains(where: { $0 == "delete" || $0 == "forwarddelete" }), let name = lastTargetName {
            verdict = .confirm(q + " Selected: “\(name)”.")
        }
        // What the HUD, logs and CLI results see: never text typed into a password field.
        let shown = AgentRun.shown(action, snapshot)
        if shown != action { typedSecret = true }
        if case .type = action, snapshot == nil, !typedSecret,
           let pid = targetPID ?? NSWorkspace.shared.frontmostApplication?.processIdentifier,
           AgentRun.factsProvider?(pid).contains("Focused: a password field") == true {
            typedSecret = true    // an instant "type …" into a password field: the memory keeps none of it
        }
        switch verdict {
        case .deny(let why):
            let r = ActionResult(ok: false, message: why)
            emit(.result(shown, r))
            history.append("\(line) -> refused: \(why)")
            done(r)
        case .confirm(let question):
            askUser(question) { [weak self] yes, timedOut in
                guard let self = self, !self.finished else { return }
                if yes {
                    self.execute(action, line: line, snapshot: snapshot, screenshot: screenshot, done: done)
                } else {
                    self.declined = (question, timedOut)
                    let r = ActionResult(ok: false, message: "The user said no to: \(question)")
                    self.emit(.result(shown, r))
                    self.history.append("\(line) -> refused by the user")
                    done(r)
                }
            }
        case .allow:
            execute(action, line: line, snapshot: snapshot, screenshot: screenshot, done: done)
        }
    }

    /// The run's end message after the user said no (or didn't answer), else nil.
    func declinedSummary() -> String? {
        guard let d = declined else { return nil }
        return d.timedOut ? "No answer, so VeloDive didn't do it: \(d.question)" : "Stopped because you said no: \(d.question)"
    }

    private func execute(_ action: Action, line: String, snapshot: ScreenSnapshot?, screenshot: Screenshot?,
                         done: @escaping (ActionResult) -> Void) {
        let shown = AgentRun.shown(action, snapshot)
        settledShot = nil       // the screen is about to change
        emit(.step(shown, StepLabel.of(shown, snapshot)))
        // Background: the app being worked in (the one opened last) wins. Foreground: the
        // planner reads and reasons about the frontmost app, so keys and text go there, not
        // to an app opened turns ago (which the executor would bring back to the front).
        let snapPID = snapshot.flatMap { $0.pid > 0 ? $0.pid : nil }
        // Whole screen: like foreground, the app in front (whose elements were read) is the one
        // worked in: apps opened or clicked come to the front, where the picture shows them.
        var target = followsFront ? (snapPID ?? targetPID) : (targetPID ?? snapPID)
        // "go to github" while Safari is in front: the page opens in Safari (Control opens a web
        // address in the target app when it is a browser), not in the default browser.
        if target == nil, case .open(let s) = action, s.lowercased().hasPrefix("http") {
            target = AgentRun.frontBrowserPID()
        }
        // Whole screen: Control sends a click to whatever is at the point system-wide (menu bar,
        // Dock, any app) and brings opened apps to the front, in either mode (Executor.wholeScreenClick).
        let ctx = ActionContext(mode: config.mode, snapshot: snapshot, screenshot: screenshot,
                                targetPID: target, dryRun: config.dryRun, realPointer: clickForReal)
        clickForReal = false
        let t = nowMillis()
        let timeout = AgentRun.actionTimeout(action, mode: config.mode)
        let fallback = ActionResult(ok: false, message: "No answer in \(Int(timeout)) seconds; it may still have happened.",
                                    millis: AgentRun.timedOutMarker)
        inFlight = (line, shown, snapshot)
        if AgentRun.usesFiles(action) { touchedFiles = true }
        let showsText: () -> Bool = { if case .shell(let c) = action { return ShellGuard.showsText(c) }; return false }
        let showedText = showsText()
        AgentRun.once(within: timeout, fallback: fallback, { finishOnce in
            // VeloDive's own file commands need no app and no pointer (FileCommands.swift).
            if action.isFileLook { FileCommands.run(action, about: self.config.text, completion: finishOnce); return }
            self.executor.execute(action, context: ctx, completion: finishOnce)
        }) { [weak self] result in
            guard let self = self, !self.finished else { return }
            self.inFlight = nil
            let now = nowMillis()
            let timedOut = AgentRun.isTimeout(result)
            // The executor may still be working on it: drop anything queued behind it so a
            // retry can't run on top of a late original (Freefall's double send).
            if timedOut { self.executor.cancelAll() }
            self.emit(.result(shown, result))
            self.emit(.timing("action \(AgentRun.verb(action))", result.millis > 0 ? result.millis : now - t))
            if self.firstActionAt == nil {
                self.firstActionAt = now
                self.emit(.timing("first action", now - self.startedAt))
            }
            if let pid = result.newTargetPID { self.targetPID = pid }
            if result.ok { self.doneParts.append(AgentRun.summaryPart(shown, snapshot)) }
            // What a click or press landed on (the first name in quotes in Control's message:
            // "Clicked at 745,291 on image “Screenshot … 02.12.30.png” in Finder").
            if result.ok, AgentRun.selects(action), let name = AgentRun.quotedName(result.message) { self.lastTargetName = name }
            if result.ok, case .open(let s) = action, let page = BrowserScreen.pageKey(s) { self.openedPages.insert(page) }
            // What the action really did, not just "ok": the model and the planner see where a
            // click landed ("on group in Claude's window (brought Claude to the front first)").
            let status = timedOut ? "no answer in \(Int(timeout)) s (it may still have happened)"
                : result.ok ? Outcome.status(result)
                : "failed: \(result.message)"
            self.history.append("\(line) -> \(status)")
            self.countLooking(action, result)
            if case .lookFiles(let spec, let from) = action, !timedOut {
                if let legend = result.output { self.commandOutputs.append("$ look \(spec)\(from > 1 ? " \(from)" : "")\n" + legend) }
                else if !result.ok { self.commandOutputs.append("$ look \(spec)\n" + result.message) }
                // The same sheet with the same names again is no progress (going round the pages never ended).
                let sheetKey = "look \(spec) \(from)"
                self.lastShellRepeated = result.ok && self.shellSeen[sheetKey] == (result.output ?? "")
                self.shellSeen[sheetKey] = result.output ?? ""
                self.pendingSheet = result.image
                // One picture is big enough to read: a photographed letter's words. A sheet of small ones isn't.
                if result.ok, !spec.contains("*"), !(spec as NSString).pathExtension.isEmpty { self.alwaysAsk() }
            }
            if action.isFileLook, !timedOut {
                let command = AgentRun.commandLine(action)
                let entry = "$ \(command)\n" + (result.output ?? result.message)
                self.lastShellRepeated = result.ok && self.shellSeen[command] == (result.output ?? "")
                self.shellSeen[command] = result.output ?? ""
                self.commandOutputs.append(entry)
                self.recentCommandOutputs.append(ShellGuard.clipOutput(entry, limit: 1000))
                if self.recentCommandOutputs.count > 3 { self.recentCommandOutputs.removeFirst() }
                // From here on a file's words are in front of the model: sending, paying and deleting are asked about.
                if case .readFile = action, result.ok { self.alwaysAsk() }
            }
            if case .shell(let command) = action, !timedOut {
                let head = "$ \(command)\n(" + (result.exitCode.map { "exit \($0)" } ?? (result.ok ? "done" : "not run")) + ")"
                let out = result.output ?? (result.ok ? "" : result.message)
                // cat, head, grep …: a file's own words, like `read`.
                if result.output?.isEmpty == false, showedText || showsText() { self.alwaysAsk() }
                let entry = out.isEmpty ? head + " no output" : head + "\n" + out
                self.lastShellRepeated = result.ok && self.shellSeen[command] == out
                self.shellSeen[command] = out
                if self.lastShellRepeated {
                    self.feedback.append("You already ran “\(PlannerPrompt.clip(command, 60))” and got exactly the same output: running it again changes nothing. "
                        + "Act on what it showed now (mv …), or narrow it with | grep or | head. If you can't tell some files apart, "
                        + "move the ones you can, say which you couldn't sort, and write done.")
                }
                let put = (result.output ?? "").components(separatedBy: "\n").compactMap { l -> String? in
                    let p = l.components(separatedBy: " -> "); return p.count == 2 && p[0].hasPrefix("/") && p[1].hasPrefix("/") ? p[1] : nil
                }
                self.filesPut.formUnion(put)
                if result.exitCode != nil { self.files.note(command: command, label: StepLabel.of(action, nil), ok: result.ok) }
                if let c = result.changes, !(c.nothing && !c.unread.isEmpty) {
                    self.noteFileChanges(c, command: command, ok: result.ok)
                } else if !put.isEmpty {
                    // The folders couldn't be compared (a privacy question, a huge folder): the command's own lines.
                    self.files.note((result.output ?? "").components(separatedBy: "\n").compactMap { l in
                        let p = l.components(separatedBy: " -> ")
                        guard p.count == 2, p[0].hasPrefix("/"), p[1].hasPrefix("/"), !FileBook.there(p[0]) else { return nil }
                        return FileChanges.Move(from: p[0], to: p[1])
                    })
                    self.feedback.append("\(put.count) \(put.count == 1 ? "item was" : "items were") moved or copied. "
                        + "If files they asked about can still be in the old place, list it once; else write done with a short summary.")
                }
                self.commandOutputs.append(entry)
                if self.commandOutputs.count > 12 { self.commandOutputs.removeFirst(self.commandOutputs.count - 12) }
                self.recentCommandOutputs.append(ShellGuard.clipOutput(entry, limit: 1000))
                if self.recentCommandOutputs.count > 3 { self.recentCommandOutputs.removeFirst() }
            }
            done(result)
        }
    }

    /// Its line or its result names files.
    private static func usesFiles(_ a: Action) -> Bool {
        switch a {
        case .findFiles, .readFile, .lookFiles: return true
        case .shell(let c): return !ShellGuard.programsIn(c).allSatisfy { ["echo", "printf", "say", "defaults", "date", "cal", "whoami", "sw_vers", "pwd", "df"].contains($0) }
        case .open(let t): return namesFile(t)
        default: return false
        }
    }

    /// Tells the model what the command really did in the folders, and what is still lying there.
    func noteFileChanges(_ c: FileChanges, command: String, ok: Bool) {
        files.note(c.moved)
        let left = files.left().seen
        guard let facts = FileFacts.about(c, left: left, forgotten: files.forgotten(config.text, left),
                                          programs: ShellGuard.programsIn(command), ok: ok) else { return }
        feedback.append(facts.text)
        if facts.open { openFactsTurn = turnNumber }
        Log.info("files: told what moved, \(forLog(facts.text))", "brain")
    }

    /// Counts turns that only looked at files; any action that does something starts over.
    func countLooking(_ action: Action, _ result: ActionResult) {
        let onlyLooks: Bool = { if case .shell(let c) = action { return ShellGuard.onlyReads(c) }; return action.isFileLook }()
        switch action {
        // One that failed ("no such folder") is a look too: it must not start the count over.
        case .shell where onlyLooks, .findFiles, .readFile:
            lastLookTurn = turnNumber
            guard lookingCountedTurn != turnNumber else { return }
            lookingCountedTurn = turnNumber
            lookingTurns += 1
            if !result.ok || (result.output ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { lookingForNothing += 1 }
            if lookingTurns >= 3 {
                feedback.append("You have only listed or read files for \(lookingTurns) turns in a row. Use the output above now: "
                    + "if they asked a question, `say` the answer; if they asked for a change, make it (to sort files: mkdir -p … && mv …); "
                    + "if it is all done already, write done with a short summary."
                    + (lookingTurns - lookingForNothing >= AgentRun.lookingStop - 1 || lookingTurns >= AgentRun.searchStop - 1 ? " One more turn of only looking ends the task." : ""))
            }
        case .lookFiles:
            if result.ok { lastLookTurn = turnNumber }
        case .look, .wait, .watch, .say:
            return
        case .open, .switchTo:
            lookingTurns = 0; lookingForNothing = 0
            if result.ok { lastDoTurn = turnNumber }
        // `run open …` opens too: it changes nothing.
        case .shell(let c) where !ShellGuard.programsIn(c).isEmpty && ShellGuard.programsIn(c).allSatisfy({ $0 == "open" }):
            lookingTurns = 0; lookingForNothing = 0
            if result.ok { lastDoTurn = turnNumber }
        default:
            lookingTurns = 0; lookingForNothing = 0
            // mv and cp print "a -> b" for each file: one that skipped a file still moved the others.
            let partly: Bool = { if case .shell = action { return result.output?.contains(" -> ") == true }; return false }()
            if result.ok || partly { lastDoTurn = turnNumber; changedSomething = true }
        }
    }

    /// The front app when it is a web browser (not Finder), else nil.
    static func frontBrowserPID() -> pid_t? {
        guard let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid(),
              let b = front.bundleIdentifier?.lowercased(), InstantPhrases.browsers.contains(b) else { return nil }
        return front.processIdentifier
    }

    /// `millis` of the result made up when the executor didn't answer in time.
    static let timedOutMarker: Double = -1
    static func isTimeout(_ r: ActionResult) -> Bool { return r.millis == timedOutMarker && !r.ok }

    /// The action as shown to the HUD, logs and CLI: text for a password field is hidden.
    static func shown(_ a: Action, _ s: ScreenSnapshot?) -> Action {
        switch a {
        case .typeInto(let n, _) where s?.element(n)?.isSecure == true: return .typeInto(n, "••••")
        case .type where s?.elements.contains(where: { $0.focused && $0.isSecure }) == true: return .type("••••")
        default: return a
        }
    }

    /// "Quit Safari?" for a quit/close shortcut, nil for anything else.
    private func closeQuestion(_ a: Action) -> String? {
        guard case .key(let k) = a else { return nil }
        let keys = KeyCombo.parts(k)
        let app = targetPID.flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName }
            ?? NSWorkspace.shared.frontmostApplication?.localizedName ?? "the front app"
        if keys == ["cmd", "q"] { return "Quit \(app)?" }
        if keys == ["cmd", "w"] || keys == ["cmd", "option", "w"] { return "Close the front window or tab in \(app)?" }
        return nil
    }

    /// Waits for the screen to react before the next line or the next look: ~150-220 ms after
    /// keys, presses and typing; after opening or switching to an app, until that app shows a
    /// window (polled in the window list, at least 350 ms, at most 900 ms). Nothing to wait
    /// for at the end of an instant run or in a dry run.
    /// `ready` (appReady): Control confirmed the open and the app's window is on screen, so
    /// only a moment for its first frame and elements (readySettle), not the poll.
    /// `visual`: a planner turn comes next (or the next line of one): with screen sharing the
    /// wait is a visual settle (visualSettle) that also takes the next turn's picture.
    func settle(after action: Action, more: Bool, pid: pid_t? = nil, ready: Bool = false, visual: Bool = false,
                then: @escaping () -> Void) {
        let delay = (more && !config.dryRun) ? AgentRun.settleTime(action) : 0
        guard delay > 0 else { then(); return }
        if visual, !(ready && AgentRun.changesApp(action)), let budget = AgentRun.visualBudget(action),
           let p = settlePID(pid), sharingNow() {
            visualSettle(p, maxWait: budget, expectContent: expectsPage(action, pid: p), then: then)
            return
        }
        if ready, AgentRun.changesApp(action) {
            let start = nowMillis()
            DispatchQueue.main.asyncAfter(deadline: .now() + AgentRun.readySettle) { [weak self] in
                guard let self = self, !self.finished else { return }
                self.emit(.timing("settle", nowMillis() - start))
                then()
            }
            return
        }
        if case .quit = action {} else if AgentRun.changesApp(action), let p = pid, p > 0 {
            let start = nowMillis()
            func poll() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                    guard let self = self, !self.finished else { return }
                    let waited = (nowMillis() - start) / 1000
                    if waited >= delay || (waited >= AgentRun.minAppSettle && AgentRun.hasWindow(p)) {
                        self.emit(.timing("settle", nowMillis() - start))
                        then()
                    } else {
                        poll()
                    }
                }
            }
            poll()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self, !self.finished else { return }
            then()
        }
    }

    static let minAppSettle: TimeInterval = 0.35

    /// How long a visual settle may wait after an action: opening a web page or an app 3 s,
    /// switching 1.5 s, a click, press, Return or page key 1.5 s, typing, scrolling and other
    /// keys 0.4 s. nil = no visual settle (quit, media keys, wait, say).
    static func visualBudget(_ a: Action) -> TimeInterval? {
        switch a {
        case .open: return 3
        case .switchTo: return 1.5
        case .press, .click: return 1.5
        case .key(let k):
            let keys = KeyCombo.parts(k)
            let page: [Set<String>] = [["enter"], ["cmd", "enter"], ["cmd", "r"], ["cmd", "["], ["cmd", "]"], ["cmd", "t"],
                                       ["cmd", "w"], ["cmd", "n"], ["esc"], ["cmd", "shift", "n"]]
            return page.contains(Set(keys)) ? 1.5 : 0.4
        case .type(let t), .typeInto(_, let t): return t.hasSuffix("\n") ? 1.5 : 0.4
        case .scroll: return 0.4
        default: return nil
        }
    }

    /// Screen sharing is on for this run and pictures can be taken (no side effects).
    func sharingNow() -> Bool {
        return config.screenSharing && config.vision != nil && config.useVision && config.settler != nil
            && sharingOff == nil && AgentRun.screenRecordingAllowed()
    }

    /// The window to watch: the app just opened, else the app being worked in (as pictured).
    private func settlePID(_ pid: pid_t?) -> pid_t? {
        if let p = pid, p > 0, let app = NSRunningApplication(processIdentifier: p), !app.isTerminated { return p }
        return capturePID(nil)
    }

    /// A web page is expected in the window: a URL was opened, or the app is a browser.
    private func expectsPage(_ a: Action, pid: pid_t) -> Bool {
        if case .open(let s) = a, BrowserScreen.pageKey(s) != nil { return true }
        guard let b = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier?.lowercased() else { return false }
        return InstantPhrases.browsers.contains(b)
    }

    /// Waits for the window to stop changing (VisualSettling) and keeps its last picture for the
    /// next turn. Never longer than maxWait + 1 s, even if the settler doesn't answer.
    func visualSettle(_ pid: pid_t, maxWait: TimeInterval, expectContent: Bool, then: @escaping () -> Void) {
        guard let settler = config.settler else { then(); return }
        let start = nowMillis()
        let size = config.imageSize
        AgentRun.once(within: maxWait + 1, fallback: nil, { finishOnce in
            settler.settledScreenshot(pid: pid, maxWait: maxWait, maxLongEdge: size, expectContent: expectContent,
                                      completion: finishOnce)
        }) { [weak self] (shot: Screenshot?) in
            guard let self = self, !self.finished else { return }
            let ms = nowMillis() - start
            self.emit(.timing("settle", ms))
            self.lastSettleQuiet = shot == nil ? nil : ms < maxWait * 1000 - 40
            if let s = shot {
                self.settledShot = (pid, s, nowMillis())
                Log.debug("visual settle \(Int(ms)) ms (max \(Int(maxWait * 1000)))\(expectContent ? ", page" : ""): "
                          + "picture \(s.pixelWidth)x\(s.pixelHeight) \(s.jpeg.count / 1024) KB", "brain")
            }
            then()
        }
    }
    /// After an open Control confirmed (its window exists): the first frame and elements.
    static let readySettle: TimeInterval = 0.06

    /// Control opened or switched to an app and says it is ready ("Opened TextEdit in the
    /// background; window ready.", verified: open/switch return once the app has a usable
    /// window, Control's AppReadiness), and the window list shows it: the next read can start
    /// after readySettle instead of the 0.35-0.9 s window poll. Never for a web page or a file
    /// shown in an app (a page still loads after its browser window exists), an app Control
    /// did not call ready (still starting, busy, a template chooser) or a dry run's answer.
    static func appReady(_ action: Action, _ result: ActionResult) -> Bool {
        guard result.ok, result.verified == true, let pid = result.newTargetPID, pid > 0,
              result.message.range(of: "window ready", options: .caseInsensitive) != nil else { return false }
        switch action {
        case .open(let s):
            let low = s.lowercased()
            if low.contains("://") || low.hasPrefix("mailto:") { return false }
            if (s.hasPrefix("/") || s.hasPrefix("~")) && !low.hasSuffix(".app") { return false }
        case .switchTo:
            break
        default:
            return false
        }
        return hasWindow(pid)
    }

    static func settleTime(_ a: Action) -> TimeInterval {
        switch a {
        case .open, .switchTo: return 0.9
        case .quit: return 0.5
        case .key, .menu, .press, .click, .system: return 0.22
        case .typeInto, .type, .scroll: return 0.15
        default: return 0
        }
    }

    /// The app has a normal window on screen (in front of or behind others).
    static func hasWindow(_ pid: pid_t) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return false }
        return list.contains { w in
            guard (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b) else { return false }
            return r.width > 60 && r.height > 60
        }
    }

    // MARK: - Watchdogs

    /// Reads the target app's elements. If the reader never answers, continues after 5 s with an
    /// empty table so the run can't hang. 5 s, not 2: the agent-desktop helper takes 2.0-2.6 s on
    /// a Finder window (its own limit is 4 s), and at 2 s every Finder turn got an empty read,
    /// "App in front: unknown", and a false "✗ Finder is not in front" (22 Dec).
    func readScreen(_ done: @escaping (ScreenSnapshot) -> Void) {
        let target = followsFront ? nil : targetPID
        // Even the empty table names the app in front, so a check never says "in front: unknown".
        let front = target == nil ? NSWorkspace.shared.frontmostApplication : nil
        let known = front.flatMap { $0.processIdentifier == getpid() ? nil : $0 }
        let empty = ScreenSnapshot(timestamp: nowMillis(), appName: known?.localizedName ?? "", bundleID: known?.bundleIdentifier,
                                   pid: target ?? known?.processIdentifier ?? 0,
                                   windowTitle: nil, windowFrame: nil, elements: [], truncated: false,
                                   axAvailable: false, screenFrame: .zero, readMillis: 5000, otherApps: [])
        AgentRun.once(within: 5, fallback: empty, { finishOnce in
            self.screen.snapshot(targetPID: target, completion: finishOnce)
        }, done)
    }

    /// Generous per-action limits (the executor promises about 3 s; waits run in the agent).
    static func actionTimeout(_ a: Action) -> TimeInterval {
        switch a {
        case .open, .switchTo, .quit: return 10
        case .watch(let s): return max(1, min(8, s.isFinite ? s : 5)) + 4
        // A stroke: the glide, readying the app, ~3 s of moves (Control's budget), putting things back.
        case .drag, .draw: return 12
        case .mouse: return 8
        case .shell: return max(ShellGuard.timeoutSeconds, ShellGuard.promptWaitSeconds) + 5   // a privacy prompt may hold it
        case .findFiles: return 15
        case .readFile: return 30      // a scan is read page by page
        default: return 6
        }
    }

    /// The timeout of `a` in `mode`, plus the longest wait for the person to pause the mouse and
    /// keyboard when the action waits for that (YieldingExecutor): waiting is not a hang.
    static func actionTimeout(_ a: Action, mode: ActMode) -> TimeInterval {
        return actionTimeout(a) + (YieldingExecutor.mayWait(a, mode: mode) ? YieldingExecutor.maxWait / 1000 : 0)
    }

    /// Starts `body` and calls `done` exactly once on the main queue: with the real answer, or
    /// with `fallback` after `seconds`. A late real answer is ignored.
    static func once<T>(within seconds: TimeInterval, fallback: T,
                        _ body: (@escaping (T) -> Void) -> Void, _ done: @escaping (T) -> Void) {
        var fired = false
        let finishOnce: (T) -> Void = { value in
            let deliver = {
                guard !fired else { return }
                fired = true
                done(value)
            }
            if Thread.isMainThread { deliver() } else { DispatchQueue.main.async(execute: deliver) }
        }
        body(finishOnce)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            if !fired { Log.error("no answer within \(seconds) s; going on without it", "brain") }
            finishOnce(fallback)
        }
    }

    // MARK: - Confirmation

    /// Asks the user once; a stop, or no reply at all within the safety net, is a NO. Only the
    /// first answer counts.
    /// `answer(yes, timedOut)` runs on the main queue.
    func askUser(_ question: String, answer: @escaping (Bool, Bool) -> Void) {
        var answered = false
        let settle: (Bool, Bool) -> Void = { [weak self] yes, timedOut in
            guard !answered else { return }
            answered = true
            self?.confirmCancel = nil
            answer(yes, timedOut)
        }
        confirmCancel = { answered = true }   // a stop: never call back
        let reply: (Bool) -> Void = { yes in
            if Thread.isMainThread { settle(yes, false) } else { DispatchQueue.main.async { settle(yes, false) } }
        }
        emit(.needsConfirmation(question, reply))
        DispatchQueue.main.asyncAfter(deadline: .now() + AgentRun.confirmTimeout) { settle(false, true) }
    }

    // MARK: - Words

    /// Keys "again" / "more" may repeat: moving around and zooming only. Never ⌘Q, ⌘W,
    /// Return, Delete or anything Safety asks about.
    static let repeatableKeys: [Set<String>] = [
        ["up"], ["down"], ["left"], ["right"], ["pageup"], ["pagedown"], ["space"], ["shift", "space"],
        ["tab"], ["shift", "tab"], ["ctrl", "tab"], ["ctrl", "shift", "tab"], ["cmd", "="], ["cmd", "-"],
        ["cmd", "["], ["cmd", "]"], ["cmd", "z"], ["cmd", "shift", "z"], ["cmd", "y"],
    ]

    static func isRepeatable(_ a: Action) -> Bool {
        switch a {
        case .scroll, .system(.volumeUp), .system(.volumeDown), .system(.nextTrack), .system(.previousTrack):
            return true
        case .key(let k):
            return repeatableKeys.contains(KeyCombo.parts(k))
        case .menu(let path):
            let name = (path.components(separatedBy: " › ").last ?? "").lowercased()
            return ["bigger", "smaller", "zoom in", "zoom out", "next", "previous", "rotate"].contains { name.hasPrefix($0) }
        default:
            return false
        }
    }

    static func verb(_ a: Action) -> String {
        switch a {
        case .open: return "open"
        case .switchTo: return "switch"
        case .quit: return "quit"
        case .press: return "press"
        case .typeInto, .type: return "type"
        case .key: return "key"
        case .click: return "click"
        case .scroll: return "scroll"
        case .wait: return "wait"
        case .look: return "look"
        case .lookFiles: return "look"
        case .say: return "say"
        case .system(let s): return s.rawValue
        case .done: return "done"
        case .drag: return "drag"
        case .draw: return "draw"
        case .mouse(let p, _): return "mouse" + p.rawValue
        case .watch: return "watch"
        case .shell: return "run"
        case .findFiles: return "find"
        case .readFile: return "read"
        case .menu: return "menu"
        }
    }

    /// The command-language line for an action (for history and logs).
    private static func onOneLine(_ t: String) -> String {
        guard let last = t.last, t.dropLast().contains("\n") else { return t }
        return t.dropLast().replacingOccurrences(of: "\n", with: "\\n") + String(last)
    }

    static func commandLine(_ a: Action) -> String {
        switch a {
        case .open(let s): return "open \(EmailLink.inWords(s) ?? s)"
        case .switchTo(let s): return "switch \(s)"
        case .quit(let s): return "quit \(s)"
        case .press(let n): return "press #\(n)"
        // One line, however many the text has; a line break at the end is Return, and stays.
        case .typeInto(let n, let t): return "type #\(n) " + onOneLine(t)
        case .type(let t): return "type " + onOneLine(t)
        case .key(let k): return "key \(k)"
        case .click(let p, let b, let n):
            let v = n > 1 ? "doubleclick" : (b == .right ? "rightclick" : "click")
            switch p {
            case .grid(let x, let y): return "\(v) \(CommandParser.fmt(x)) \(CommandParser.fmt(y))"
            case .global(let x, let y): return "\(v) at \(CommandParser.fmt(x)),\(CommandParser.fmt(y))"
            }
        case .scroll(let d, let amount, let n): return "scroll \(d.rawValue) \(amount)" + (n.map { " #\($0)" } ?? "")
        case .wait(let s): return "wait \(s)"
        case .look: return "look"
        case .lookFiles(let s, let from): return "look \(s)" + (from > 1 ? " \(from)" : "")
        case .say(let s): return "say \(s)"
        case .system(let s): return s.rawValue
        case .done(let s): return "done" + (s.map { " \($0)" } ?? "")
        case .drag(let pts, _): return "drag " + pts.map(pointText).joined(separator: " ")
        case .draw(let shape):
            let f = CommandParser.fmt
            switch shape {
            case .line(let a, let b, let c, let d): return "draw line \(f(a)) \(f(b)) \(f(c)) \(f(d))"
            case .circle(let x, let y, let r): return "draw circle \(f(x)) \(f(y)) \(f(r))"
            case .ellipse(let x, let y, let a, let b): return "draw ellipse \(f(x)) \(f(y)) \(f(a)) \(f(b))"
            case .rect(let a, let b, let c, let d): return "draw rect \(f(a)) \(f(b)) \(f(c)) \(f(d))"
            case .curve(let n): return "draw curve " + n.map(f).joined(separator: " ")
            case .polyline(let n): return "draw line " + n.map(f).joined(separator: " ")
            }
        case .mouse(let p, let pt): return "mouse\(p.rawValue) " + pointText(pt)
        case .watch(let s): return "watch \(CommandParser.fmt(s))"
        case .shell(let c): return "run \(c)"
        case .findFiles(let what): return "find \(what)"
        case .readFile(let path): return "read \"\(path)\""
        case .menu(let path): return "menu \(path)"
        }
    }

    private static func pointText(_ p: PointSpec) -> String {
        switch p {
        case .grid(let x, let y): return "\(CommandParser.fmt(x)) \(CommandParser.fmt(y))"
        case .global(let x, let y): return "at \(CommandParser.fmt(x)),\(CommandParser.fmt(y))"
        }
    }

    /// What the second picture is, for the turn's message.
    static func watchNote(_ g: WatchGrid, why: String) -> String {
        let moved = g.changes == 0 ? "Nothing moved in them."
            : "\(g.changes) of them changed from the one before."
        return "Watching: \(why) The SECOND picture shows the screen over \(String(format: "%.1f", g.seconds)) s after your last action: "
            + "\(g.frames) pictures, two a second, numbered in reading order (1 is the first, under the badge is its time). \(moved) "
            + "Use it only to see what happened; points for click, drag and draw always come from the FIRST picture."
    }

    static func describe(_ steps: [InstantStep]) -> String {
        return steps.map { s -> String in
            switch s {
            case .action(let a): return describe(a)
            case .clickLabel(let l, let b, let n):
                return (n > 1 ? "Double-clicking" : (b == .right ? "Right-clicking" : "Clicking")) + " “\(l)”"
            }
        }.joined(separator: ", then ")
    }

    /// Like Action.humanDescription, but web searches read as searches.
    static func describe(_ a: Action) -> String {
        if case .open(let s) = a, let search = searchWords(s) { return "Searching \(search.site) for “\(search.query)”" }
        return a.humanDescription
    }

    static func summary(of actions: [Action]) -> String {
        guard !actions.isEmpty else { return "Done" }
        return joinSummary(actions.map { summaryPart($0, nil) })
    }

    /// One action in a run's summary ("Opened TextEdit", "Typed “I am Ali”", "Pressed “Bold”").
    /// `snapshot` names the element a press acted on (the planner's presses).
    static func summaryPart(_ a: Action, _ snapshot: ScreenSnapshot?) -> String {
        switch a {
        case .open(let s):
            if let search = searchWords(s) { return "Searched \(search.site) for “\(search.query)”" }
            if let mail = EmailLink.read(s) { return "Wrote an email" + (mail.to.isEmpty ? "" : " to " + mail.to.joined(separator: ", ")) }
            if s.hasPrefix("http"), let host = URL(string: s)?.host { return "Opened \(host.replacingOccurrences(of: "www.", with: ""))" }
            if s.hasPrefix("/") { return "Opened \((s as NSString).lastPathComponent)" }
            return "Opened \(s)"
        case .switchTo(let s): return "Switched to \(s)"
        case .quit(let s): return "Quit \(s)"
        case .press(let n):
            if let title = snapshot?.element(n)?.title, !title.isEmpty { return "Pressed “\(title)”" }
            return "Pressed it"
        // Whole, on screen and out loud (23 Dec 2026: "…proud of y…" was read as "proud of Y").
        case .type(let t), .typeInto(_, let t):
            let words = t.trimmingCharacters(in: .whitespacesAndNewlines)
            return words.isEmpty || words.allSatisfy { $0 == "•" } ? "Typed it" : "Typed “\(words)”"
        case .key(let k): return "Pressed \(Safety.pretty(k))"
        case .menu(let path): return "Did \(path)"
        case .click: return "Clicked"
        case .scroll(let d, _, _): return "Scrolled \(d.rawValue)"
        case .system(let s):
            switch s {
            case .volumeUp: return "Volume up"
            case .volumeDown: return "Volume down"
            case .mute: return "Toggled mute"
            case .soundOff: return "Sound off"
            case .soundOn: return "Sound on"
            case .pause: return "Paused"
            case .playPause: return "Play/pause"
            case .nextTrack: return "Next track"
            case .previousTrack: return "Previous track"
            case .screenshot: return "Took a screenshot"
            case .showDesktop: return "Showed the desktop"
            case .missionControl: return "Opened Mission Control"
            }
        default: return a.humanDescription
        }
    }

    /// "Opened TextEdit, then typed “I am Ali”"; repeats collapse to "Volume up ×3".
    static func joinSummary(_ parts: [String]) -> String {
        guard !parts.isEmpty else { return "Done" }
        // Collapse repeats: "Volume up ×3".
        var out: [String] = []
        var count = 0
        for (i, p) in parts.enumerated() {
            count += 1
            if i + 1 < parts.count && parts[i + 1] == p { continue }
            out.append(count > 1 ? "\(p) ×\(count)" : p)
            count = 0
        }
        // "Opened Safari, then searched Google for …": only the first part is capitalised.
        return out.enumerated().map { i, p in
            i == 0 || p.isEmpty ? p : p.prefix(1).lowercased() + p.dropFirst()
        }.joined(separator: ", then ")
    }

    /// ("Google", "cats") for a search URL VeloDive made, else nil.
    static func searchWords(_ url: String) -> (site: String, query: String)? {
        guard url.hasPrefix("http"), let c = URLComponents(string: url), let host = c.host else { return nil }
        let keys = ["q", "search_query", "k", "search", "keywords"]
        var query = c.queryItems?.first(where: { keys.contains($0.name) })?.value
        if query == nil, c.path.hasPrefix("/maps/search/") {
            query = String(c.path.dropFirst("/maps/search/".count)).removingPercentEncoding
        }
        guard let q = query, !q.isEmpty else { return nil }
        let site = KnownSites.all.first { s in
            URL(string: s.home)?.host.map { host.hasSuffix($0.replacingOccurrences(of: "www.", with: "")) } == true
                && (s.search != nil)
        }?.display ?? host
        return (site, q)
    }
}


// MARK: - Whole screen

extension AgentRun {
    /// The run works in the app in front: foreground mode, or the whole screen (what the picture
    /// shows is what is on screen, so the app worked in is the one in front of it).
    var followsFront: Bool {
        return config.mode == .foreground || config.screenScope == .wholeScreen
    }
}
