// One shared, main-thread-only record of what VeloDive found and chose: speech models,
// the engine, the download in progress, local LLMs, the Ollama pull, talk-key status.
// Onboarding, Settings, the status menu and the controller all read this one store, so
// there is only ever one download at a time (Freefall had one installer per window and
// could run two downloads at once — study app-shell.json).
//
// Views observe `ModelStore.changed`. Changes are coalesced to one post per run-loop turn.

import Foundation
import VeloDiveShared

final class ModelStore {
    static let changed = Notification.Name("VeloDiveModelStoreChanged")

    enum ScanState: Equatable { case notStarted, scanning, done }
    enum EngineState: Equatable { case none, loading, ready, failed(String) }

    struct Download: Equatable {
        var option: SpeechDownloadOption
        var fraction: Double
        var received: Int64
        var total: Int64
    }

    struct Pull: Equatable {
        var tag: String
        var name: String
        var status: String
        var fraction: Double
        var finished: Bool
        var error: String?

        /// Downloading right now (not finished, not failed).
        var active: Bool { !finished && error == nil }

        /// "1.2 of 3.3 GB · 45%" while bytes arrive, else the plain status ("Checking the
        /// download…"). From ModelPuller's "Downloading 1.2 GB of 3.3 GB".
        var caption: String {
            let pct = "\(Int((max(0, min(1, fraction)) * 100).rounded(.down)))%"
            let words = status.split(separator: " ").map(String.init)
            if words.count == 6, words[0] == "Downloading", words[2] == "GB", words[3] == "of", words[5] == "GB",
               Double(words[1]) != nil, Double(words[4]) != nil {
                return "\(words[1]) of \(words[4]) GB · \(pct)"
            }
            switch status {
            case "Starting…", "Starting download", "Downloading": return fraction > 0 ? "Downloading · \(pct)" : "Starting download…"
            case "Checking the download": return "Checking the download…"
            case "Saving": return "Saving…"
            case "Ready", "Downloaded": return "Downloaded"
            default: return fraction > 0 ? "\(status) · \(pct)" : status
            }
        }
    }

    // MARK: Speech
    var speechScan: ScanState = .notStarted { didSet { notify() } }
    var speechModels: [SpeechModelInfo] = [] { didSet { notify() } }
    var appleModel: SpeechModelInfo? { didSet { notify() } }
    var activeSpeech: SpeechModelInfo? { didSet { notify() } }
    var engineState: EngineState = .none { didSet { notify() } }
    var catalog: [SpeechDownloadOption] = [] { didSet { notify() } }
    var download: Download? { didSet { notify() } }
    /// Last download failure: option id → message.
    var downloadError: (id: String, message: String)? { didSet { notify() } }
    /// Last model that failed to load while another one kept working: model id → message.
    var speechLoadError: (id: String, message: String)? { didSet { notify() } }
    /// VeloDive's own speech engine (transcribe.cpp) can run here. False on macOS 10.15 or when
    /// its libraries are missing: then downloaded models could never run, so none are offered.
    var speechEngineAvailable = true { didSet { notify() } }

