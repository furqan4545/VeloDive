// The shared contract every VeloDive module codes against.
// Rules (see docs/ARCHITECTURE.md): Swift 5 mode, no async/await / actors / Task
// (macOS 10.15 Intel has no back-deployed concurrency runtime in this toolchain),
// GCD + completion handlers only, AppKit only (no SwiftUI), every API newer than
// 10.15 behind `if #available`.
//
// Coordinates: "global points" everywhere = Quartz/CGEvent space: origin at the top-left
// of the main display, y grows downward, units are points (not pixels). AX frames are
// already in this space. Only AppKit window code converts to NSScreen's bottom-left space.

import Foundation
import CoreGraphics
import ApplicationServices

// MARK: - Small utilities

/// Anything that can be stopped. Calling cancel() twice is harmless.
public protocol Cancellable: AnyObject {
    func cancel()
}

/// A thread-safe cancel flag that can also run one handler on cancel.
public final class CancelToken: Cancellable {
    private let lock = NSLock()
    private var _cancelled = false
    private var handler: (() -> Void)?

    public init(onCancel: (() -> Void)? = nil) { handler = onCancel }

    public var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return _cancelled
    }

    public func setHandler(_ h: @escaping () -> Void) {
        lock.lock()
        if _cancelled { lock.unlock(); h(); return }
        handler = h
        lock.unlock()
    }

    public func cancel() {
        lock.lock()
        if _cancelled { lock.unlock(); return }
        _cancelled = true
        let h = handler
        handler = nil
        lock.unlock()
        h?()
    }
}

/// Monotonic milliseconds, for timing logs.
public func nowMillis() -> Double {
    return Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000
}

public struct VeloDiveError: Error, CustomStringConvertible, LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
    public var errorDescription: String? { message }
}

// MARK: - Speech

public enum SpeechModelFormat: String, Codable {
    case gguf          // transcribe.cpp GGUF (handy-computer, ggml-org) - runnable
    case ggmlBin       // legacy whisper.cpp ggml-*.bin - runnable by transcribe.cpp
    case onnx          // sherpa-onnx / onnx-asr - not runnable (reported only)
    case coreml        // WhisperKit / FluidAudio - not runnable
    case mlx           // MLX safetensors - not runnable
    case ctranslate2   // faster-whisper - not runnable
    case appleBuiltIn  // Apple's on-device speech (SFSpeechRecognizer) - fallback engine
    case unknown
}

/// A speech-to-text model found on disk (or Apple's built-in recognizer).
public struct SpeechModelInfo: Codable, Equatable {
    public var id: String            // stable id: the absolute path, or "apple:<locale>"
    public var name: String          // human name, e.g. "Parakeet 0.6B unified (English)"
    public var family: String        // "parakeet" | "whisper" | "moonshine" | "apple" | ...
    public var path: String          // absolute file path ("" for apple)
    public var sizeBytes: Int64
    public var format: SpeechModelFormat
    public var source: String        // where we found it: "VeloDive", "Hex app", "Hugging Face cache", ...
    public var runnable: Bool        // VeloDive can run it right now
    public var note: String?         // e.g. why it can't run, languages
    public var englishOnly: Bool?

    public init(id: String, name: String, family: String, path: String, sizeBytes: Int64,
                format: SpeechModelFormat, source: String, runnable: Bool,
                note: String? = nil, englishOnly: Bool? = nil) {
        self.id = id; self.name = name; self.family = family; self.path = path
        self.sizeBytes = sizeBytes; self.format = format; self.source = source
        self.runnable = runnable; self.note = note; self.englishOnly = englishOnly
    }
}

/// A model VeloDive offers to download when nothing usable is installed.
public struct SpeechDownloadOption: Equatable {
    public var id: String            // e.g. "parakeet-110m-q4"
    public var name: String          // "Parakeet Small"
    public var family: String
    public var url: URL
    public var fileName: String
    public var sizeBytes: Int64      // exact expected size, checked after download
    public var sha256: String?       // optional, checked when present
    public var blurb: String         // one plain sentence: languages, speed, size
    public var recommended: Bool

    public init(id: String, name: String, family: String, url: URL, fileName: String,
                sizeBytes: Int64, sha256: String?, blurb: String, recommended: Bool) {
        self.id = id; self.name = name; self.family = family; self.url = url
        self.fileName = fileName; self.sizeBytes = sizeBytes; self.sha256 = sha256
        self.blurb = blurb; self.recommended = recommended
    }
}

public protocol SpeechModelScanning: AnyObject {
    /// Finds speech models already on this Mac. Synchronous; call it off the main thread.
    /// Should finish in well under a second. Includes non-runnable finds (runnable == false).
    func scan() -> [SpeechModelInfo]
    /// The best runnable model from a scan, or nil.
    func best(from models: [SpeechModelInfo]) -> SpeechModelInfo?
    /// One model file the person picked: checked like a scan. nil when it isn't a speech model
    /// (a GGUF or whisper.cpp file). Synchronous; off the main thread. Added 21 Dec 2026.
    func describe(fileAt path: String) -> SpeechModelInfo?
}

extension SpeechModelScanning {
    public func describe(fileAt path: String) -> SpeechModelInfo? { nil }
}

public protocol SpeechEngine: AnyObject {
    var displayName: String { get }   // "transcribe.cpp (Metal)" or "Apple Speech (built in)"
    var isLoaded: Bool { get }
    /// Loads (and warms up) the model on a background queue. Completion on the main queue.
    func load(model: SpeechModelInfo, completion: @escaping (Result<Void, Error>) -> Void)
    /// 16 kHz mono Float32 samples in -1...1. Completion on the main queue.
    func transcribe(samples: [Float], completion: @escaping (Result<String, Error>) -> Void)
    func unload()
}

public protocol AudioCapturing: AnyObject {
    /// Mic level 0...1, about 20 times a second, on the main queue.
    var onLevel: ((Float) -> Void)? { get set }
    var isRunning: Bool { get }
    /// Optional: prepare the audio engine early so start() is quick.
    func prepare()
    func start() throws
    /// Stops and returns everything heard since start(), as 16 kHz mono Float32.
    func stop() -> [Float]
    /// Everything heard so far, without stopping (empty when not recording). Added 21 Dec 2026
    /// for the voice teaching read-along, which transcribes as you read.
    func snapshot() -> [Float]
}

extension AudioCapturing {
    public func snapshot() -> [Float] { [] }
}

public protocol ModelDownloading: AnyObject {
    /// Downloads into Paths.models with a .part file + rename, checks the size (and sha256
    /// when given). progress(fraction, receivedBytes, totalBytes) on the main queue.
    func download(_ option: SpeechDownloadOption,
                  progress: @escaping (Double, Int64, Int64) -> Void,
                  completion: @escaping (Result<SpeechModelInfo, Error>) -> Void) -> Cancellable
}

// MARK: - Local LLMs (planner + vision)

