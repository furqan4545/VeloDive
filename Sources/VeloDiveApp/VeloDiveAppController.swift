// VeloDiveAppController: the app's one coordinator. It owns the talk/act state machine and the
// UI (menu bar item, HUD, Command panel, Onboarding, Settings) and talks to the rest of
// VeloDive only through AppDependencies (protocols) and Settings.
//
// Split by job across files:
//   VeloDiveAppController.swift   – public API, startup, lifecycle, menu wiring
//   Controller/ModelSetup.swift – speech models + engine, local LLMs, downloads, pulls
//   Controller/TalkFlow.swift   – talk key down/up, transcription, barge-in, stop
//   Controller/AgentRunner.swift – running requests, agent events, confirmations
//   Controller/HandsFree.swift  – hands-free listening (always-open mic, wake word, barge-in)
//   UI/AICursor.swift           – the ring that shows where VeloDive is about to act
//
// Startup never blocks: the menu bar item appears first, scans run in the background.

import AppKit
import Carbon
import VeloDiveShared

public final class VeloDiveAppController: NSObject {
    let deps: AppDependencies
    let settings: Settings
    let store = ModelStore()

    // UI
    lazy var hud = HUDController()
    var statusMenu: StatusMenuController?
    var commandPanel: CommandPanelController?
    var onboarding: OnboardingWindowController?
    var settingsWindow: SettingsWindowController?
    var talkKeys: TalkKeys?
    let confirmKeys = ConfirmKeys()
    var cli: CLIChannel?
    var aiCursor: AICursorController?
    /// The pictures the AI is given, for the HUD's "AI is viewing" row.
    var aiViewFeed: AIViewFeed?
    /// The thinking model's plan (VeloDivePlan), as a checklist in the HUD while acting.
    var planFeed: PlanFeed?
    /// Which model is doing what right now (VeloDiveModelRole), as a line in the HUD while acting.
    var roleFeed: ModelRoleFeed?

    // Speech
    var engine: SpeechEngine?
    /// The model `engine` has loaded (store.activeSpeech can be a model still loading).
    var engineModel: SpeechModelInfo?
    var engineGeneration = 0
    /// Audio held while the engine finishes loading (never dropped, unlike Freefall).
    var pendingSamples: (samples: [Float], generation: Int, answering: Bool)?
    /// The latest transcription still running, and on which engine.
    var activeTranscription: (token: Int, generation: Int, engine: SpeechEngine)?
    var transcriptionToken = 0
    var transcribeWatchdog: Timer?
    /// Engines replaced while the latest transcription was running on them. Engines drop the
    /// answer of a transcription they're unloaded under, so these go when it ends.
    var retiredEngines: [SpeechEngine] = []
    /// A transcription that finished while a newer talk press was being recorded: that press
    /// decides (new speech replaces it; a tap or a ⌥ shortcut hands it back).
    var heldTranscription: (() -> Void)?
    /// The words of heldTranscription: when the newer press brings speech too, they are not
    /// thrown away but go in front of it (the person paused and went on: CutOff.swift's case
    /// before any request started).
    var heldText: String?
    /// Words said in the press before this one, for the transcription of this generation.
    var talkPrefix: (generation: Int, text: String)?
    var downloadHandle: Cancellable?
    var downloadToken = 0
    var recorderPrepared = false

