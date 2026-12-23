// VeloDive.app entry point: a regular app with a Dock icon plus a menu bar item. Builds AppDependencies from the
// module factories and hands everything to VeloDiveAppController.
//
// Flags (see VeloDiveAppController.start): --render-ui <dir>, --allow-cli, --onboarding; and, below,
// --ask-screen-recording and (debug builds) --check-update-release <folder>.

import AppKit
import VeloDiveShared
import VeloDiveSpeech
import VeloDiveBrain
import VeloDiveControl
import VeloDiveApp

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controller: VeloDiveAppController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let settings = Settings.shared
        let screen = ControlModule.makeScreenReader()
        // Foreground actions wait for the person to pause the mouse and keyboard instead of
        // fighting them (and the person's input no longer stops a run).
        let executor = YieldingExecutor(ControlModule.makeExecutor())
        // Control's visual settle (main window + popups, page-load rules) replaces the Brain's
        // built-in one, and Control learns when each request starts and ends.
        // screenChanged: the live stream's "did anything change after the last action" (nil = unknown,
        // the Brain then diffs its own pictures), so "that click changed nothing" is only said when true.
        let agent = RunHookedAgent(BrainModule.makeAgent(screen: screen, executor: executor, settings: settings,
                                                         settler: ControlSettler(screen),
                                                         screenChanged: { ControlModule.screenChangedSinceLastAction() },
                                                         nothingMoved: { ControlModule.nothingMovedSinceLastAction(for: $0) }))
        let deps = AppDependencies(
            permissions: ControlModule.makePermissions(),
            recorder: SpeechModule.makeRecorder(),
            speechScanner: SpeechModule.makeScanner(),
            makeSpeechEngine: { SpeechModule.makeEngine(for: $0) },
            speechCatalog: SpeechModule.catalog,
            downloader: SpeechModule.makeDownloader(),
            appleSpeechModel: { SpeechModule.appleBuiltInModel() },
            llmScanner: BrainModule.makeLLMScanner(),
            makeLLMClient: { BrainModule.makeClient(for: $0) },
            puller: BrainModule.makePuller(),
            agent: agent,
            inputGuard: ControlModule.makeInputGuard(),
            screen: screen,
            speechEngineAvailable: { SpeechModule.engineAvailable },
            makeListener: { SpeechModule.makeListener() },
            voice: SpeechModule.voiceMatcher,
            speaker: SpeechModule.replySpeaker,
            cloud: BrainModule.cloud)
        ControlModule.setAccessibilityTimeout()
        BrainModule.factsProvider = { ControlModule.appFacts(pid: $0) }
        BrainModule.waitForProvider = { ControlModule.waitForElement(pid: $0, label: $1, seconds: $2, baseline: $3, completion: $4) }
        BrainModule.backgroundClickIgnored = { ControlModule.backgroundClickIgnored(pid: $0) }
        BrainModule.underPointProvider = { ControlModule.controlsUnder($0, pid: $1) }
        BrainModule.snapProvider = { ControlModule.snapToLabel(point: $0, label: $1, preferPID: $2, radius: 150) }
        BrainModule.quickScreenProvider = { ControlModule.quickScreen(pid: $0, completion: $1) }
        // --render-ui draws PNGs and exits, --install-model checks one download (ModelInstallCheck.swift).
        let checking = CommandLine.arguments.contains("--render-ui") || CommandLine.arguments.contains("--install-model")
        if !checking { BrainModule.startQuickPicks(); BrainModule.startFiles() }
        let c = VeloDiveAppController(deps: deps, settings: settings)
        controller = c
        executor.onWaiting = { [weak c] waiting in c?.waitingForUser(waiting) }
        BrainModule.noModelMessage = { [weak c] in c?.noModelMessage }
        BrainModule.modelFailed = { [weak c] in c?.modelFailed($0, $1) }
        BrainModule.quickPicksFailed = { [weak c] in c?.quickPicksFailed($0) }
        c.setModelCatalog(appModelCatalog())
        // status.json (--allow-cli) also says whether the live view of the screen is running.
        c.statusExtras = {
            ["liveStream": ["running": ControlModule.liveStreamRunning, "status": ControlModule.liveStreamStatus]]
        }
        c.start(arguments: CommandLine.arguments)
        // Live view of the app VeloDive works in (macOS 12.3+, nothing before): pictures for the AI
        // are its newest frame. It follows Screen Recording and the Screen sharing setting by
        // itself and stops when VeloDive quits.
        if !checking { ControlModule.startLiveStream() }
    }

    /// The Brain's model list (VisionModelCatalog) in the app's own type: VeloDiveApp can't import
    /// VeloDiveBrain. Wording comes straight from the Brain's table; the app only lays it out.
    private func appModelCatalog() -> [ModelChoice] {
        return VisionModelCatalog.entries.map { e in
            ModelChoice(id: e.id, name: e.name,
                        maker: e.licence.isEmpty ? e.maker : "\(e.maker) · \(e.licence) licence",
                        goodAt: e.summary, ollamaTag: e.ollamaName, sizeBytes: e.downloadBytes,
                        clicksRight: e.clicksRight.isEmpty ? nil : e.clicksRight,
                        finishesTasks: e.finishesTasks.isEmpty ? nil : e.finishesTasks,
                        speed: e.speed, isDefault: e.isDefault)
        }
    }

    /// Free the speech model before exit(): a model still loaded at exit() makes ggml-metal's
    /// static destructor abort, which was a crash report on every Quit. (The controller's own
    /// willTerminate observer stops the agent, mic and keys.)
    func applicationWillTerminate(_ notification: Notification) {
        SpeechModule.prepareForExit()
        BrainModule.stopQuickPicks()
        BrainModule.stopFiles()
    }

    /// Closing the last window (Settings, the setup guide) must not quit a menu bar app.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