public enum LLMServerKind: String, Codable {
    case ollama, lmStudio, llamaCpp, jan, mlx, openAICompatible
    /// Online models (added 20 Dec 2026): Claude with an API key, OpenAI with an API key, and
    /// OpenAI through the person's own ChatGPT plan (Sign in with ChatGPT).
    case anthropic, openAI, chatGPT
    /// Online models through OpenRouter (any model) or DeepSeek's own API, with an API key
    /// (added 21 Dec 2026). Both speak OpenAI's chat-completions format.
    case openRouter, deepSeek

    /// True for the online kinds: what VeloDive sends them leaves this Mac.
    public var isCloud: Bool {
        switch self {
        case .anthropic, .openAI, .chatGPT, .openRouter, .deepSeek: return true
        default: return false
        }
    }
}

public struct LLMModelInfo: Codable, Equatable {
    public var server: LLMServerKind
    public var baseURL: String       // e.g. "http://127.0.0.1:11434"
    public var name: String          // e.g. "qwen4:35b-a3b"
    public var sizeBytes: Int64?
    public var vision: Bool          // from the server's capability data, never from the name
    public var tools: Bool
    public var thinking: Bool
    public var loaded: Bool?         // currently in memory, when the server tells us
    public var parameterSize: String?
    public var id: String { "\(server.rawValue):\(name)" }

    public init(server: LLMServerKind, baseURL: String, name: String, sizeBytes: Int64? = nil,
                vision: Bool, tools: Bool = false, thinking: Bool = false,
                loaded: Bool? = nil, parameterSize: String? = nil) {
        self.server = server; self.baseURL = baseURL; self.name = name; self.sizeBytes = sizeBytes
        self.vision = vision; self.tools = tools; self.thinking = thinking
        self.loaded = loaded; self.parameterSize = parameterSize
    }
}

extension LLMModelInfo {
    /// Meta's Muse Glimmer (1.5: a dense 30B that sees, served by llama-server on :9931). It always
    /// thinks: its levels are low, medium, high and xhigh (its default), and there is no "off".
    public var isMuseGlimmer: Bool { name.lowercased().contains("glimmer") }
    /// An online model (Claude, OpenAI, ChatGPT plan): the screenshots and words go to that company.
    public var isCloud: Bool { server.isCloud }
}

// MARK: - Online models (Claude, OpenAI, ChatGPT plan)

/// The ways to use an online model instead of a local one.
public enum CloudProvider: String, CaseIterable, Codable {
    /// Sign in with ChatGPT: requests use the person's own ChatGPT plan (OpenAI's official flow
    /// for apps, https://developers.openai.com/siwc).
    case chatGPT
    /// An OpenAI API key (billed to that OpenAI account).
    case openAI
    /// A Claude API key from platform.claude.com (billed to that Claude Console account). Claude's
    /// Pro/Max sign-in can't be used by other apps (Anthropic's terms), so there is no sign-in.
    case claude
    /// An OpenRouter API key (openrouter.ai): any model it offers, billed to that account.
    case openRouter
    /// A DeepSeek API key (platform.deepseek.com), billed to that account.
    case deepSeek

    public var serverKind: LLMServerKind {
        switch self {
        case .chatGPT: return .chatGPT
        case .openAI: return .openAI
        case .claude: return .anthropic
        case .openRouter: return .openRouter
        case .deepSeek: return .deepSeek
        }
    }

    public init?(serverKind: LLMServerKind) {
        switch serverKind {
        case .chatGPT: self = .chatGPT
        case .openAI: self = .openAI
        case .anthropic: self = .claude
        case .openRouter: self = .openRouter
        case .deepSeek: self = .deepSeek
        default: return nil
        }
    }

    /// "ChatGPT", "OpenAI", "Claude", "OpenRouter", "DeepSeek".
    public var title: String {
        switch self {
        case .chatGPT: return "ChatGPT"
        case .openAI: return "OpenAI"
        case .claude: return "Claude"
        case .openRouter: return "OpenRouter"
        case .deepSeek: return "DeepSeek"
        }
    }

    /// The company the screenshots and words go to (OpenRouter passes them on to the model's maker).
    public var company: String {
        switch self {
        case .claude: return "Anthropic"
        case .openRouter: return "OpenRouter"
        case .deepSeek: return "DeepSeek"
        default: return "OpenAI"
        }
    }

    /// Where its key comes from.
    public var keySite: String {
        switch self {
        case .claude: return "platform.claude.com"
        case .openRouter: return "openrouter.ai/keys"
        case .deepSeek: return "platform.deepseek.com"
        default: return "platform.openai.com"
        }
    }
}

public struct CloudStatus: Equatable {
    public var provider: CloudProvider
    public var connected: Bool
    /// The signed-in ChatGPT account's email, or the key's last 4 characters ("…a1B2").
    public var account: String?
    /// The models this account can use, best first (empty until listed).
    public var models: [LLMModelInfo]
    /// ChatGPT, signed out: the email of the account VeloDive was last set up for (the next sign-in
    /// offers it first).
    public var remembered: String?
    public init(provider: CloudProvider, connected: Bool, account: String?, models: [LLMModelInfo],
                remembered: String? = nil) {
        self.provider = provider; self.connected = connected; self.account = account; self.models = models
        self.remembered = remembered
    }
    /// The model VeloDive uses when this provider is chosen: the first one.
    public var defaultModel: LLMModelInfo? { models.first }
}

/// Connects online models (VeloDiveBrain's CloudAccounts). Credentials live in
/// ~/Library/Application Support/VeloDive/cloud-accounts.json, readable by this user only.
public protocol CloudConnecting: AnyObject {
    func status(_ provider: CloudProvider) -> CloudStatus
    /// Every connected provider's models (also appended to each LLM scan).
    var models: [LLMModelInfo] { get }
    /// A readable name: "Claude Opus 5.5", "GPT-6.2 Sol".
    func displayName(_ model: LLMModelInfo) -> String
    /// Checks an API key (Claude or OpenAI) by listing its models, then saves it. Main queue.
    /// Cancelled before the check ends: nothing is saved and completion isn't called.
    func addKey(_ key: String, for provider: CloudProvider,
                completion: @escaping (Result<CloudStatus, Error>) -> Void) -> Cancellable
    /// Sign in with ChatGPT: opens the browser (through `open`) and waits for the person to
    /// approve; then lists the models. Main queue. Cancel to stop waiting.
    /// differentAccount: set VeloDive up for another ChatGPT account than the one remembered.
    func signInChatGPT(differentAccount: Bool, open: @escaping (URL) -> Void,
                       completion: @escaping (Result<CloudStatus, Error>) -> Void) -> Cancellable
    /// Forgets the key or sign-in (off the main thread), then calls completion on the main queue:
    /// at once, or with waitForRevoke after OpenAI was told to end the ChatGPT sign-in too (at most
    /// ~10 s; the app doesn't wait, velodive-cli does before it exits).
    /// completion's value: whether OpenAI confirmed the ChatGPT sign-out (nil: nothing to tell
    /// OpenAI, or not waited for).
    func disconnect(_ provider: CloudProvider, waitForRevoke: Bool, completion: @escaping (Bool?) -> Void)
    /// Lists every connected provider's models again. Main queue, with the providers whose list
    /// failed and why.
    func refreshModels(completion: @escaping ([CloudProvider: String]) -> Void)
    /// Every model a connected provider offers (OpenRouter: hundreds), for a searchable picker;
    /// `models` above holds only the few shown in the menus.
    func catalog(_ provider: CloudProvider) -> [CloudModelEntry]
    /// Adds a model from the catalog to the provider's menus and returns it.
    func addModel(_ id: String, for provider: CloudProvider) -> LLMModelInfo?
}