    // MARK: Local LLMs
    var llmScan: ScanState = .notStarted { didSet { notify() } }
    var llmReport: LLMScanReport? { didSet { notify() } }
    var planner: LLMModelInfo? { didSet { notify() } }
    var vision: LLMModelInfo? { didSet { notify() } }
    var pull: Pull? { didSet { notify() } }
    /// A download is running or switching over (only a failed one leaves room for another).
    var pullBusy: Bool { pull != nil && pull?.error == nil }
    var startingOllama = false { didSet { notify() } }
    /// VeloDive started Muse Glimmer's server and waits for it to answer (ModelSetup).
    var startingGlimmer = false { didSet { if startingGlimmer != oldValue { notify() } } }
    /// When a start of Glimmer's server last failed (nowMillis); no new start for 10 minutes.
    var glimmerGaveUpAt: Double = -1e12 { didSet { if glimmerGaveUpAt != oldValue { notify() } } }
    /// The two models VeloDive downloads itself, Muse Glimmer and Kinglet (LocalModelSetup.swift):
    /// which are on this Mac, what a stopped download left, and the downloads running now.
    /// A model at work can look at the screen (Kinglet can't).
    var seesScreen: Bool { [planner, vision].contains { $0?.vision == true } }
    var localModels: Set<LocalModel> = [] { didSet { if localModels != oldValue { notify() } } }
    var modelParts: [LocalModel: Int64] = [:] { didSet { if modelParts != oldValue { notify() } } }
    var modelInstalls: [LocalModel: ModelInstall] = [:] { didSet { if modelInstalls != oldValue { notify() } } }
    /// Kinglet's helper stopped by itself: everything goes to the big model until it answers again.
    var kingletFailed = false { didSet { if kingletFailed != oldValue { notify() } } }
    /// This Mac's memory in bytes: which models fit.
    var memory = ProcessInfo.processInfo.physicalMemory
    struct ModelInstall: Equatable {
        var step = 0
        var text = "Starting…"
        var got: Int64 = 0, total: Int64 = 0
        /// The site it can't reach; it keeps trying.
        var waitingFor: String?
        var error: String?
        var active: Bool { error == nil }
        /// The download step only; getting the engine and finishing have no size to show.
        var fraction: Double? { step == 2 && total > 0 ? max(0, min(1, Double(got) / Double(total))) : nil }
        /// "8.1 of 19.3 GB · 42%"
        var caption: String {
            if let site = waitingFor { return "Can't reach \(site). Trying again…" }
            guard let f = fraction else { return text }
            return String(format: "%.1f of %.1f GB · %d%%", Double(got) / 1e9, Double(total) / 1e9, Int(f * 100))
        }
    }
    /// Teach VeloDive My Voice is recording (Settings › General › Only listen to my voice).
    var voiceTeaching = false { didSet { notify() } }
    /// The voice check's last word for Settings: what it learned, or why it can't run.
    var voiceNote: String? { didSet { notify() } }
    /// The Caramel-2 voice for spoken replies is installed (TalkBack.swift).
    var talkBackAvailable = false { didSet { if talkBackAvailable != oldValue { notify() } } }
    /// The voice replies are spoken in (ReplyVoice), nil when replies aren't spoken.
    var replyVoice: String? { didSet { if replyVoice != oldValue { notify() } } }
    /// The voice can run on this Mac (Apple silicon: it runs on MLX).
    var naturalVoicePossible = true
    /// VeloDive is talking now; sampleVoice: the voice whose sample is playing.
    var talking = false { didSet { if talking != oldValue { notify() } } }
    var sampleVoice: String? { didSet { if sampleVoice != oldValue { notify() } } }
    /// Installing the natural voice (NaturalVoiceSetup.swift).
    struct VoiceInstall: Equatable {
        var step = 0, steps = 4
        var text = "Starting…"
        var fraction: Double?   // the download step only
        var error: String?
        var active: Bool { error == nil }
    }
    var voiceInstall: VoiceInstall? { didSet { if voiceInstall != oldValue { notify() } } }
    /// Bring your own listening model (SpeechCustom.swift): what went wrong, and busy while a
    /// file is checked or a link is looked up.
    var customSpeechNote: String? { didSet { if customSpeechNote != oldValue { notify() } } }
    var customSpeechBusy = false { didSet { if customSpeechBusy != oldValue { notify() } } }
    /// Learning the voiceprint after Teach VeloDive My Voice: 0...1, nil when not learning.
    var voiceTrainProgress: Double? { didSet { if voiceTrainProgress != oldValue { notify() } } }
    /// The voice engine behind Only Listen to My Voice, a one-time download (VoicePackSetup.swift).
    struct VoicePackState: Equatable {
        enum Phase: Equatable {
            /// This copy can't download it (no pack pinned yet, no update key): why.
            case unavailable(String)
            case needed, downloading, installing
            case failed(String)
            case ready
        }
        var phase: Phase = .needed
        var received: Int64 = 0
        /// The download's size in bytes (the pinned length).
        var total: Int64 = 0
        var fraction: Double { total > 0 ? max(0, min(1, Double(received) / Double(total))) : 0 }
        var isReady: Bool { phase == .ready }
        var isBusy: Bool { phase == .downloading || phase == .installing }
        /// The phase without the byte counts, for the views' rebuild signatures.
        var key: String {
            switch phase {
            case .unavailable(let why): return "unavailable:\(why)"
            case .needed: return "needed:\(total)"
            case .downloading: return "downloading"
            case .installing: return "installing"
            case .failed(let why): return "failed:\(why)"
            case .ready: return "ready"
            }
        }
    }
    /// Filled from disk at start (VoicePackSetup.swift).
    var voicePack = VoicePackState() { didSet { if voicePack != oldValue { notify() } } }
    /// The models offered in Settings › AI Model (from main.swift, else ModelChoice.builtIn).
    var modelCatalog: [ModelChoice] = ModelChoice.builtIn { didSet { notify() } }
    /// "Your runs" per model name (see ModelStats.swift).
    var modelStats: [String: ModelRunStats] = [:] { didSet { notify() } }
    /// The same per job: "planner|<name>" / "clicker|<name>" (see ModelStats.swift).
    var roleStats: [String: ModelRunStats] = [:] { didSet { notify() } }
    /// "Now using Qwen3.5-4B" for a few seconds after a switch that followed a download.
    var switchNote: String? { didSet { if switchNote != oldValue { notify() } } }
    /// Online models: the provider being connected right now (browser sign-in or key check),
    /// and the last problem per provider, in words.
    var cloudBusy: CloudProvider? { didSet { notify() } }
    var cloudErrors: [CloudProvider: String] = [:] { didSet { notify() } }
    /// Bumped when Settings › AI Model's This Mac / Online choice changes (the views rebuild).
    var brainModeTick = 0 { didSet { notify() } }