    // Local models
    var plannerClient: LLMClient?
    var visionClient: LLMClient?
    var lastWarmUp: Double = 0
    var lastLLMScan: Double = -1_000_000
    var pullHandle: Cancellable?
    /// Bumped by every new pull and by Cancel: late callbacks of an older pull are ignored.
    var pullToken = 0
    /// A finished download waiting for the scan that lists it (then VeloDive switches and says so).
    var pendingSwitch: (tag: String, name: String, scan: Int, role: ModelRole)?
    /// That download was asked for every step (the setup window): when it can see, it clicks too.
    var pendingEverything = false
    /// Downloading Muse Glimmer and Kinglet (LocalModelSetup.swift).
    var modelInstallProcesses: [LocalModel: Process] = [:]
    var modelInstallsCancelled: Set<LocalModel> = []
    /// No model on this Mac was at work when Glimmer's download began: the model in use then (it
    /// takes over when that is still so at the end).
    var glimmerTakesOverFrom: String??
    /// The person clicked Use for Glimmer: start it even with another llama.cpp server around.
    var glimmerAsked = false
    /// Its server is being ended before it starts again (modelFailed).
    var restartingGlimmer = false
    /// It was just downloaded: say when it is ready.
    var glimmerIsNew = false
    /// The online model that was at work when Glimmer was chosen, until Glimmer answers.
    var beforeGlimmer: (mode: String?, planner: String?, vision: String?)?
    /// Downloading the voice pack (VoicePackSetup.swift); bumped by each download and by Cancel.
    var voicePackCancellation: TransferCancellation?
    var voicePackToken = 0
    var llmScanGeneration = 0
    var switchNoteTimer: Timer?
    var ollamaPollTimer: Timer?

    // Talk and run state
    var phase: Phase = .idle { didSet { store.phase = phase; refreshStatus() } }
    var recording = false
    var talkSource: TalkKeys.Source?
    var answeringConfirmation = false
    var talkGeneration = 0
    var runID = 0
    var currentHeard: String?
    var currentStep: String?
    var lastSaid: String?
    /// The question this run ended with (shown until the person answers or 30 s pass).
    var lastAsked: String?
    /// What the voice says in place of it, and the same for a reply still to come (AgentEvent.aloud).
    var lastAloud: String?
    var nextAloud: String?
    /// Bumped by everything that makes the voice stop: a line still being written for it isn't said any more.
    var aloudID = 0
    /// What the voice is saying or said last (words only), and when it ended.
    var spoken = ""
    var spokenUntil = 0.0
    /// When "stop" ended it, while the person was still saying so.
    var readingStoppedAt = 0.0
    /// What a file says, above that question (AgentEvent.answered); nil = the run only asked, or said something.
    var lastAnswer: String?
    /// The files this run answers or asks about (AgentEvent.files); nil = it sent none.
    var currentFiles: FileList?
    /// The file "this one" means: the row the pointer is on, or was on a moment ago (Controller/FilePicks.swift).
    let pointing = FilePointing()
    /// The clarifying question on screen (or an answer with files under it: the next words are often about them)
    /// and from when until when it is open: the person's next words answer it, so one-word and yes/no answers count,
    /// and a press that brings no request gives the screen back to it.
    var openQuestion: (state: HUDState, since: Double, until: Double)?
    /// How long it stays on screen to be answered; it doesn't close while an answer is being typed.
    static let questionSeconds: Double = 120
    var questionIsOpen: Bool {
        guard let q = openQuestion else { return false }
        return nowMillis() < q.until
    }
    /// Hands-free hears the whole room: only in the first 30 s does a bare "yes" count as the answer. And only when
    /// something was asked: files under a result ask nothing, so what is said near them needs the wake word as ever.
    var questionIsFresh: Bool {
        guard let q = openQuestion, case .question = q.state else { return false }
        return nowMillis() < q.since + 30_000
    }