public struct CloudModelEntry: Equatable {
    public var id: String
    public var name: String
    /// It takes pictures: it can be the Clicker (and plan from the screen).
    public var vision: Bool
    public init(id: String, name: String, vision: Bool) { self.id = id; self.name = name; self.vision = vision }
}

public struct LLMServerStatus: Equatable {
    public var kind: LLMServerKind
    public var baseURL: String
    public var running: Bool
    public var installedAppPath: String?   // e.g. /Applications/Ollama.app when not running
    public init(kind: LLMServerKind, baseURL: String, running: Bool, installedAppPath: String?) {
        self.kind = kind; self.baseURL = baseURL; self.running = running
        self.installedAppPath = installedAppPath
    }
}

public struct VisionSuggestion: Equatable {
    public var name: String          // "Qwen3.5 4B"
    public var ollamaTag: String     // "qwen3.5:4b"
    public var sizeBytes: Int64
    public var why: String           // one plain sentence
    public init(name: String, ollamaTag: String, sizeBytes: Int64, why: String) {
        self.name = name; self.ollamaTag = ollamaTag; self.sizeBytes = sizeBytes; self.why = why
    }
}

public struct LLMScanReport {
    public var servers: [LLMServerStatus]
    public var models: [LLMModelInfo]
    public var bestPlanner: LLMModelInfo?     // fastest good text model (may equal bestVision)
    public var bestVision: LLMModelInfo?      // best model that can see
    public var suggestions: [VisionSuggestion] // filled when bestVision == nil
    public init(servers: [LLMServerStatus], models: [LLMModelInfo], bestPlanner: LLMModelInfo?,
                bestVision: LLMModelInfo?, suggestions: [VisionSuggestion]) {
        self.servers = servers; self.models = models; self.bestPlanner = bestPlanner
        self.bestVision = bestVision; self.suggestions = suggestions
    }
}

public protocol LLMScanning: AnyObject {
    /// Probes local servers in parallel with short timeouts. Completion on the main queue.
    func scan(completion: @escaping (LLMScanReport) -> Void)
}

public struct ChatMessage {
    public enum Role: String { case system, user, assistant }
    public var role: Role
    public var text: String
    public var imagesJPEG: [Data]
    /// Text ahead of the pictures (OpenAIClient only): what stays the same from one request to the
    /// next, so a local server that keeps what it read doesn't read it again.
    public var lead: String
    public init(role: Role, text: String, imagesJPEG: [Data] = [], lead: String = "") {
        self.role = role; self.text = text; self.imagesJPEG = imagesJPEG; self.lead = lead
    }
}

public struct ChatOptions {
    public var temperature: Double = 0
    public var maxTokens: Int = 400
    public var numCtx: Int = 8192
    public var keepAlive: String = "30m"
    public var think: Bool = false
    /// With think: how hard to think, for models that take a level ("low", "high"; Ollama's
    /// /api/show thinking.values). Models that only take on/off treat a level as on.
    public var thinkLevel: String? = nil
    public var stop: [String] = []
    /// A thinking model's reasoning as it streams (think: true), on a background queue. The
    /// answer itself still arrives through onDelta.
    public var onThinking: ((String) -> Void)? = nil
    public init() {}
}

public struct LLMUsage {
    public var promptTokens: Int
    public var outputTokens: Int
    public var firstTokenMillis: Double   // from request start to first text
    public var totalMillis: Double
    public init(promptTokens: Int, outputTokens: Int, firstTokenMillis: Double, totalMillis: Double) {
        self.promptTokens = promptTokens; self.outputTokens = outputTokens
        self.firstTokenMillis = firstTokenMillis; self.totalMillis = totalMillis
    }
}

public protocol LLMClient: AnyObject {
    var model: LLMModelInfo { get }
    /// Streams text. onDelta is called on a background queue with each new piece of text,
    /// in order. completion is called exactly once (also on a background queue), after
    /// the last onDelta, unless the returned handle was cancelled first.
    func stream(messages: [ChatMessage], options: ChatOptions,
                onDelta: @escaping (String) -> Void,
                completion: @escaping (Result<LLMUsage, Error>) -> Void) -> Cancellable
    /// Loads the model into memory ahead of time (fire and forget).
    func warmUp()
}

public protocol ModelPulling: AnyObject {
    /// Pulls an Ollama model (POST /api/pull, streamed). progress on the main queue.
    func pull(tag: String, baseURL: String,
              progress: @escaping (String, Double) -> Void,
              completion: @escaping (Result<Void, Error>) -> Void) -> Cancellable
}

// MARK: - Screen (what the agent sees)

/// One accessibility element offered to the planner. `index` is what the model writes
/// as #N. `ax` lets the executor act on it without any coordinates.
public struct UIElement {
    public var index: Int
    public var role: String          // short role: "button", "textfield", "link", "menuitem", ...
    public var title: String         // best human label (title, description, placeholder, help)
    public var value: String?        // current value, truncated (never for secure fields)
    public var frame: CGRect         // global points
    public var enabled: Bool
    public var focused: Bool
    public var isSecure: Bool        // password field: never read or log its value
    public var context: String?      // "menu", "sheet", "dialog", "popover", "toolbar", ...
    public var pid: pid_t
    public var ax: AXUIElement?

    public init(index: Int, role: String, title: String, value: String?, frame: CGRect,
                enabled: Bool, focused: Bool, isSecure: Bool, context: String?,
                pid: pid_t, ax: AXUIElement?) {
        self.index = index; self.role = role; self.title = title; self.value = value
        self.frame = frame; self.enabled = enabled; self.focused = focused
        self.isSecure = isSecure; self.context = context; self.pid = pid; self.ax = ax
    }

    public var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }

    /// One compact prompt line: `#12 button "Send" @830,512 (in sheet)`.
    public var promptLine: String {
        var s = "#\(index) \(role)"
        if !title.isEmpty { s += " \"\(title)\"" }
        if let v = value, !v.isEmpty, !isSecure { s += " = \"\(v)\"" }
        s += " @\(Int(frame.midX)),\(Int(frame.midY))"
        if focused { s += " (focused)" }
        if !enabled { s += " (disabled)" }
        if let c = context { s += " (in \(c))" }
        return s
    }
}

public struct ScreenSnapshot {
    public var timestamp: Double          // nowMillis()
    public var appName: String
    public var bundleID: String?
    public var pid: pid_t
    public var windowTitle: String?
    public var windowFrame: CGRect?       // global points
    public var elements: [UIElement]      // capped (about 150), menus/sheets/dialogs first
    public var truncated: Bool            // more elements existed than were listed
    public var axAvailable: Bool          // false when Accessibility is not granted
    public var screenFrame: CGRect        // the display the window is on, global points
    public var readMillis: Double
    public var otherApps: [String]        // names of other running regular apps (for "switch to")

