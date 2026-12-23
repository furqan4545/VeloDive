// VeloDiveBrain's public entry point (exact names from docs/ARCHITECTURE.md › Factories).

import Foundation
import CoreGraphics
import VeloDiveShared
import VeloDiveFiles

public enum BrainModule {
    /// Where the agent reads exact facts about the app each turn (window, sheet, focused field,
    /// selected text, bold/italic, labelled fields, selected rows). Set from main.swift.
    public static var factsProvider: ((pid_t) -> [String])? {
        get { AgentRun.factsProvider }
        set { AgentRun.factsProvider = newValue }
    }
    /// "waitfor Skip 30": watches the app for a NEW element with those words (set from main.swift).
    /// The set: names already there before the step (nil = read them when the wait starts).
    public static var waitForProvider: ((pid_t, String, Double, Set<String>?, @escaping (String?) -> Void) -> Void)? {
        get { AgentRun.waitForProvider }
        set { AgentRun.waitForProvider = newValue }
    }
    /// A pointer-free click changed nothing in that app: real clicks there from now on (set from
    /// main.swift: ControlModule.backgroundClickIgnored).
    public static var backgroundClickIgnored: ((pid_t) -> Void)? {
        get { AgentRun.backgroundClickIgnored }
        set { AgentRun.backgroundClickIgnored = newValue }
    }
    /// "click 412 603 Pause button": the exact centre of a control named like that near the point
    /// (set from main.swift: ControlModule.snapToLabel). Any thread.
    public static var snapProvider: ((CGPoint, String, pid_t?) -> (CGPoint, String)?)? {
        get { AgentRun.snapProvider }
        set { AgentRun.snapProvider = newValue }
    }

    /// What to say when a request needs a model and none can answer: still downloading, starting,
    /// stopped … (set from main.swift). nil = the usual words (AgentRun.noBrainMessage).
    public static var noModelMessage: (() -> String?)?
    /// A model on this Mac couldn't answer, and why. The app starts Muse Glimmer again when its server
    /// is gone or stuck and returns what to tell the person; nil = the usual words. Main queue.
    public static var modelFailed: ((LLMModelInfo, String) -> String?)?
    /// Kinglet's helper stopped by itself (true) or answers again (false). Main queue.
    public static var quickPicksFailed: ((Bool) -> Void)?

    /// Risky steps ask in this process whatever the setting says (velodive-cli --confirm no: a test
    /// must never send anything).
    public static var alwaysAskRisky = false

    /// The named controls under a point right now (set from main.swift: ControlModule.controlsUnder), so
    /// a click on "Send" asks first even when the list didn't have the button.
    public static var underPointProvider: ((CGPoint, pid_t?) -> [(role: String, title: String)])? {
        get { AgentRun.underPointProvider }
        set { AgentRun.underPointProvider = newValue }
    }

    /// What the app in front offers, for short commands (set from main.swift: ControlModule.quickScreen).
    public static var quickScreenProvider: ((pid_t, @escaping (QuickScreen?) -> Void) -> Void)? {
        get { QuickPicker.screenProvider }
        set { QuickPicker.screenProvider = newValue }
    }
    /// Starts and stops the quick model's helper (QuickPick.swift); nothing without its files.
    public static func startQuickPicks() { QuickPicker.shared.start() }
    public static func stopQuickPicks() { QuickPicker.shared.stop() }
    /// The list of every file name, for "find my lease" (FileJob.swift): loaded and kept up to date from
    /// launch on. Desktop, Documents and Downloads join it with the first request about a file.
    public static func startFiles() { FileJob.startList(asked: false); FileJob.warmUp() }
    public static func useFinder(_ f: FileFinder) { FileJob.finder = f; FileJob.looksEverywhere = false }
    public static func stopFiles() { FileJob.finder.stop() }
    /// velodive-cli risky: would VeloDive ask first, when a question came back as this?
    public static func asksBeforeAnswering(said: String, meant: String) -> Bool { RiskyMeaning.answersQuestion(said: said, meant: meant) }

    /// velodive-cli plan --quick: dry runs try the quick way too.
    public static func quickDryRuns(_ on: Bool) { Agent.quickDryRuns = on }

    /// velodive-cli quick: what the quick way would do with these words, without doing it.
    public struct QuickReport {
        public var best = "", sure = 0.0, notYet = 0.0, other = 0.0, acts = false, option = "", why = "", action = "", pickMillis = 0.0
    }
    public static func quickReport(_ words: String, screen: QuickScreen, completion: @escaping (QuickReport) -> Void) {
        QuickPicker.shared.consider(words, pid: screen.snapshot.pid, screen: screen) { verdict, _, answer in
            var r = QuickReport()
            r.best = answer?.best ?? ""; r.sure = answer?.p ?? 0; r.pickMillis = answer?.millis ?? 0
            r.notYet = answer?.fixed["@not_yet"] ?? 0; r.other = max(answer?.fixed["@handoff"] ?? 0, answer?.fixed["@none"] ?? 0)
            switch verdict {
            case .act(let o, _): r.acts = true; r.option = o.id; r.action = AgentRun.commandLine(o.action)
            case .ask(let o, _): r.option = o.id; r.action = AgentRun.commandLine(o.action); r.why = "asks first"
            case .pass(let why): r.why = why
            }
            completion(r)
        }
    }