    /// Installed models in use right now: the planner (what decides the steps) first.
    var activeModel: LLMModelInfo? { planner ?? vision }

    /// The model doing `role` (Planner = planner, Clicker = vision).
    func model(for role: ModelRole) -> LLMModelInfo? { role == .planner ? planner : vision }

    /// Installed models that can do `role`: the Clicker must see the screen; the Planner may be
    /// any model, models that can see first. The one in use is always listed.
    func candidates(for role: ModelRole) -> [LLMModelInfo] {
        let all = llmReport?.models ?? []
        var list = all.filter { $0.vision }
        if role == .planner { list += all.filter { !$0.vision } }
        if let current = model(for: role), !list.contains(where: { $0.id == current.id }) { list.insert(current, at: 0) }
        return list
    }

    /// The installed model a catalog entry matches, if any.
    func installed(_ c: ModelChoice) -> LLMModelInfo? {
        return llmReport?.models.first { c.matches($0) }
    }

    // MARK: Talk keys and live state
    /// How to talk right now, e.g. "Hold fn + ⌃ to talk".
    var talkHint = "Hold fn + ⌃ to talk" { didSet { notify() } }
    /// Short name of the talk key for sentences: "fn + ⌃" / "⌃⌥Space".
    var talkKeyName = "fn + ⌃" { didSet { notify() } }
    /// Plain-words problems with the talk keys (empty when all is well).
    var hotKeyProblems: [String] = [] { didSet { notify() } }
    /// Plain-words notes that aren't problems ("VeloDive uses ⌃⇧Space because …").
    var hotKeyNotes: [String] = [] { didSet { notify() } }
    /// The last thing VeloDive heard (for the "Try it" step).
    var lastHeard: String? { didSet { notify() } }

    // MARK: Hands-free
    /// This build has a hands-free listener (AppDependencies.makeListener != nil).
    var handsFreeAvailable = false { didSet { if handsFreeAvailable != oldValue { notify() } } }
    /// The hands-free microphone is open right now (Settings.handsFree is only the wish).
    var handsFreeListening = false { didSet { if handsFreeListening != oldValue { notify() } } }
    var phase: Phase = .idle { didSet { if phase != oldValue { notify() } } }
    /// One line for the menu: "Ready", "Listening", "Opening Safari", …
    var statusLine = "Starting…" { didSet { if statusLine != oldValue { notify() } } }

    /// True while an engine is usable for transcription.
    var voiceReady: Bool { engineState == .ready }

    private var pending = false

    /// Coalesces many property changes into one notification on the next main-queue turn.
    func notify() {
        if pending { return }
        pending = true
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.pending = false
            NotificationCenter.default.post(name: ModelStore.changed, object: self)
        }
    }
}

/// Everything the onboarding and settings views need: the store plus the actions they can
/// take. The controller implements it; --render-ui uses a fake.
/// Where the AI runs: models on this Mac, or an online account (Settings › AI Model's first choice).
enum BrainMode: String { case local, online }

protocol AppModel: AnyObject {
    var store: ModelStore { get }
    var settings: Settings { get }
    var permissions: PermissionChecking { get }

    func useSpeechModel(_ model: SpeechModelInfo)
    func startDownload(_ option: SpeechDownloadOption)
    func cancelDownload()
    func rescanSpeechModels()
    /// Your own listening model: a file on this Mac, or a Hugging Face link to one file.
    func chooseSpeechModelFile()
    func downloadSpeechModel(from link: String)