    public init(timestamp: Double, appName: String, bundleID: String?, pid: pid_t,
                windowTitle: String?, windowFrame: CGRect?, elements: [UIElement],
                truncated: Bool, axAvailable: Bool, screenFrame: CGRect, readMillis: Double,
                otherApps: [String]) {
        self.timestamp = timestamp; self.appName = appName; self.bundleID = bundleID
        self.pid = pid; self.windowTitle = windowTitle; self.windowFrame = windowFrame
        self.elements = elements; self.truncated = truncated; self.axAvailable = axAvailable
        self.screenFrame = screenFrame; self.readMillis = readMillis; self.otherApps = otherApps
    }

    public func element(_ index: Int) -> UIElement? {
        return elements.first { $0.index == index }
    }
}

/// A JPEG of part of the screen. `globalFrame` is the region it covers in global points,
/// so grid (0...1000) or pixel answers from a vision model map back exactly.
public struct Screenshot {
    public var jpeg: Data
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var globalFrame: CGRect
    public init(jpeg: Data, pixelWidth: Int, pixelHeight: Int, globalFrame: CGRect) {
        self.jpeg = jpeg; self.pixelWidth = pixelWidth; self.pixelHeight = pixelHeight
        self.globalFrame = globalFrame
    }

    /// Maps a 0...1000 grid point in this image to global points. Returns nil when out of range.
    public func globalPoint(gridX: Double, gridY: Double) -> CGPoint? {
        guard gridX >= 0, gridX <= 1000, gridY >= 0, gridY <= 1000 else { return nil }
        return CGPoint(x: globalFrame.minX + gridX / 1000 * globalFrame.width,
                       y: globalFrame.minY + gridY / 1000 * globalFrame.height)
    }

    /// Maps an image pixel to global points (through the pixel's centre). nil when off image.
    public func globalPoint(pixelX: Double, pixelY: Double) -> CGPoint? {
        guard pixelX >= 0, pixelY >= 0, pixelX < Double(pixelWidth), pixelY < Double(pixelHeight) else { return nil }
        return CGPoint(x: globalFrame.minX + (pixelX + 0.5) * globalFrame.width / Double(pixelWidth),
                       y: globalFrame.minY + (pixelY + 0.5) * globalFrame.height / Double(pixelHeight))
    }
}

public protocol ScreenReading: AnyObject {
    /// Reads the accessibility elements of the target app (frontmost app when nil).
    /// Must never block longer than about 400 ms total (per-call AX timeouts).
    /// Completion on the main queue.
    func snapshot(targetPID: pid_t?, completion: @escaping (ScreenSnapshot) -> Void)
    /// Screenshot of a region in global points (the target app's window, or the screen
    /// with the pointer when nil), long edge at most maxLongEdge pixels, JPEG ~0.7.
    /// nil when Screen Recording is not granted. Completion on the main queue.
    func screenshot(region: CGRect?, maxLongEdge: Int, completion: @escaping (Screenshot?) -> Void)
    /// Screenshot of one app's main/front window as the AI should see it, even when the window
    /// is BEHIND other windows (background mode): ScreenCaptureKit desktop-independent window
    /// capture on 12.3+, CGWindowListCreateImage(.optionIncludingWindow) before that. If the app
    /// has no window, the screen with the pointer. Should be served from a live frame cache when
    /// one is fresh (< 150 ms old and taken after the last action), so a turn rarely waits.
    /// nil when Screen Recording is not granted. Completion on the main queue.
    func windowScreenshot(pid: pid_t, maxLongEdge: Int, completion: @escaping (Screenshot?) -> Void)
}

public extension ScreenReading {
    /// Default for older conformers (fakes in tests): a plain screen-region capture.
    func windowScreenshot(pid: pid_t, maxLongEdge: Int, completion: @escaping (Screenshot?) -> Void) {
        screenshot(region: nil, maxLongEdge: maxLongEdge, completion: completion)
    }
}

// MARK: - Actions (the command language)

public enum MouseButton: String { case left, right }
public enum ScrollDirection: String { case up, down, left, right }

public enum SystemAction: String {
    case volumeUp, volumeDown, mute, playPause, nextTrack, previousTrack
    /// One way each: "mute" said twice must not turn the sound back on, nor "pause" start the music.
    case soundOff, soundOn, pause
    case screenshot          // saves a screenshot to the Desktop (like Shift-Cmd-3)
    case showDesktop, missionControl

    /// What the window says while it happens (never the bare name: "volumedown" was on screen, 22 Dec 2026).
    var humanDescription: String {
        switch self {
        case .volumeUp: return "Turning the volume up"
        case .volumeDown: return "Turning the volume down"
        case .mute: return "Switching the sound off or on"
        case .soundOff: return "Turning the sound off"
        case .soundOn: return "Turning the sound on"
        case .pause: return "Pausing"
        case .playPause: return "Pressing play/pause"
        case .nextTrack: return "Going to the next track"
        case .previousTrack: return "Going to the previous track"
        case .screenshot: return "Taking a screenshot"
        case .showDesktop: return "Showing the desktop"
        case .missionControl: return "Opening Mission Control"
        }
    }
}

/// A point the model gave: either a 0...1000 grid point on the last screenshot,
/// or global points (from an element centre or the user's pointer).
public enum PointSpec: Equatable {
    case grid(Double, Double)
    case global(Double, Double)
}

/// A shape VeloDive draws as one continuous stroke, in 0...1000 grid units on the last picture
/// (21 Dec 2026: drawing needs the mouse held down while it moves; a click can't draw).
public enum DrawShape: Equatable {
    case line(Double, Double, Double, Double)          // x1 y1 x2 y2
    case circle(Double, Double, Double)                // cx cy r (r in grid units across)
    case ellipse(Double, Double, Double, Double)       // cx cy rx ry
    case rect(Double, Double, Double, Double)          // x1 y1 x2 y2 (opposite corners)
    case curve([Double])                               // x1 y1 x2 y2 x3 y3 …: a smooth line through them
    case polyline([Double])                            // x1 y1 x2 y2 x3 y3 …: straight lines through them (corners stay sharp)

    public var name: String {
        switch self {
        case .line, .polyline: return "line"
        case .circle: return "circle"
        case .ellipse: return "ellipse"
        case .rect: return "rectangle"
        case .curve: return "curve"
        }
    }
}

/// The mouse button held down, moved while held, or let go (mousedown / mousemove / mouseup).
public enum MousePhase: String { case down, move, up }