    /// Shows the open question again (after a cough, a tap or a press with nothing said).
    /// true when it did.
    @discardableResult
    func restoreOpenQuestion() -> Bool {
        guard questionIsOpen, let q = openQuestion, !recording, phase == .idle || phase == .finished else { return false }
        phase = .finished
        let left = max(2, (q.until - nowMillis()) / 1000)
        showHUD(q.state, hideAfter: left)
        return true
    }
    /// What this run did so far, step by step (shown when the brain gave no steps of its own).
    var trail: [String] = []
    /// The words of the step running now (it leaves the trail when it fails).
    var stepLabel = ""
    var lastFailure: String?
    var currentRunMode: ActMode = .background
    var runStartedAt: Double = 0
    var ignoreUserInputUntil: Double = 0
    var hudDelayTimer: Timer?
    /// Keys held alone with the mic not allowed: the reaction waits until they've settled.
    var deferredTalkDown: DispatchWorkItem?
    /// Keys held alone over a running request: 50 ms mic windows in a row loud enough to be
    /// speech; the request is cut off only once they add up (a ⌃fn← shortcut never does).
    var loudWindows = 0
    /// The mic's level while Teach VeloDive My Voice records (the read-along follows it).
    var teachLevel: Float = 0
    /// What the listening model heard so far while teaching (the read-along lines it up with
    /// the sentences), and the timer that transcribes the recording as it grows.
    var teachHeard = ""
    var teachTimer: Timer?
    var teachTranscribing = false
    var maxRecordTimer: Timer?
    var bargeInPending = false
    /// The current press already cancelled a running request (barge-in).
    var bargedIn = false
    /// Where the current request came from (velodive-cli requests are never spoken: TalkBack.swift).
    var currentOrigin: RequestOrigin = .voice
    /// velodive-cli send --speak: the next CLI request is spoken too.
    var cliSpeaks = false
    /// "On it" (Controller/Acknowledge.swift): the kind still to say once the brain understood,
    /// the last line said (never twice in a row), whether one is playing, and a reply waiting for it.
    var ackWaiting: Acknowledgement?
    var lastAcknowledgement: String?
    var acknowledging = false
    var replyAfterAcknowledgement: String?
    /// Hands-free: when speech last started, when the last phrase ended, and the last loud moment
    /// (the person may still be talking: "On it" would pause the mic over their words).
    var handsFreeSpeechAt: Double = 0
    var handsFreeUtteranceAt: Double = 0
    var handsFreeVoiceAt: Double = 0
    /// The online-model connect in progress (Sign in with ChatGPT, or a key check).
    var cloudConnect: Cancellable?

    // Hands-free (Controller/HandsFree.swift)
    var listener: ContinuousListening?
    /// Phrases waiting for the engine, oldest first (one transcription at a time).
    var handsFreeQueue: [[Float]] = []
    var handsFreeBusy = false
    /// Bumped by push to talk and stops: late hands-free transcriptions are dropped.
    var handsFreeGeneration = 0
    var handsFreeWatchdog: Timer?
    var handsFreeRetryScheduled = false
    /// The HUD shows hands-free "Listening" (the person's own words were understood; no phrase handled yet).
    var handsFreeShowsListening = false
    /// Counts phrases (a new one starts, or this one ends), so a look at an old one never opens the window.
    var handsFreePhrase = 0
    /// When the look now waiting for its answer began (0 = none), and no new one before then (slow speech model).
    var handsFreeLookAt: Double = 0
    var handsFreeNoLookUntil: Double = 0
    /// The last look at this phrase heard a voice that may be the person's (VoiceSoFar.perhaps).
    var handsFreePerhaps = false
    #if DEBUG
    /// HandsFreeCheck: told every state the window would show, in place of showing it.
    var hudTrace: ((HUDState) -> Void)?
    #endif
    var handsFreeQuietTimer: Timer?
    var handsFreeLastLoud: Double = 0
    var handsFreeListeningSince: Double = 0
    /// The wake word was said on its own: the next phrase until then needs no wake word.
    var handsFreeWakeArmedUntil: Double = 0
    /// An answer to VeloDive's question was taken without the wake word: the next one needs it.
    var handsFreeBypassUsed = false
    var handsFreeLastProblemAt: Double = -1_000_000
    /// Watches the mic while hands-free is wished on (the listener has no error callback).
    var handsFreeWatchTimer: Timer?
    var handsFreeStartedAt: Double = 0
    /// The microphone question is on screen for hands-free (ask once, not per settings echo).
    var handsFreeAskingForMic = false
    /// The room's level on the HUD's 0...1 meter scale (-1 = nothing heard yet).
    var handsFreeAmbientLevel: Float = -1
    /// The engine a hands-free transcription is running on (it can't be unloaded under it).
    var handsFreeEngineInUse: (token: Int, engine: SpeechEngine)?
    var handsFreeTranscribeToken = 0