    /// Finds local model servers and models (parallel probes, < 1.5 s).
    public static func makeLLMScanner() -> LLMScanning {
        return LLMScanner()
    }

    /// A streaming client for one model: Ollama's native API, or OpenAI-style for the others.
    public static func makeClient(for model: LLMModelInfo) -> LLMClient {
        switch model.server {
        case .ollama: return OllamaClient(model: model)
        case .lmStudio, .llamaCpp, .jan, .mlx, .openAICompatible: return OpenAIClient(model: model)
        case .anthropic: return ClaudeClient(model: model)
        case .openAI, .chatGPT: return OpenAIResponsesClient(model: model)
        case .openRouter, .deepSeek: return ChatCompletionsCloudClient(model: model)
        }
    }

    /// Online models: Claude and OpenAI keys, Sign in with ChatGPT. Their models join every scan.
    public static var cloud: CloudConnecting { CloudAccounts.shared }

    /// The screen models the user can download, switch between and compare (GUI-Owl-1.5-4B
    /// first, the default). See VisionModelCatalog for installed state and the "On this Mac" rows.
    public static var visionCatalog: [VisionModelEntry] {
        return VisionModelCatalog.entries
    }

    /// A client for a catalog model: the installed one from the scan when it is there, else the
    /// model as Ollama will list it after the pull (ModelPulling.pull(tag: entry.ollamaName)).
    /// The agent asks it in its own format (ModelDialect) whenever a picture goes with a turn.
    public static func makeVisionClient(for entry: VisionModelEntry, report: LLMScanReport? = nil) -> LLMClient {
        let installed = report.flatMap { VisionModelCatalog.installedModel(for: entry, in: $0) }
        let base = report?.servers.first(where: { $0.kind == .ollama })?.baseURL ?? VisionModelCatalog.ollamaBase
        return makeClient(for: installed ?? VisionModelCatalog.modelInfo(for: entry, baseURL: base))
    }

    /// The format a model is asked in (GUI-Owl and UI-TARS their own, others VeloDive's lines).
    public static func dialect(for model: LLMModelInfo) -> ModelDialect {
        return VisionModelCatalog.dialect(for: model)
    }

    /// Pulls Ollama models the user chose to download.
    public static func makePuller() -> ModelPulling {
        return ModelPuller()
    }

    /// The agent: instant commands first, then the planner loop. Call setModels(planner:vision:)
    /// once the scan has picked models; until then only instant commands work.
    public static func makeAgent(screen: ScreenReading, executor: ActionExecuting,
                                 settings: Settings) -> AgentRunning {
        return Agent(screen: screen, executor: executor, settings: settings)
    }

    /// The same agent with a visual settler from Control (waits until the window stops
    /// changing after an action and returns its picture). Without one (or with the factory
    /// above) the agent uses the screen reader itself when it conforms to VisualSettling, else
    /// its own settler built on ScreenReading.windowScreenshot.
    public static func makeAgent(screen: ScreenReading, executor: ActionExecuting,
                                 settings: Settings, settler: VisualSettling?) -> AgentRunning {
        return Agent(screen: screen, executor: executor, settings: settings, settler: settler)
    }

    /// The same agent with Control's "did anything on the screen change since then?" signal for
    /// whole-screen turns (ScreenChangeSensing). Without it (or with the factories above) the agent
    /// asks the screen reader or the settler when one conforms, else compares its own pictures.
    public static func makeAgent(screen: ScreenReading, executor: ActionExecuting, settings: Settings,
                                 settler: VisualSettling?, changes: ScreenChangeSensing?) -> AgentRunning {
        return Agent(screen: screen, executor: executor, settings: settings, settler: settler, changes: changes)
    }

    /// The same agent with Control's signal as a closure: main.swift passes
    /// `{ ControlModule.screenChangedSinceLastAction() }` (true = the screen changed anywhere after the
    /// last action, false = it didn't, nil = unknown). Used for "That click changed nothing" feedback.
    public static func makeAgent(screen: ScreenReading, executor: ActionExecuting, settings: Settings,
                                 settler: VisualSettling?, screenChanged: @escaping () -> Bool?,
                                 nothingMoved: @escaping (Double) -> Bool = { _ in false }) -> AgentRunning {
        return Agent(screen: screen, executor: executor, settings: settings, settler: settler,
                     changes: ScreenChangeClosure(screenChanged, still: nothingMoved))
    }