/// Everything VeloDive can do. Instant commands and the planner both produce these.
public enum Action: Equatable {
    case open(String)                      // app name, bundle id, file path, or URL
    case switchTo(String)                  // bring an app to the front
    case quit(String)                      // quit an app by name
    case press(Int)                        // AXPress (or click) element #N
    case typeInto(Int, String)             // focus element #N and enter text
    case type(String)                      // type into whatever has keyboard focus
    case key(String)                       // "cmd+t", "enter", "esc", "cmd+shift+4"
    case click(PointSpec, MouseButton, Int) // point, button, click count
    case scroll(ScrollDirection, Int, Int?) // direction, amount (lines*), optional element #N
    case wait(Double)                      // seconds, capped at 5
    case look                              // ask for a screenshot next turn
    /// Up to 26 pictures from a folder or pattern (from the Nth), as one lettered picture the
    /// model sees next turn (VeloDiveControl/ContactSheet.swift). 22 Dec 2026.
    case lookFiles(String, Int)
    case say(String)                       // tell the user something (HUD)
    case system(SystemAction)
    case done(String?)
    /// Press at the first point, move through the rest without letting go, let go at the last
    /// (draw a stroke, move a slider, drag a file). Two or more points; through three or more the
    /// stroke is a smooth curve (draw line keeps sharp corners).
    case drag([PointSpec], MouseButton)
    /// A shape drawn as one stroke (VeloDive works out the path).
    case draw(DrawShape)
    /// One part of a stroke the model builds itself.
    case mouse(MousePhase, PointSpec)
    /// Watch the screen for this many seconds (at most 8): the next turn gets a picture of
    /// frames from those seconds, two a second, in one grid.
    case watch(Double)
    /// A zsh command line, run in the home folder (ShellGuard says what never runs; at most
    /// ShellGuard.timeoutSeconds). Its output comes back in the next turn. 21 Dec 2026.
    case shell(String)
    /// A menu command of the app in front by its path ("File › New Tab"): its keyboard shortcut when
    /// it has one, else the menu item is pressed. The quick path picks it (QuickPick.swift), never
    /// the big model. 22 Dec 2026.
    case menu(String)
    /// Finds files by name, kind, place and time in VeloDive's own list of files; the matches come back
    /// in the next turn. 23 Dec 2026 (VeloDiveFiles).
    case findFiles(String)
    /// Reads the text inside one file (PDF, Word, a scan …); it comes back in the next turn.
    case readFile(String)

    /// The actions that make one continuous job (a drawing): several may run in one turn.
    public var isContinuous: Bool {
        switch self {
        case .drag, .draw, .mouse: return true
        default: return false
        }
    }

    /// Short plain-English description for the HUD: "Opening Safari", "Pressing “Send”".
    public var humanDescription: String {
        switch self {
        case .open(let s): return "Opening \(s)"
        case .switchTo(let s): return "Switching to \(s)"
        case .quit(let s): return "Quitting \(s)"
        case .press(let n): return "Pressing #\(n)"
        case .typeInto(_, let t), .type(let t):
            return "Typing “\(t.trimmingCharacters(in: .newlines))”"
        case .key(let k): return "Pressing \(k)"
        case .click(_, let b, let n): return n > 1 ? "Double-clicking" : (b == .right ? "Right-clicking" : "Clicking")
        case .scroll(let d, _, _): return "Scrolling \(d.rawValue)"
        case .wait: return "Waiting"
        case .look: return "Looking at the screen"
        case .lookFiles(let s, _): return "Looking at the pictures in \((s as NSString).lastPathComponent)"
        case .say(let s): return s
        case .system(let a): return a.humanDescription
        case .done(let s): return s ?? "Done"
        case .drag: return "Dragging"
        case .draw(let shape): return "Drawing \(shape.name == "ellipse" ? "an" : "a") \(shape.name)"
        case .mouse(let p, _): return p == .down ? "Pressing the mouse" : (p == .up ? "Letting go of the mouse" : "Moving the mouse")
        case .watch(let s): return "Watching the screen for \(Int(s)) s"
        case .shell(let c):
            let one = c.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
            return "Running “\(one.count > 48 ? String(one.prefix(47)) + "…" : one)”"
        case .menu(let path): return path
        case .findFiles(let what): return "Looking for “\(what)”"
        case .readFile(let path): return "Reading \((path as NSString).lastPathComponent)"
        }
    }
}

public enum ActMode: String, Codable {
    case foreground   // real mouse and keyboard, apps come to the front
    case background   // accessibility actions and per-app events; the user's cursor never moves
}

public struct ActionContext {
    public var mode: ActMode
    public var snapshot: ScreenSnapshot?   // the element table #N refers to
    public var screenshot: Screenshot?     // the image grid points refer to
    public var targetPID: pid_t?           // app being worked in (background mode)
    public var dryRun: Bool                // describe, do not post anything
    /// A click goes straight to the real pointer (pressing the control another way changed nothing).
    public var realPointer = false
    public init(mode: ActMode, snapshot: ScreenSnapshot?, screenshot: Screenshot?,
                targetPID: pid_t?, dryRun: Bool, realPointer: Bool = false) {
        self.mode = mode; self.snapshot = snapshot; self.screenshot = screenshot
        self.targetPID = targetPID; self.dryRun = dryRun; self.realPointer = realPointer
    }
}

public struct ActionResult {
    public var ok: Bool
    public var message: String           // plain words, fed back to the planner on failure
    public var verified: Bool?           // true = read back / saw change; nil = not checked
    public var fallback: String?         // e.g. "moved the pointer for this click"
    public var newTargetPID: pid_t?      // e.g. the app that was opened
    public var millis: Double
    /// A pointer-free click (BackgroundClick) went to this app; whether it landed is judged on the
    /// next screen (an app that ignores those gets real clicks from then on).
    public var pointerFreePID: pid_t?
    /// A command line's output (stdout and stderr together, ShellGuard.clipOutput) and exit code.
    public var output: String?
    public var exitCode: Int32?
    /// A picture for the model's next turn (look <folder>: the lettered thumbnails), JPEG.
    public var image: Data?
    /// A press whose effect can still be on its way (the app was too busy to answer, or its window is
    /// a web page that asks a server first): not a sign that it did nothing.
    public var late = false
    /// What a command line did to the person's files, seen in the folders before and after it.
    public var changes: FileChanges?
    public init(ok: Bool, message: String, verified: Bool? = nil, fallback: String? = nil,
                newTargetPID: pid_t? = nil, millis: Double = 0, pointerFreePID: pid_t? = nil,
                output: String? = nil, exitCode: Int32? = nil, image: Data? = nil) {
        self.ok = ok; self.message = message; self.verified = verified
        self.fallback = fallback; self.newTargetPID = newTargetPID; self.millis = millis
        self.pointerFreePID = pointerFreePID
        self.output = output; self.exitCode = exitCode; self.image = image
    }
}

public protocol ActionExecuting: AnyObject {
    /// Runs one action on the executor's own serial queue (never the main thread).
    /// Completion on the main queue. Must never block longer than about 3 s
    /// (open/launch waits are capped and cancellable).
    func execute(_ action: Action, context: ActionContext, completion: @escaping (ActionResult) -> Void)
    /// Drops queued actions, releases held keys/buttons. Safe from any thread.
    func cancelAll()
}

// MARK: - Input guard (stop switch)

public protocol InputGuarding: AnyObject {
    /// Esc pressed twice within 1 s. Called on the main queue.
    var onKill: (() -> Void)? { get set }
    /// The user moved/clicked/typed for real (foreground mode only). Main queue.
    var onUserInput: (() -> Void)? { get set }
    func start()
    func stop()
}