/// Bridges VeloDiveControl's ScreenSettling to VeloDiveBrain's VisualSettling (the Brain can't import
/// Control). nil when the screen reader isn't Control's.
final class ControlSettler: VisualSettling {
    private let s: ScreenSettling
    init?(_ screen: ScreenReading) {
        guard let s = ControlModule.settler(for: screen) else { return nil }
        self.s = s
    }
    func settledScreenshot(pid: pid_t, maxWait: TimeInterval, maxLongEdge: Int, expectContent: Bool,
                           completion: @escaping (Screenshot?) -> Void) {
        s.settledScreenshot(pid: pid, maxWait: maxWait, maxLongEdge: maxLongEdge, expectContent: expectContent,
                            completion: completion)
    }
}

/// Tells Control when a request starts and ends (ControlModule.runBegan/runEnded: the window
/// picture picks the main window afresh; browser page accessibility is put back at the end).
/// A run replaced by a newer one doesn't end the newer run.
final class RunHookedAgent: AgentRunning {
    private let inner: AgentRunning
    private var generation = 0
    init(_ inner: AgentRunning) { self.inner = inner }

    var isRunning: Bool { return inner.isRunning }

    func run(text: String, mode: ActMode, dryRun: Bool, onEvent: @escaping (AgentEvent) -> Void) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.run(text: text, mode: mode, dryRun: dryRun, onEvent: onEvent) }
            return
        }
        generation += 1
        let mine = generation
        ControlModule.runBegan()
        inner.run(text: text, mode: mode, dryRun: dryRun) { [weak self] event in
            if case .finished = event, let self = self, self.generation == mine { ControlModule.runEnded() }
            onEvent(event)
        }
    }

    func cancel() { inner.cancel() }
    func cancelForNewWords() { inner.cancelForNewWords() }
    func prepare() { inner.prepare() }
    func quickPicksChanged() { inner.quickPicksChanged() }
    func choose(file path: String) { inner.choose(file: path) }
    func pointAt(file path: String?) { inner.pointAt(file: path) }
    func aloud(_ reply: String, to said: String, done: @escaping (String) -> Void) { inner.aloud(reply, to: said, done: done) }
    func setModels(planner: LLMClient?, vision: LLMClient?) { inner.setModels(planner: planner, vision: vision) }
    var memoryStatus: String { return inner.memoryStatus }
    func memoryReadableFile() -> URL? { return inner.memoryReadableFile() }
    func forgetMemory() { inner.forgetMemory() }
}