    func useLLMs(planner: LLMModelInfo?, vision: LLMModelInfo?)
    /// Switches an installed model in for the job it is good for (a model that can't see plans).
    func useModel(_ model: LLMModelInfo)
    /// Switches an installed model in for one job (the Clicker must see the screen).
    func useModel(_ model: LLMModelInfo, for role: ModelRole)
    func rescanLLMs()
    /// Downloads a catalog model with Ollama (live progress in the store), then gives it `role`.
    func downloadAndUse(_ choice: ModelChoice, for role: ModelRole)
    func cancelPull()
    /// The setup window's Use: this model plans, and clicks too when it can see the screen.
    func useForEverything(_ model: LLMModelInfo)
    /// Downloads any Ollama model by name (or "hf.co/user/repo:quant"), then uses it for every step.
    func downloadAndUseForEverything(_ choice: ModelChoice)
    func downloadOnly(_ choice: ModelChoice)
    /// Muse Glimmer and Kinglet: VeloDive downloads them itself, without Ollama (LocalModelSetup.swift).
    func installLocalModel(_ model: LocalModel)
    func cancelLocalModelInstall(_ model: LocalModel)
    /// Muse Glimmer does the longer jobs; its server is started when it isn't running.
    func useGlimmer()
    /// Kinglet's switch: short commands go to it, or everything goes to the big model.
    func setQuickPicks(_ on: Bool)
    /// Spoken replies in this voice (ReplyVoice), turned on.
    func useReplyVoice(_ voice: String)
    func playVoiceSample(_ voice: String)
    /// How loud VeloDive's voice is right now, 0...1.
    var voiceLevel: Float { get }
    /// The mic's level while teaching VeloDive your voice, 0...1.
    var teachLevel: Float { get }
    /// What the listening model has heard of the reading so far.
    var teachHeard: String { get }
    func stopSpeaking()
    /// Downloads and sets up the natural voice (Caramel-2, about 2.4 GB); progress in store.voiceInstall.
    func installNaturalVoice()
    func cancelNaturalVoiceInstall()
    func startOllama()

    func requestPermission(_ p: Permission)
    func openPermissionSettings(_ p: Permission)

    /// Re-registers talk keys after a settings change; returns nothing, problems land in the store.
    func talkKeysChanged()
    /// While recording a new shortcut, the old one must not fire.
    func setTalkKeysPaused(_ paused: Bool)
    func finishOnboarding()
    func showCommandPanel()

    /// What VeloDive remembers, in one line (Settings › General › Memory).
    var memoryStatus: String { get }
    /// Opens a readable copy of the memory.
    func showMemory()
    /// Forgets every request, the summary and the kept facts (the user already confirmed).
    func forgetMemory()
    /// Only listen to my voice: record the person reading for their voiceprint, stop and save
    /// it, or throw the voiceprint away (VoiceOnly.swift).
    func startTeachingVoice()
    func finishTeachingVoice()
    func forgetVoice()
    /// The voice engine for Only Listen to My Voice: download it once (progress in store.voicePack), or stop.
    func downloadVoicePack()
    func cancelVoicePackDownload()

    /// Online models (CloudSetup.swift). nil when this build has none.
    func cloudStatus(_ provider: CloudProvider) -> CloudStatus?
    /// "Claude Opus 5.5".
    func cloudName(_ model: LLMModelInfo) -> String
    /// Sign in with ChatGPT in the browser (differentAccount: not the one remembered); on success
    /// it plans and clicks.
    func connectChatGPT(differentAccount: Bool)
    /// Asks for an API key (Claude or OpenAI), checks it, and on success uses it.
    func askForCloudKey(_ provider: CloudProvider)
    /// Checks a key typed on the setup window's page, and on success uses it (no alert).
    func addCloudKey(_ key: String, for provider: CloudProvider)
    func cancelCloudConnect()
    func disconnectCloud(_ provider: CloudProvider)
    /// The provider's model plans and clicks.
    func useCloud(_ provider: CloudProvider)
    /// On this Mac or online: what Settings › AI Model shows, and which models work.
    var brainMode: BrainMode { get }
    func setBrainMode(_ mode: BrainMode)
    /// A searchable list of every model the provider offers (OpenRouter, DeepSeek).
    func chooseCloudModel(_ provider: CloudProvider)
}