/// Every CGEvent VeloDive posts carries this value in .eventSourceUserData so the input
/// guard can tell our events from the user's.
public let veloDiveSyntheticEventTag: Int64 = 0x5A59_5053   // VeloDive's own posted events carry this tag (value kept from before the rename)

// MARK: - Permissions

public enum Permission: String, CaseIterable {
    case microphone, accessibility, screenRecording, speechRecognition
}

public enum PermissionState: String { case granted, denied, notDetermined }

public protocol PermissionChecking: AnyObject {
    /// Never prompts. Fast; safe on the main thread.
    func state(_ p: Permission) -> PermissionState
    /// Triggers the system prompt when possible. Completion on the main queue.
    func request(_ p: Permission, completion: @escaping (PermissionState) -> Void)
    /// Opens the exact System Settings / Preferences privacy pane.
    func openSettings(for p: Permission)
}

// MARK: - Agent

public enum AgentEvent {
    case started(String)                         // the request text
    case instant(String)                         // matched an instant command (description)
    case thinking(String)                        // e.g. "Asking qwen4:35b-a3b"
    case step(Action, String)                    // about to run this action, and what to call it on the screen
    case result(Action, ActionResult)            // finished it
    case needsConfirmation(String, (Bool) -> Void) // ask the user; call the closure once
    case said(String)                            // message for the user
    case asked(String)                           // a question for the user; the run ends next and their next request is the answer
    /// What a file says, and what VeloDive offers to do about it ("Would you like me to email them?").
    /// Like .asked: the run ends next, and the person's next request may take the offer up.
    case answered(String, offer: String)
    /// The files the answer or question is about, best first, and how many more fit: shown as buttons
    /// under it. Comes right before its .said, .asked or .answered.
    case files([FoundFile], more: Int)
    /// What the voice says in place of the next .said or .asked, whose text names files ("Found it. Should I open it?").
    case aloud(String)
    case timing(String, Double)                  // label, milliseconds (for logs/bench)
    case finished(success: Bool, summary: String)
}

/// VeloDive's spoken replies (KokoroSpeaker.swift: Kokoro on this Mac). Main queue.
public protocol ReplySpeaking: AnyObject {
    /// The voice is installed on this Mac (its files and its engine).
    var available: Bool { get }
    var isSpeaking: Bool { get }
    /// Main queue, when speaking starts and when it ends (or is stopped); false also for a line that
    /// couldn't be said at all.
    var onSpeakingChanged: ((Bool) -> Void)? { get set }
    /// Loads the voice in the background so the first reply comes quickly.
    func warmUp()
    /// Says `text` (cutting off anything still being said). `voice`: ReplyVoice.
    func speak(_ text: String, voice: String)
    func stop()
    /// Quitting: stop, and end the voice server VeloDive started.
    func shutdown()
    /// How loud the sound playing right now is, 0...1 (for the setup window's waveform).
    /// Added 21 Dec 2026.
    var outputLevel: Float { get }
    /// Makes these short lines ahead of time (in the background, kept on disk), so speak() plays
    /// them at once with no wait for the voice model: the "On it" replies. Added 21 Dec 2026.
    func prepare(_ lines: [String], voice: String)
    /// Says `text` only if it can start right away (a prepared line); otherwise says nothing and
    /// returns false. A late "On it" is worse than none.
    func speakNow(_ text: String, voice: String) -> Bool
    /// The line is ready to play at once (prepared).
    func isPrepared(_ text: String, voice: String) -> Bool
    /// true while a request runs: no line is made then (it would hold up the request's reply and take
    /// the GPU from the brain).
    func holdPreparing(_ hold: Bool)
    /// Forgets the lines still to make (talk-back or "On it" turned off).
    func cancelPreparing()
    /// true while a request runs: the speaker output stays on so replies start whole.
    func holdOutput(_ hold: Bool)
}

extension ReplySpeaking {
    public var outputLevel: Float { 0 }
    public func prepare(_ lines: [String], voice: String) {}
    public func speakNow(_ text: String, voice: String) -> Bool {
        guard available else { return false }
        speak(text, voice: voice)
        return true
    }
    public func isPrepared(_ text: String, voice: String) -> Bool { true }
    public func holdPreparing(_ hold: Bool) {}
    public func cancelPreparing() {}
    public func holdOutput(_ hold: Bool) {}
}

/// The two of Kokoro's voices that VeloDive talks back with (Settings.talkBackVoice), by their names
/// in the model; one download holds both.
public enum ReplyVoice {
    public static let female = "af_heart"
    public static let male = "am_michael"

    /// The voice a saved setting means. Up to 1.0.12 it was "caramel-2-female" or "caramel-2-male".
    public static func from(saved: String?) -> String {
        saved == male || saved == "caramel-2-male" ? male : female
    }
}

public protocol AgentRunning: AnyObject {
    var isRunning: Bool { get }
    /// What VeloDive remembers (the conversation memory): one line for Settings.
    var memoryStatus: String { get }
    /// Writes a readable copy of the memory and returns where (nil = nothing to show / failed).
    func memoryReadableFile() -> URL?
    /// Forgets every request, the summary and the kept facts.
    func forgetMemory()
    /// Runs one spoken or typed request. Events arrive on the main queue; the last one is
    /// always .finished. A new run() cancels the previous one.
    func run(text: String, mode: ActMode, dryRun: Bool, onEvent: @escaping (AgentEvent) -> Void)
    /// Stops on purpose. With nothing running: a request cut off for new words that never came
    /// is kept as stopped on purpose.
    func cancel()
    /// The person started talking over the running request: the next request may finish,
    /// correct or replace it, or go on with it if the words weren't for VeloDive.
    func cancelForNewWords()
    /// The person started talking: read what the app in front offers now, so a short command can be
    /// done the moment the words are there (QuickPick.swift).
    func prepare()
    /// Kinglet was switched on or off, or its files just arrived (LocalModel.swift).
    func quickPicksChanged()
    /// Points the agent at different models (nil = none available).
    func setModels(planner: LLMClient?, vision: LLMClient?)
    /// The person clicked this file in the window: the next run() is about it, whatever its words are.
    func choose(file path: String)
    /// The file under the pointer in the window (nil = none), so "open this one" means that one.
    func pointAt(file path: String?)
    /// The card with the files is up (also while the person is talking or typing about it), or it went away.
    func filesOnShow(_ up: Bool)
    /// The line to say out loud for a reply that is too long to listen to, or names files (SpokenReply.swift).
    /// `done` once, on the main queue, within about 2.5 s.
    func aloud(_ reply: String, to said: String, done: @escaping (String) -> Void)
}

public extension AgentRunning {
    func choose(file path: String) {}
    func pointAt(file path: String?) {}
    func filesOnShow(_ up: Bool) {}
    func aloud(_ reply: String, to said: String, done: @escaping (String) -> Void) { done(SpokenReply.lead(reply)) }
    func cancelForNewWords() { cancel() }
    func prepare() {}
    var memoryStatus: String { return "" }
    func memoryReadableFile() -> URL? { return nil }
    func forgetMemory() {}
}

// MARK: - What the app in front offers (the quick path)