/// App menu + Edit menu. An accessory app shows no menu bar, but key equivalents still route
/// through the main menu, so without Edit items ⌘V/⌘C/⌘X/⌘A/⌘Z would not work in VeloDive's
/// text fields. The controller adds Settings… (⌘,) to the app menu.
func installMainMenu() {
    let main = NSMenu()

    let appItem = NSMenuItem()
    let appMenu = NSMenu(title: "VeloDive")
    appMenu.addItem(withTitle: "About VeloDive", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
    appMenu.addItem(.separator())
    appMenu.addItem(withTitle: "Hide VeloDive", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
    appMenu.addItem(.separator())
    appMenu.addItem(withTitle: "Quit VeloDive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    appItem.submenu = appMenu
    main.addItem(appItem)

    let editItem = NSMenuItem()
    let edit = NSMenu(title: "Edit")
    edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
    let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
    redo.keyEquivalentModifierMask = [.command, .shift]
    edit.addItem(.separator())
    edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    editItem.submenu = edit
    main.addItem(editItem)

    let windowItem = NSMenuItem()
    let window = NSMenu(title: "Window")
    window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
    windowItem.submenu = window
    main.addItem(windowItem)

    NSApp.mainMenu = main
}

// --check-update-release <folder> (debug builds only): scripts/release.sh's check of the release it made, read with
// the updater's own code as an installed copy would (Updates/UpdateReleaseCheck.swift). Prints PASS or FAIL and
// exits; the app itself never starts.
#if DEBUG
if let i = CommandLine.arguments.firstIndex(of: "--check-update-release") {
    let folder = i + 1 < CommandLine.arguments.count ? CommandLine.arguments[i + 1] : ""
    let result = UpdateReleaseCheck.run(folder: folder)
    print(result.report)
    exit(result.passed ? 0 : 1)
}

// --check-voice-pack <zip> (scripts/make-voice-pack.sh's check of the pack it made) and --install-voice-pack (download,
// verify and install this build's pinned pack, as the My Voice card does, then load it as the app does). Debug builds
// only (Updates/VoicePackInstaller.swift); they print PASS or FAIL and exit.
/// 1.5 s of a voiced sound (a 140 Hz buzz with harmonics and a little noise) at 16 kHz: enough for a voiceprint.
func voicePackProbeAudio() -> [Float] {
    var seed: UInt32 = 7
    return (0..<24_000).map { i -> Float in
        let t = Float(i) / 16_000
        seed = seed &* 1_664_525 &+ 1_013_904_223
        let noise = Float(seed >> 8) / Float(1 << 24) - 0.5
        return 0.3 * sin(2 * .pi * 140 * t) + 0.15 * sin(2 * .pi * 280 * t) + 0.08 * sin(2 * .pi * 420 * t) + 0.02 * noise
    }
}
if let i = CommandLine.arguments.firstIndex(of: "--check-voice-pack") {
    let zip = i + 1 < CommandLine.arguments.count ? CommandLine.arguments[i + 1] : ""
    let result = VoicePackCheck.check(zip: zip) { folder, pack, policy in
        VoiceMatcher.check(folder: folder, pack: pack, policy: policy, samples: voicePackProbeAudio())
    }
    print(result.report)
    exit(result.passed ? 0 : 1)
}
if CommandLine.arguments.contains("--install-voice-pack") {
    let result = VoicePackCheck.installNow {
        let matcher = VoiceMatcher.shared
        matcher.reload()
        guard matcher.available, let v = matcher.voiceprint(voicePackProbeAudio()) else { return (0, matcher.problem ?? "no voiceprint") }
        return (v.count, nil)
    }
    print(result.report)
    exit(result.passed ? 0 : 1)
}
#endif

#if DEBUG
// --check-hands-free <sound> --model <file> [--mine <sound>] [--wake <word>] [--speaking <text> [--own <sound>]]: when the listening window would show for a
// recording played in place of the microphone (Testing/HandsFreeCheck.swift). Prints one line for each thing that happens.
if let i = CommandLine.arguments.firstIndex(of: "--check-hands-free") {
    func value(_ flag: String) -> String? {
        guard let k = CommandLine.arguments.firstIndex(of: flag), k + 1 < CommandLine.arguments.count else { return nil }
        return CommandLine.arguments[k + 1]
    }
    func sound(_ path: String?) -> [Float]? { path.flatMap { try? SpeechModule.loadAudio(contentsOf: URL(fileURLWithPath: $0)) } }
    guard let played = sound(value("--check-hands-free")), let model = value("--model").flatMap({ SpeechModule.describeModel(atPath: $0) }) else {
        print("needs a sound file and --model <file>")
        exit(2)
    }
    NSApplication.shared.setActivationPolicy(.prohibited)      // no Dock icon, never in front
    let screen = ControlModule.makeScreenReader(), own = sound(value("--own"))
    let deps = AppDependencies(
        permissions: ControlModule.makePermissions(), recorder: SpeechModule.makeRecorder(), speechScanner: SpeechModule.makeScanner(),
        makeSpeechEngine: { SpeechModule.makeEngine(for: $0) }, speechCatalog: [], downloader: SpeechModule.makeDownloader(),
        appleSpeechModel: { nil }, llmScanner: BrainModule.makeLLMScanner(), makeLLMClient: { BrainModule.makeClient(for: $0) },
        puller: BrainModule.makePuller(),
        agent: BrainModule.makeAgent(screen: screen, executor: ControlModule.makeExecutor(), settings: Settings.shared),
        inputGuard: ControlModule.makeInputGuard(), screen: screen,
        makeListener: { SpeechModule.makeListener(playing: played, own: own) }, voice: SpeechModule.voiceMatcher)
    let lines = HandsFreeCheck.run(deps: deps, model: model, seconds: Double(played.count) / 16_000 + 3,
                                   mine: sound(value("--mine")), wake: value("--wake"), speaking: value("--speaking"))
    print(lines.joined(separator: "\n"))
    SpeechModule.prepareForExit()
    exit(0)
}
#endif

// --ask-screen-recording: a short-lived copy that only asks for Screen Recording. macOS shows its
// prompt once per running process, so after a closed or refused prompt the app starts this fresh
// process to ask again (Permissions.askScreenRecordingInFreshProcess); macOS counts the request as
// VeloDive's. It waits while the prompt is up, and ends when access is given, VeloDive quits, or
// after two minutes.
if CommandLine.arguments.contains("--ask-screen-recording") {
    _ = CGRequestScreenCaptureAccess()
    let end = Date().addingTimeInterval(120)
    while Date() < end, !CGPreflightScreenCaptureAccess(), getppid() != 1 {
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
    }
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)     // Dock icon + menu bar item; clicking the Dock icon opens Settings / the setup guide
installMainMenu()
let delegate = AppDelegate()          // NSApplication.delegate is weak: keep a strong reference here
app.delegate = delegate
app.run()