    /// The default planner ("thinking model") among installed models: the biggest general model that
    /// fits, one that can see first (qwen4:35b-a3b on this Mac); nil on Intel or when none fits.
    /// Settings.plannerModelID, when the user picked one, wins over this.
    public static func defaultPlanner(in models: [LLMModelInfo]) -> LLMModelInfo? {
        let machine = ModelRanking.Machine.current
        guard machine.appleSilicon else { return nil }
        return ModelRanking.rankThinkers(models.filter { !$0.isCloud }, machine).first
    }

    /// The instant grammar alone. nil = needs the planner (also for "click <label>", which
    /// needs the screen and is resolved inside the Agent).
    public static func parseInstant(_ text: String) -> [Action]? {
        return InstantCommands.parseActions(text, context: .live())
    }

    /// The app an understood request ends with ("Search YouTube for "lofi" in Safari" -> Safari
    /// and the words before it), as the run reads it before the instant grammar; nil when it
    /// doesn't end with an app name, so the planner gets the whole request.
    public static func trailingApp(_ text: String) -> (app: String, rest: String)? {
        return AgentRun.trailingApp(text)
    }

    /// Tests of CutOff.swift (velodive-cli plan --after): the agent's next run starts as if `words`
    /// had been cut off 3 s ago, having done `done` (one line per step), talked over
    /// (`resumable`) or stopped on purpose.
    public static func pretendCutOff(_ agent: AgentRunning, words: String, meant: String?, done: [String], resumable: Bool) {
        (agent as? Agent)?.pretendCutOff(words: words, meant: meant, done: done, resumable: resumable)
    }

    /// velodive-cli plan --understand: dry runs get the understanding step too (normally skipped).
    public static func understandDryRuns(_ on: Bool) {
        Agent.understandDryRuns = on
    }

    /// One planner line. nil = blank, a fence, or not a valid command.
    /// A run's file book (FileBook.swift) without a run, for `velodive-cli shell --run --asked …`.
    public final class FileTrail {
        private var book = FileBook()
        private let request: String
        public init(request: String) { self.request = request }
        /// What the model is told after this command.
        public func ran(_ command: String, ok: Bool, changes: FileChanges?) -> String? {
            book.note(command: command, label: StepLabel.of(.shell(command), nil), ok: ok)
            guard let c = changes else { return nil }
            book.note(c.moved)
            let left = book.left().seen
            return FileFacts.about(c, left: left, forgotten: book.forgotten(request, left), programs: ShellGuard.programsIn(command), ok: ok)?.text
        }
        /// Why a done isn't accepted yet.
        public func holds() -> String? { book.question(request) }
        /// What the person reads at the end.
        public func closing(_ said: String) -> String { book.closing(said, request: request) }
    }

    /// What the window calls a step (StepLabel.swift).
    public static func stepLabel(_ a: Action) -> String { StepLabel.of(a, nil) }

    /// How one reply line is split into lines ("check ok | run ls | grep x" → 2), for velodive-cli parse.
    public static func replyParts(_ line: String) -> [String] { AgentRun.joinedParts(line) }
    /// After a `say` line: whether this next line is more of the answer (velodive-cli parse --answer).
    public static func continuesAnswer(_ line: String) -> Bool { AgentRun.continuesAnswer(line) }
    /// The text a request's last "type …" / "write …" asks for (what the done check looks for).
    public static func lastTypedText(_ request: String) -> String? { AgentRun.lastTypedText(request.lowercased()) }
    /// For the checks: what "yes, …" to VeloDive's own offer means, or nil when it has to be understood first.
    public static func agreed(_ said: String, offer: String, about file: String?) -> String? { AgentRun.agreed(said, offer: offer, about: file) }
    /// For the checks: why "done" is refused after an email was opened filled in and `box` is what its text box holds.
    public static func emailRefused(_ request: String, link: String, box: String) -> String? {
        AgentRun.factsContradict(request, ["Focused: text field “Message Body”, \(box.count) characters: “\(box.prefix(80))”"], shown: ["Message Body", box], typed: EmailLink.read(link)?.body)
    }
    /// For the checks: what goes into a text field of this height when the model types `text` into it.
    public static func fitted(_ text: String, role: String, height: CGFloat) -> String {
        let box = UIElement(index: 1, role: role, title: "Message Body", value: nil, frame: CGRect(x: 0, y: 0, width: 800, height: height), enabled: true, focused: true, isSecure: false, context: nil, pid: 0, ax: nil)
        let s = ScreenSnapshot(timestamp: 0, appName: "Browser", bundleID: nil, pid: 0, windowTitle: "", windowFrame: box.frame, elements: [box], truncated: false,
                               axAvailable: true, screenFrame: box.frame, readMillis: 0, otherApps: [])
        if case .typeInto(_, let t) = AgentRun.fitted(.typeInto(1, text), s) { return t }
        return text
    }

    public static func parseLine(_ line: String) -> Action? {
        return CommandParser.parseAction(line)
    }
}
