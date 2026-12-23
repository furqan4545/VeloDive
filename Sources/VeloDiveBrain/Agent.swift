// The agent: one request at a time. Instant grammar first (no model); otherwise the planner
// loop. All state lives on the main queue; events are delivered there, ending with .finished.

import Foundation
import AppKit
import VeloDiveShared

final class Agent: AgentRunning {
    private let screen: ScreenReading
    private let executor: ActionExecuting
    private let settings: Settings
    /// Visual settle after actions (screen sharing): Control's when given, else the built-in one.
    private let settler: VisualSettling
    /// Whole screen: "did anything on the screen change?" from Control, when it answers (ScreenChange.swift).
    private let changes: ScreenChangeSensing?
    private var planner: LLMClient?
    private var vision: LLMClient?
    private var current: AgentRun?
    /// The last instant actions that can be repeated by saying "again" / "more".
    private var repeatable: (actions: [Action], at: Double)?
    /// What was said, what VeloDive understood and how it ended, kept on disk and summarized when it
    /// grows, so the next request can say "it", "that", "there" (Memory.swift, Understand.swift).
    private let memory = ConversationMemory.shared
    /// The last request that was stopped before it finished, for the next words (CutOff.swift).
    /// Taken by the next run, dropped after CutOffRequest.keepMillis.
    private var cutOff: CutOffRequest?
    /// velodive-cli plan --understand: dry runs are understood first too.
    static var understandDryRuns = false
    /// velodive-cli plan --quick: dry runs try the quick way too.
    static var quickDryRuns = false

    /// velodive-cli plan --after (BrainModule.pretendCutOff).
    func pretendCutOff(words: String, meant: String?, done: [String], resumable: Bool) {
        cutOff = CutOffRequest(heard: words, meant: meant, history: done, doneParts: done, notes: [],
                               targetPID: nil, stoppedAt: nowMillis() - 3000, resumable: resumable, dryRun: true)
    }

    init(screen: ScreenReading, executor: ActionExecuting, settings: Settings, settler: VisualSettling? = nil,
         changes: ScreenChangeSensing? = nil) {
        self.screen = screen
        self.executor = executor
        self.settings = settings
        self.settler = settler ?? (screen as? VisualSettling) ?? PictureSettler(screen: screen)
        self.changes = changes ?? (screen as? ScreenChangeSensing) ?? (settler as? ScreenChangeSensing)
        // Build the app list and compile the grammar now, so the first spoken command parses
        // in well under 5 ms instead of paying ~30 ms of one-time setup.
        DispatchQueue.global(qos: .utility).async {
            _ = InstantCommands.parse("open safari and then search for cats", context: InstantContext(frontBundleID: nil, pointer: nil))
            _ = InstantCommands.parse("click the warm up button", context: InstantContext(frontBundleID: nil, pointer: nil))
        }
        DispatchQueue.main.async { _ = InstantContext.live() }
        // Memory left from the last launch may be due for its summary: once the brain is loaded
        // and nothing is running.
        DispatchQueue.main.async { [weak self] in self?.scheduleMemorySummary(after: 90) }
    }

    private func scheduleMemorySummary(after delay: TimeInterval) {
        // Only a model that follows plain prompts writes the summary (GUI-Owl / UI-TARS would
        // answer in their own action format, and that would replace the folded requests).
        memory.scheduleCompaction(after: delay, client: { [weak self] in
            guard let c = self?.planner ?? self?.vision, PlanGate.canPlan(c.model) else { return nil }
            return c
        }, idle: { [weak self] in self?.current == nil })
    }

    var memoryStatus: String {
        return memory.status
    }

    func memoryReadableFile() -> URL? {
        return memory.readableFile()
    }

    func forgetMemory() {
        guard Thread.isMainThread else { DispatchQueue.main.async { self.forgetMemory() }; return }
        cutOff = nil
        asking = nil
        FileTalk.shared.forget()
        FileJob.forget()
        memory.forgetAll()
    }

    /// The person began to talk, or a request just ended: Muse Glimmer reads the memory now.
    func readAhead() {
        guard settings.thinkFirst, let c = planner ?? vision else { return }
        Understand.readAhead(c, memory: memory.promptBlock())
    }

    var isRunning: Bool { return current != nil }