    // Confirmation
    var pendingConfirmation: ((Bool) -> Void)?
    var confirmationPrompt = ""
    var confirmationShownAt: Double = 0
    var confirmationRemaining: Double = 15
    var confirmationTimer: Timer?

    private var observers: [NSObjectProtocol] = []

    public init(deps: AppDependencies, settings: Settings) {
        self.deps = deps
        self.settings = settings
        super.init()
    }

    /// Extra top-level entries for status.json (--allow-cli), from modules VeloDiveApp can't
    /// import (main.swift adds the live screen stream's state). Called on the main thread.
    public var statusExtras: (() -> [String: Any])?

    /// The models Settings › AI Model offers to download, switch to and compare (the Brain module's
    /// catalog, mapped in main.swift). Call before start(); an empty list keeps the built-in one.
    public func setModelCatalog(_ choices: [ModelChoice]) {
        store.modelCatalog = choices.isEmpty ? ModelChoice.builtIn : choices
    }

    /// Call from applicationDidFinishLaunching.
    ///   --render-ui <dir>  render every screen to PNGs (light + dark) and exit
    ///   --allow-cli        listen for the DistributedNotificationCenter test channel
    ///   --onboarding       show the setup guide even when it was finished before
    public func start(arguments: [String]) {
        if let i = arguments.firstIndex(of: "--render-ui") {
            let dir = i + 1 < arguments.count ? arguments[i + 1] : FileManager.default.currentDirectoryPath + "/velodive-ui"
            let count = UIRenderer.renderAll(to: URL(fileURLWithPath: dir, isDirectory: true))
            Log.info("rendered \(count) PNGs to \(dir)", "render")
            // Let the log line flush, then exit without touching any real dependency.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { exit(0) }
            return
        }
        if runModelInstallCheck(arguments) { return }

        let t0 = nowMillis()
        Log.info("VeloDive starting on macOS \(ProcessInfo.processInfo.operatingSystemVersionString)", "app")

        // 1. Models in the background first (scans never touch the main thread).
        store.catalog = deps.speechCatalog
        store.modelStats = ModelRunStats.load(settings.defaults)
        store.roleStats = ModelRunStats.loadRoles(settings.defaults)
        startSpeechSetup()
        startLLMSetup()
        resumeLocalModelInstalls()

        // 2. Menu bar item at once (~19 ms of one-time system setup on first use).
        statusMenu = StatusMenuController(controller: self)
        installAppMenuItems()
        observeSettingsAndLifecycle()
        refreshStatus()

        // Each later step runs on its own main-queue turn so no single block is long.
        // 3. Keys and the stop switch (first Carbon handler + event monitors: ~9 ms once).
        DispatchQueue.main.async { [weak self] in
            self?.setupTalkKeys()
            self?.setupInputGuard()
        }
        // 4. Recorder ready for a fast first press (only once the mic is allowed: no prompt at launch),
        //    and hands-free listening back on if it was on (again only when the mic is allowed).
        DispatchQueue.main.async { [weak self] in
            self?.prepareRecorderIfAllowed()
            self?.restoreHandsFree()
        }
        // 5. The voice for spoken replies, loaded in the background (TalkBack.swift).
        DispatchQueue.main.async { [weak self] in self?.setUpTalkBack() }
        DispatchQueue.main.async { [weak self] in self?.setUpCloud() }
        // The voice engine for Only Listen to My Voice: where it stands, and (feature on, engine missing: a copy
        // updated from one that had it inside) its download a little after launch (VoicePackSetup.swift).
        DispatchQueue.main.async { [weak self] in
            self?.refreshVoicePack()
            guard self?.settings.voiceOnlyMine == true else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self = self, self.settings.voiceOnlyMine else { return }
                self.ensureVoicePack()
            }
        }
        // The ring that shows where VeloDive acts (click-through, never takes focus).
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let cursor = AICursorController()
            cursor.isEnabled = { [weak self] in self?.settings.showHUD ?? false }
            cursor.start()
            self.aiCursor = cursor
            // What the AI sees, as a small picture in the HUD while it acts.
            let feed = AIViewFeed()
            feed.onChange = { [weak self] picture in self?.hud.setAIView(picture) }
            feed.start()
            self.aiViewFeed = feed
            // The plan's steps, as a checklist under the step line while it acts.
            let plans = PlanFeed()
            plans.accepts = { [weak self] in self?.phase == .acting || self?.phase == .confirming }
            plans.onChange = { [weak self] plan in
                self?.hud.setPlan(plan)
                if let p = plan { Log.info("plan: step \(min(p.current + 1, p.steps.count)) of \(p.steps.count)", "hud") }
            }
            plans.start()
            self.planFeed = plans
            // "Planning with qwen4…" / "Clicking with Qwen3.5-4B" under the step while it acts.
            let roles = ModelRoleFeed()
            roles.accepts = { [weak self] in self?.phase == .acting || self?.phase == .confirming }
            roles.nameFor = { [weak self] raw in
                guard let s = self?.store else { return raw }
                return ModelRoles.name(forModelNamed: raw, models: [s.planner, s.vision].compactMap { $0 } + (s.llmReport?.models ?? []), catalog: s.modelCatalog)
            }
            roles.onChange = { [weak self] note in
                self?.hud.setRole(note)
                if let n = note { Log.info("model at work: \(n.line)", "hud") }
            }
            roles.start()
            self.roleFeed = roles
        }
        // 5. Windows people asked for. Without Microphone, Accessibility and Screen Recording
        // VeloDive can't work: the setup window asks for them first, and nothing else opens
        // (the user, 22 Dec 2026, after a new signature dropped Accessibility).
        let needsPermissions = settings.onboardingDone && missingRequiredPermission
        let wantsOnboarding = !settings.onboardingDone || arguments.contains("--onboarding") || needsPermissions
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if arguments.contains("--allow-cli") {
                let channel = CLIChannel(controller: self)
                channel.start()
                self.cli = channel
            }
            if wantsOnboarding { self.showOnboarding(permissionsOnly: needsPermissions && !arguments.contains("--onboarding")) }
        }
        // 6. At idle: build the HUD and the Command panel so the first press is instant.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self, !self.recording else { return }
            self.hud.prewarm(isBusy: { [weak self] in self?.recording ?? true || self?.phase != .idle })
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self = self, self.commandPanel == nil else { return }
            self.makeCommandPanel()
        }
        // 7. Updates (Updates/Updater.swift): the first check 10 s from now, then hourly and after wake.
        DispatchQueue.main.async { [weak self] in self?.startUpdater() }
        Log.info("start() returned in \(Int(nowMillis() - t0)) ms", "app")
    }

    // MARK: - Updates

    /// Busy for the updater: listening, transcribing, acting on a request or asking about one, or learning the
    /// person's voice. The update alert doesn't appear by itself then, and the restart after an update waits.
    var isWorkingForUpdater: Bool {
        if recording || handsFreeBusy || store.voiceTeaching { return true }
        switch phase {
        case .listening, .transcribing, .acting, .confirming: return true
        case .idle, .finished: return false
        }
    }

    /// What a restart would stop, one sentence each, for the updater's question before it restarts VeloDive.
    var workARestartWouldStop: [String] {
        var lines: [String] = []
        if store.download != nil { lines.append("A listening model is downloading.") }
        if let pull = store.pull, pull.active { lines.append("\(pull.name) is downloading.") }
        for m in LocalModel.allCases where store.modelInstalls[m]?.active == true { lines.append("\(m.name) is downloading.") }
        if store.voiceTrainProgress != nil { lines.append("VeloDive is learning your voice.") }
        if store.voicePack.isBusy { lines.append("The voice engine for Only Listen to My Voice is downloading.") }
        return lines
    }

    private func startUpdater() {
        let updater = Updater.shared
        updater.isWorking = { [weak self] in self?.isWorkingForUpdater ?? false }
        updater.unsavedWork = { [weak self] in self?.workARestartWouldStop ?? [] }
        observers.append(NotificationCenter.default.addObserver(forName: Updater.didChange, object: updater, queue: .main) { [weak self] _ in
            self?.statusMenu?.refresh()
        })
        updater.start()
        statusMenu?.refresh()
    }

    // MARK: - Setup

    func setupTalkKeys() {
        let keys = TalkKeys(settings: settings, store: store, permissions: deps.permissions)
        keys.onTalkDown = { [weak self] src in self?.talkDown(src) }
        keys.onTalkUp = { [weak self] src in self?.talkUp(src) }
        keys.onTalkCancel = { [weak self] in self?.talkCancelled() }
        keys.onCommandPanel = { [weak self] in self?.showCommandPanel() }
        keys.onHandsFree = { [weak self] in self?.toggleHandsFree(source: "\(KeyCombo.handsFree.display)") }
        keys.apply()
        talkKeys = keys
    }

    func setupInputGuard() {
        deps.inputGuard.onKill = { [weak self] in self?.handleKill() }
        deps.inputGuard.onUserInput = { [weak self] in self?.handleUserInput() }
        deps.inputGuard.start()
    }

    func prepareRecorderIfAllowed() {
        guard !recorderPrepared, deps.permissions.state(.microphone) == .granted else { return }
        recorderPrepared = true
        let t0 = nowMillis()
        deps.recorder.prepare()
        Log.info("recorder prepared in \(Int(nowMillis() - t0)) ms", "speech")
    }

    private func observeSettingsAndLifecycle() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: Settings.changed, object: settings, queue: .main) { [weak self] n in
            guard let self = self, let key = n.userInfo?["key"] as? String else { return }
            switch key {
            case Settings.Key.talkTrigger, Settings.Key.hotKeyCode, Settings.Key.hotKeyModifiers:
                // Coalesce the code + modifiers pair written together by the recorder.
                DispatchQueue.main.async { self.talkKeys?.apply() }
            case Settings.Key.useVisionFallback:
                self.applyAgentModels()
            case Settings.Key.handsFree:
                // Coalesced: the menu, Settings, ⌃⌥H and the CLI all just write the wish.
                DispatchQueue.main.async { self.applyHandsFree() }
            case Settings.Key.talkBack:
                self.talkBackSettingChanged()
            case Settings.Key.voiceOnlyMine:
                // Turned on anywhere (Settings, the setup window, the CLI): the voice engine comes first.
                if self.settings.voiceOnlyMine { self.ensureVoicePack() }
            case Settings.Key.talkBackVoice, Settings.Key.talkBackAcknowledge:
                // Only the "On it" lines (useReplyVoice writes the voice before turning talk-back
                // on: the full change would stop the voice sample it is about to play).
                self.store.replyVoice = self.talkBackOn ? self.settings.talkBackVoice : nil
                self.prepareAcknowledgements()
            default:
                break
            }
            self.statusMenu?.refresh()
        })
        observers.append(nc.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            self?.shutdown()
        })
        observers.append(nc.addObserver(forName: ModelStore.changed, object: store, queue: .main) { [weak self] _ in
            self?.statusMenu?.refresh()
        })
        // Opening VeloDive again from Finder or Spotlight shows Settings (or the setup guide):
        // the menu bar item can be hidden by the notch or other extras (the-menu-bar.md ›
        // "Avoid relying on the presence of menu bar extras").
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleReopen(_:withReply:)),
                                                     forEventClass: AEEventClass(kCoreEventClass),
                                                     andEventID: AEEventID(kAEReopenApplication))
    }

    @objc private func handleReopen(_ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor) {
        if !settings.onboardingDone { showOnboarding() }
        else if missingRequiredPermission { showOnboarding(permissionsOnly: true) }
        else { showSettings(nil) }
    }

    private func shutdown() {
        talkKeys?.stop()
        confirmKeys.disable()
        deps.inputGuard.stop()
        if recording { _ = deps.recorder.stop(); recording = false }
        stopHandsFreeForQuit()
        for m in modelInstallProcesses.keys { stopLocalModelInstall(m) }
        deps.speaker?.shutdown()
        aiCursor?.stop()
        aiViewFeed?.stop()
        planFeed?.stop()
        roleFeed?.stop()
        pendingConfirmation?(false)
        pendingConfirmation = nil
        deps.agent.cancel()
        // Quitting is not "Cancel": leave the download's .part file so the next try resumes
        // (HTTP Range) instead of starting from zero. DownloadJob.cancel() would delete it;
        // the transfer simply ends with the process (its late callbacks are ignored).
        downloadToken += 1
        pullHandle?.cancel()
        cli?.stop()
        Log.info("VeloDive quit", "app")
    }

    /// Adds Check for Updates…, Settings… (⌘,) and the setup guide to the app menu that main.swift
    /// installed, so ⌘, works whenever a VeloDive window is in front.
    private func installAppMenuItems() {
        guard let appMenu = NSApp.mainMenu?.items.first?.submenu else { return }
        if appMenu.items.contains(where: { $0.action == #selector(showSettings(_:)) }) { return }
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(showSettings(_:)), keyEquivalent: ",")
        settingsItem.target = self
        let guide = NSMenuItem(title: "Setup Guide…", action: #selector(showSetupGuide(_:)), keyEquivalent: "")
        guide.target = self
        // About VeloDive / Check for Updates… / — / Settings… / Setup Guide… / — / Hide / — / Quit
        // (the app menu enables its items itself: UpdateMenuTarget dims Check for Updates… while one runs)
        var at = 0
        if appMenu.items.first?.title.hasPrefix("About") == true {
            appMenu.insertItem(UpdateMenu.checkItem(), at: 1)
            at = appMenu.items.count > 2 && appMenu.items[2].isSeparatorItem ? 3 : 2
        }
        appMenu.insertItem(NSMenuItem.separator(), at: at)
        appMenu.insertItem(guide, at: at)
        appMenu.insertItem(settingsItem, at: at)
    }

    // MARK: - Windows

    @objc func showSettings(_ sender: Any?) { showSettings(pane: nil) }

    func showSettings(pane: SettingsPane?) {
        if missingRequiredPermission {
            showOnboarding(permissionsOnly: settings.onboardingDone)
            return
        }
        if settingsWindow == nil { settingsWindow = SettingsWindowController(model: self) }
        settingsWindow?.show(pane: pane)
    }

    @objc func showSetupGuide(_ sender: Any?) { showOnboarding() }

    /// Microphone, Accessibility and Screen Recording: VeloDive can't work without any of them.
    var missingRequiredPermission: Bool {
        [Permission.microphone, .accessibility, .screenRecording].contains { deps.permissions.state($0) != .granted }
    }

    func showOnboarding() { showOnboarding(permissionsOnly: false) }

    /// The setup window; `permissionsOnly`: just its permissions step (setup is done, but a
    /// permission is missing), with Done instead of the other steps.
    func showOnboarding(permissionsOnly: Bool) {
        if let o = onboarding, o.permissionsOnly && !permissionsOnly { o.close(); onboarding = nil }
        if onboarding == nil {
            let w = OnboardingWindowController(model: self, permissionsOnly: permissionsOnly)
            w.onClose = { [weak self] in self?.onboarding = nil }
            onboarding = w
        }
        onboarding?.show()
    }

    // MARK: - Status

    /// One plain line for the menu: what VeloDive is doing, or what it needs.
    func refreshStatus() {
        let line: String
        switch phase {
        case .listening: line = answeringConfirmation ? "Listening for yes or no" : "Listening"
        case .transcribing: line = "Transcribing"
        case .acting: line = currentStep ?? "Working"
        case .confirming: line = "Waiting for your answer"
        case .idle, .finished:
            switch store.engineState {
            case .loading: line = "Loading voice model…"
            case .failed: line = "Voice model didn't load"
            case .none: line = store.speechScan == .done ? "Voice model needed" : "Looking for voice models…"
            case .ready: line = store.handsFreeListening ? "Listening hands-free" : "Ready"
            }
        }
        store.statusLine = line
        statusMenu?.setBusy(phase == .listening || phase == .transcribing || phase == .acting || phase == .confirming)
    }
}