/// One thing that can be done right now: a menu command, a control on the screen, or an app to open.
public struct QuickOption {
    public var id: String            // "menu:finder.view.as_list", "el:reload-1", "app:Safari"
    public var kind: String          // "menu", "element", "app"
    public var text: String          // "View > as List", "Reload", "Safari"
    public var app: String
    public var detail: String        // the shortcut ("cmd-shift-N") or the control's role
    public var action: Action
    public var isOn: Bool?           // a ticked menu command or a checkbox / switch that is on
    public var hasShortcut: Bool
    public var several = false       // links of this name that go to different places ("reply" under every comment)
    public init(id: String, kind: String, text: String, app: String, detail: String, action: Action,
                isOn: Bool? = nil, hasShortcut: Bool = false) {
        self.id = id; self.kind = kind; self.text = text; self.app = app; self.detail = detail
        self.action = action; self.isOn = isOn; self.hasShortcut = hasShortcut
    }
}

public struct QuickScreen {
    public var snapshot: ScreenSnapshot      // what .press(n) refers to
    public var focused: String               // "search field: Search" (never a value)
    public var secureFocus: Bool             // a password field has the cursor
    public var options: [QuickOption]
    public var complete: Bool                // the menus were read to the end (a long web page may be cut)
    public var millis: Double
    public init(snapshot: ScreenSnapshot, focused: String, secureFocus: Bool, options: [QuickOption],
                complete: Bool, millis: Double) {
        self.snapshot = snapshot; self.focused = focused; self.secureFocus = secureFocus
        self.options = options; self.complete = complete; self.millis = millis
    }
}

// MARK: - Hands-free listening

/// The microphone stays open; finished phrases are cut out by voice-activity detection
/// (speech start, ~0.6-0.8 s of silence = end, 300 ms pre-roll, 0.35-20 s long).
public protocol ContinuousListening: AnyObject {
    var isRunning: Bool { get }
    var isPaused: Bool { get }
    /// Mic level 0...1 about 20 times a second. Main queue.
    var onLevel: ((Float) -> Void)? { get set }
    /// A sound like speech started: talking, but also typing or a TV (onSoFar tells which). Main queue.
    var onSpeechStart: (() -> Void)? { get set }
    /// The phrase going on right now, up to this moment (its last 2.5 s at most): first after about
    /// 0.7 s, then every 0.4 s. The Bool: it still begins where the phrase does. Main queue. Added 23 Dec 2026.
    var onSoFar: (([Float], Bool) -> Void)? { get set }
    /// One finished phrase as 16 kHz mono Float32. Main queue.
    var onUtterance: (([Float]) -> Void)? { get set }
    func start() throws
    func stop()
    /// Stop delivering phrases (e.g. while push-to-talk records) without closing the mic.
    func pause()
    func resume()
    /// Paused because VeloDive speaks: goes on listening through a microphone that leaves out what the Mac itself
    /// plays, so the person can cut in. Ends with resume() (after the phrase going on then) or the next pause().
    func hearOverVoice()
}

public extension ContinuousListening {
    func hearOverVoice() {}
}

// MARK: - App wiring

/// Everything the app UI/controller needs, as protocols. Built in Sources/VeloDive/main.swift
/// from the module factories (SpeechModule, BrainModule, ControlModule) so that the
/// VeloDiveApp target compiles against this contract alone.
public struct AppDependencies {
    public var permissions: PermissionChecking
    public var recorder: AudioCapturing
    public var speechScanner: SpeechModelScanning
    public var makeSpeechEngine: (SpeechModelInfo) -> SpeechEngine
    public var speechCatalog: [SpeechDownloadOption]
    public var downloader: ModelDownloading
    /// Apple's on-device recognizer as a fallback model, or nil when this Mac can't do it on device.
    public var appleSpeechModel: () -> SpeechModelInfo?
    public var llmScanner: LLMScanning
    public var makeLLMClient: (LLMModelInfo) -> LLMClient
    public var puller: ModelPulling
    public var agent: AgentRunning
    public var inputGuard: InputGuarding
    public var screen: ScreenReading
    /// Whether VeloDive's own speech engine (transcribe.cpp) can run on this Mac: false on macOS
    /// 10.15 or when its libraries are missing, and then downloaded models could never run.
    /// The first call may load the library (~10 ms+): call it off the main thread.
    /// (Added after v1; defaults to "available" for callers that don't pass it.)
    public var speechEngineAvailable: () -> Bool
    /// Hands-free listener factory (nil = hands-free unavailable). Added after v1.
    public var makeListener: (() -> ContinuousListening)?
    /// The voiceprint maker for "Only listen to my voice" (nil = not in this build). Added 20 Dec 2026.
    public var voice: VoiceMatching?
    /// Spoken replies (Kokoro; nil = not in this build). Added 20 Dec 2026.
    public var speaker: ReplySpeaking?
    /// Online models: Claude and OpenAI keys, Sign in with ChatGPT (nil = not in this build).
    public var cloud: CloudConnecting?

    public init(permissions: PermissionChecking, recorder: AudioCapturing,
                speechScanner: SpeechModelScanning,
                makeSpeechEngine: @escaping (SpeechModelInfo) -> SpeechEngine,
                speechCatalog: [SpeechDownloadOption], downloader: ModelDownloading,
                appleSpeechModel: @escaping () -> SpeechModelInfo?,
                llmScanner: LLMScanning, makeLLMClient: @escaping (LLMModelInfo) -> LLMClient,
                puller: ModelPulling, agent: AgentRunning, inputGuard: InputGuarding,
                screen: ScreenReading, speechEngineAvailable: @escaping () -> Bool = { true },
                makeListener: (() -> ContinuousListening)? = nil, voice: VoiceMatching? = nil,
                speaker: ReplySpeaking? = nil, cloud: CloudConnecting? = nil) {
        self.speaker = speaker
        self.cloud = cloud
        self.permissions = permissions; self.recorder = recorder; self.speechScanner = speechScanner
        self.makeSpeechEngine = makeSpeechEngine; self.speechCatalog = speechCatalog
        self.downloader = downloader; self.appleSpeechModel = appleSpeechModel
        self.llmScanner = llmScanner; self.makeLLMClient = makeLLMClient; self.puller = puller
        self.agent = agent; self.inputGuard = inputGuard; self.screen = screen
        self.speechEngineAvailable = speechEngineAvailable
        self.makeListener = makeListener
        self.voice = voice
    }
}

// MARK: - Only my voice

/// Makes a voiceprint (speaker embedding) of a phrase, for "Only listen to my voice" in
/// hands-free: a phrase whose voiceprint isn't close to the person's is ignored. Runs on this
/// Mac only (sherpa-onnx + the CAM++ model, loaded at first use).
public protocol VoiceMatching: AnyObject {
    /// Whether the voice library and model load on this Mac. The first call loads them (~0.3 s):
    /// call it off the main thread.
    var available: Bool { get }
    /// Why it isn't available ("the library wasn't found"), or nil.
    var problem: String? { get }
    /// The voiceprint of 16 kHz mono samples, unit length; nil when the audio is too short to
    /// tell or nothing loaded. Takes ~10-30 ms: call it off the main thread. Thread-safe.
    func voiceprint(_ samples: [Float]) -> [Float]?
    /// Forgets a failed load, so the next call looks for the engine again (after the voice pack is
    /// installed). Added 22 Dec 2026.
    func reload()
}