    /// VeloDive ended with a question of its own in the middle of a talk about a file ("What should I write to
    /// them?"): what the next request is told about that file.
    private var asking: (text: String, notes: [String], reads: Bool)?

    func run(text: String, mode: ActMode, dryRun: Bool, onEvent: @escaping (AgentEvent) -> Void) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.run(text: text, mode: mode, dryRun: dryRun, onEvent: onEvent) }
            return
        }
        DialectContext.lastMove = nil      // a GUI-Owl mouse_move never starts a drag in a later request
        // The running request is cut off, not thrown away: these words may finish or correct it
        // (its onFinish keeps it in `cutOff`, CutOff.swift).
        current?.stop("Stopped when the person said more.", forNewWords: true)
        // Dry and real runs never build on each other (a dry run's plan must not be carried out).
        let prior = cutOff.flatMap { $0.isFresh && $0.dryRun == dryRun ? $0 : nil }
        if prior != nil || cutOff?.isFresh == false { cutOff = nil }
        // The brain is the user's now: a summary on its way waits for the next quiet moment.
        memory.cancelCompaction()
        let again = againActions(text)
        // "again" repeats the request just before it, never one from before another request
        // (a scroll, then a planner run, then "more" must not scroll).
        if again == nil { repeatable = nil }
        // The files on show or just read, when these words can be about them. A request that builds on
        // what a file says always asks before it sends anything.
        let answering = memory.askedJustNow
        let open = answering ? asking : nil
        asking = nil
        let about = FileTalk.shared.block(for: text, answering: answering) ?? open
        let config = AgentRun.Config(
            text: text, mode: mode, dryRun: dryRun,
            confirmRisky: settings.confirmRisky || BrainModule.alwaysAskRisky, fileWords: about?.reads == true || open?.reads == true, maxTurns: settings.maxTurns,
            useVision: settings.useVisionFallback,
            planner: planner ?? vision, vision: vision,
            again: again,
            screenSharing: settings.screenSharing == .always,
            imageSize: WholeScreen.imageSize(settings),
            screenScope: settings.screenScope,
            settler: settler,
            changes: changes,
            thinkFirst: settings.thinkFirst && (!dryRun || Agent.understandDryRuns),
            memory: memory.promptBlock(),
            frontApp: NSWorkspace.shared.frontmostApplication.flatMap { $0.processIdentifier == getpid() ? nil : $0.localizedName },
            memoryGeneration: memory.generation,
            cutOff: prior,
            quick: settings.quickPicks && again == nil && prior == nil && !answering
                && (!dryRun || Agent.quickDryRuns),
            answersQuestion: answering)
        let run = AgentRun(config: config, screen: screen, executor: executor, onEvent: onEvent)
        run.fileBlock = about.flatMap { $0.text.isEmpty ? nil : $0.text }
        run.notes += about?.notes ?? []
        run.onFinish = { [weak self] r, instantActions in
            guard let self = self else { return }
            if self.current === r { self.current = nil }
            if !r.wasAboutFiles {
                FileTalk.shared.movedOn()
                // "What should I write to them?": the answer is still about that file, whatever its words are.
                // (Kept here, not in FileTalk: there "next month" would be one more word about which file.)
                if r.askedQuestion != nil, r.aboutAFile { self.asking = (r.fileBlock ?? "", about?.notes ?? [], r.config.fileWords) }
            }
            let at = dryRun ? nil : self.remember(r)
            // Stopped before it finished, or handed back by words that had nothing to do ("no,
            // no, wait"): the next words may build on it. Never after Forget Everything.
            if r.config.memoryGeneration == self.memory.generation, var next = r.cutOffForNext(memoryAt: at) {
                next.dryRun = dryRun
                self.cutOff = next
            }
            if let acts = instantActions, acts.allSatisfy(AgentRun.isRepeatable) {
                self.repeatable = (acts, nowMillis())
            }
        }
        current = run
        run.start()
    }

    /// Writes the run into the memory; returns its entry's time (nil = nothing written).
    @discardableResult
    private func remember(_ r: AgentRun) -> Double? {
        // Forgotten while it ran: it was understood with the old memory, so nothing goes back.
        guard r.config.memoryGeneration == memory.generation else { return nil }
        // It joined or went on with a cut-off request: that one's "stopped" entry becomes this one.
        memory.remove(at: r.replacesMemory)
        guard !r.skipMemory else { return nil }
        let said = (r.saidForMemory ?? r.heard).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !said.isEmpty else { return nil }
        var entry = MemoryEntry(said: said, meant: r.understood ?? r.config.text, outcome: r.finalSummary ?? "",
                                ok: r.finalSuccess, at: Date().timeIntervalSince1970,
                                asked: r.askedQuestion, app: r.config.frontApp)
        // Its answer quotes the file (FileJob), or a file's words were in it.
        let told = r.wasAboutFiles ? FileTalk.shared.current?.told : nil
        if r.config.fileWords || told.map({ (r.finalSummary ?? "").contains($0) }) == true { entry.file = .words }
        else if r.aboutAFile { entry.file = .name }
        if r.askedQuestion != nil { entry.outcome = r.doneBeforeAsking }
        // Stopped part-way: say what it had already done, so "it" and corrections can refer to it.
        if r.wasStopped, r.askedQuestion == nil, !r.doneParts.isEmpty {
            entry.outcome = "\(r.finalSummary ?? "Stopped") after: \(AgentRun.joinSummary(r.doneParts))"
        }
        if r.typedSecret {
            // Typed into a password field: none of the words are kept.
            entry.said = "(something typed into a password field)"
            entry.meant = entry.said
            entry.outcome = "typed into a password field"
        }
        memory.add(entry)
        // Summarize the older requests while VeloDive is quiet (it waits for the next pause).
        scheduleMemorySummary(after: 15)
        // The next request finds this one already read (about a second's work).
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            if self?.current == nil { self?.readAhead() }
        }
        return entry.at
    }

    /// A stop on purpose ("stop", Esc twice, the person took the mouse): the next words may still
    /// build on the request, but it never goes on by itself. With nothing running, a request cut
    /// off by a talk-key press that then brought no words becomes a stop on purpose too.
    func cancel() {
        guard Thread.isMainThread else { DispatchQueue.main.async { self.cancel() }; return }
        if let r = current { r.stop("Stopped.") } else { cutOff?.resumable = false }
    }

    /// The person started talking over the running request (talk key pressed): their words may
    /// finish, correct or replace it (CutOff.swift).
    func cancelForNewWords() {
        guard Thread.isMainThread else { DispatchQueue.main.async { self.cancelForNewWords() }; return }
        current?.stop("Stopped when the person started talking.", forNewWords: true)
    }

    /// The person started talking (QuickPick.swift reads the app in front now).
    func prepare() {
        readAhead()
        guard Thread.isMainThread else { DispatchQueue.main.async { self.prepare() }; return }
        QuickPicker.shared.prepare()
    }

    func quickPicksChanged() { QuickPicker.shared.refresh() }

    func aloud(_ reply: String, to said: String, done: @escaping (String) -> Void) {
        Aloud.line(reply, to: said, client: planner ?? vision, done: done)
    }

    func choose(file path: String) {
        guard Thread.isMainThread else { DispatchQueue.main.async { self.choose(file: path) }; return }
        FileTalk.shared.choose(path)
    }

    func pointAt(file path: String?) {
        guard Thread.isMainThread else { DispatchQueue.main.async { self.pointAt(file: path) }; return }
        FileTalk.shared.point(at: path)
    }

    func filesOnShow(_ up: Bool) {
        guard Thread.isMainThread else { DispatchQueue.main.async { self.filesOnShow(up) }; return }
        FileTalk.shared.onScreen = up
    }

    /// Takes effect from the next run.
    func setModels(planner: LLMClient?, vision: LLMClient?) {
        let apply = {
            self.planner = planner
            self.vision = vision
            QuickPicker.shared.refresh(bigModel: planner?.model)
            self.readAhead()
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    /// "again", "more", "keep going" repeat the last scroll / navigation key / volume command
    /// within 30 s (AgentRun.isRepeatable).
    private func againActions(_ text: String) -> [Action]? {
        let l = SpokenCommand(text).lower
        let phrases: Set<String> = ["again", "do it again", "do that again", "more", "a little more", "some more",
                                    "keep going", "keep scrolling", "scroll more", "once more", "one more time"]
        guard phrases.contains(l), let r = repeatable, nowMillis() - r.at < 30_000 else { return nil }
        if l == "a little more" {
            return r.actions.map { a in
                if case .scroll(let d, _, let n) = a { return .scroll(d, 2, n) }
                return a
            }
        }
        return r.actions
    }
}