extension VoiceMatching {
    public func reload() {}
}

public enum VoiceGateRule {
    /// The match (cosine) a phrase needs to count as the person's voice. Short phrases ("stop",
    /// "yes") carry less of a voice, so the bar slides from the short value at 0.8 s or less to the
    /// long value at 3 s or more. Calibrated 20 Dec 2026 on CAM++ (VoxCeleb): the same voice
    /// scored 0.92 on a 4 s sentence and 0.47 on "Stop." (0.7 s); other voices 0.14-0.17, and a
    /// similar female voice 0.50 on a long sentence (Normal and Strict keep it out).
    public static func threshold(_ s: Settings.VoiceStrictness, seconds: Double) -> Float {
        let (short, long): (Float, Float)
        switch s {
        case .loose: (short, long) = (0.28, 0.45)
        case .normal: (short, long) = (0.35, 0.55)
        case .strict: (short, long) = (0.42, 0.65)
        }
        let t = Float(min(1, max(0, (seconds - 0.8) / 2.2)))
        return short + (long - short) * t
    }
}

public enum VoicePrintMath {
    /// Cosine similarity of two voiceprints, -1...1 (the same voice is typically 0.5-0.85).
    public static func similarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return -1 }
        var dot: Float = 0, na: Float = 0, nb: Float = 0
        for i in 0..<a.count { dot += a[i] * b[i]; na += a[i] * a[i]; nb += b[i] * b[i] }
        let d = (na * nb).squareRoot()
        return d > 0 ? dot / d : -1
    }

    public static func unit(_ v: [Float]) -> [Float] {
        let n = v.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return n > 0 ? v.map { $0 / n } : v
    }

    /// The saved voiceprint after one more sample: the running mean of unit voiceprints, made unit.
    public static func adding(_ sample: [Float], to print: [Float]?, count: Int) -> [Float] {
        let s = unit(sample)
        guard let p = print, p.count == s.count, count > 0 else { return s }
        let w = Float(count)
        return unit(zip(p, s).map { ($0 * w + $1) / (w + 1) })
    }
}

// MARK: - The person's own mouse and keyboard

/// When the person last used the mouse or keyboard for real (the input guard reports it; VeloDive's
/// own posted events never count). Foreground runs wait for a short pause before using the real
/// mouse and keyboard, instead of stopping (21 Dec 2026). Thread-safe.
public enum UserActivity {
    private static let lock = NSLock()
    private static var last: Double = 0
    public static func touched() { lock.lock(); last = nowMillis(); lock.unlock() }
    public static var millisSinceInput: Double { lock.lock(); defer { lock.unlock() }; return nowMillis() - last }
}

/// Wraps the executor: in foreground mode an action that uses the real mouse or keyboard first
/// waits until the person has paused for `pause` ms (up to `maxWait`), so VeloDive and the person
/// never fight over the pointer and nobody's work is stopped. Background actions go straight
/// through (they don't use the person's pointer or keyboard).
public final class YieldingExecutor: ActionExecuting {
    private let inner: ActionExecuting
    private let lock = NSLock()
    private var generation = 0
    public static let pause: Double = 600
    public static let maxWait: Double = 15_000
    /// Main queue: true while an action waits for the person, false when it goes ahead.
    public var onWaiting: ((Bool) -> Void)?

    public init(_ inner: ActionExecuting) { self.inner = inner }

    private static func usesRealInput(_ a: Action) -> Bool {
        switch a {
        case .click, .press, .typeInto, .scroll, .type, .key, .menu, .drag, .draw, .mouse: return true
        default: return false
        }
    }

    /// The action may wait (up to maxWait) for the person to pause: real input in the foreground,
    /// and strokes in either mode (a stroke borrows the real pointer even in the background).
    public static func mayWait(_ a: Action, mode: ActMode) -> Bool {
        // Letting go of a held button never waits: while it is down, the person's moves would drag.
        if case .mouse(.up, _) = a { return false }
        return usesRealInput(a) && (mode == .foreground || a.isContinuous)
    }

    public func execute(_ action: Action, context: ActionContext, completion: @escaping (ActionResult) -> Void) {
        guard YieldingExecutor.mayWait(action, mode: context.mode), !context.dryRun,
              UserActivity.millisSinceInput < YieldingExecutor.pause else {
            inner.execute(action, context: context, completion: completion)
            return
        }
        lock.lock(); let mine = generation; lock.unlock()
        DispatchQueue.main.async { self.onWaiting?(true) }
        DispatchQueue.global(qos: .userInitiated).async {
            let start = nowMillis()
            while UserActivity.millisSinceInput < YieldingExecutor.pause, nowMillis() - start < YieldingExecutor.maxWait {
                self.lock.lock(); let gen = self.generation; self.lock.unlock()
                if gen != mine {
                    DispatchQueue.main.async { self.onWaiting?(false); completion(ActionResult(ok: false, message: "Stopped.")) }
                    return
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
            DispatchQueue.main.async {
                self.onWaiting?(false)
                self.lock.lock(); let gen = self.generation; self.lock.unlock()
                guard gen == mine else { completion(ActionResult(ok: false, message: "Stopped.")); return }
                self.inner.execute(action, context: context, completion: completion)
            }
        }
    }

    public func cancelAll() {
        lock.lock(); generation += 1; lock.unlock()
        inner.cancelAll()
    }
}

// MARK: - Watching the screen (21 Dec 2026)

/// What the screen did over a few seconds: pictures two a second, numbered, in one JPEG. For
/// continuous jobs (a drawing, a video, a page that keeps moving) one picture after an action
/// can't show what happened.
public struct WatchGrid {
    public var jpeg: Data
    public var frames: Int
    public var seconds: Double
    /// How many pictures looked different from the one before (0: nothing moved).
    public var changes: Int
    public init(jpeg: Data, frames: Int, seconds: Double, changes: Int) {
        self.jpeg = jpeg; self.frames = frames; self.seconds = seconds; self.changes = changes
    }
}

public protocol ScreenWatching: AnyObject {
    /// Keeps a picture of `pid`'s window (the screen when nil) every half second from now on, for
    /// `seconds` (at most 8; a new call restarts the count).
    func watch(pid: pid_t?, seconds: Double)
    /// The pictures kept since `since` (nowMillis clock), at most 10 picked evenly, numbered in
    /// reading order in one JPEG. nil when fewer than 2.
    func grid(since: Double) -> WatchGrid?
    /// Pictures kept since `since`, how many differed from the one before, and whether the newest did.
    func motion(since: Double) -> (frames: Int, changes: Int, lastChanged: Bool)
    /// When the running watch ends (nowMillis), 0 when none runs.
    var watchEnds: Double { get }
}

/// The app's recorder (Control fills it in; nil in tests and when there's no screen reader).
public enum ScreenWatch {
    public static var shared: ScreenWatching?
}
