// Paths, logging and settings shared by every module.

import Foundation

// MARK: - Paths

public enum Paths {
    public static let bundleID = "com.velodive.mac"

    /// The app's names before it became VeloDive (21 Dec 2026): its data and settings move over once.
    public static let legacyBundleID = "com.sayso.mac"
    static let legacyFolder = "Sayso"

    /// ~/Library/Application Support/VeloDive (created on first use; the old Sayso folder, with the
    /// memory, keys, speech models and voiceprint, is moved here the first time).
    public static var appSupport: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return ensure(moveLegacy(base, "VeloDive"))
    }

    /// Where VeloDive keeps the speech models it downloads.
    public static var models: URL { ensure(appSupport.appendingPathComponent("Models", isDirectory: true)) }

    /// ~/Library/Logs/VeloDive (the old Sayso logs move here the first time).
    public static var logs: URL {
        let base = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs", isDirectory: true)
        return ensure(moveLegacy(base, "VeloDive"))
    }

    private static let legacyLock = NSLock()

    /// base/<name>, after bringing base/Sayso over: the whole folder is renamed when the new one
    /// isn't there yet (instant, same disk); when both exist (the old app ran after the move),
    /// each item the new folder doesn't have is moved in and the old folder goes once empty.
    /// The old logs and the old readable memory copy are dropped (both are made again).
    /// Checked on every access: one stat once the old folder is gone.
    private static func moveLegacy(_ base: URL, _ name: String) -> URL {
        let url = base.appendingPathComponent(name, isDirectory: true)
        let old = base.appendingPathComponent(legacyFolder, isDirectory: true)
        let fm = FileManager.default
        guard fm.fileExists(atPath: old.path) else { return url }
        legacyLock.lock()
        defer { legacyLock.unlock() }
        guard fm.fileExists(atPath: old.path) else { return url }
        func say(_ text: String) { FileHandle.standardError.write(Data("VeloDive: \(text)\n".utf8)) }
        if !fm.fileExists(atPath: url.path) {
            do {
                try fm.moveItem(at: old, to: url)
                say("moved \(old.path) to \(url.path)")
            } catch {
                say("couldn't move \(old.path): \(error.localizedDescription)")
                return url
            }
        } else {
            for item in (try? fm.contentsOfDirectory(atPath: old.path)) ?? [] {
                let to = url.appendingPathComponent(item)
                guard !fm.fileExists(atPath: to.path) else { continue }
                try? fm.moveItem(at: old.appendingPathComponent(item), to: to)
            }
            if ((try? fm.contentsOfDirectory(atPath: old.path)) ?? []).filter({ $0 != ".DS_Store" }).isEmpty {
                try? fm.removeItem(at: old)
            }
            say("merged what was left in \(old.path) into \(url.path)")
        }
        for leftover in ["sayso.log", "sayso.log.1", "Sayso Memory.txt"] {
            try? fm.removeItem(at: url.appendingPathComponent(leftover))
        }
        return url
    }

    /// Folder of the bundled speech engine dylibs: VeloDive.app/Contents/Frameworks/transcribe.
    /// Falls back to $VELODIVE_TRANSCRIBE_DIR, then to <package>/Vendor/transcribe/lib next to
    /// a `swift build` product (for the CLI and tests).
    public static var transcribeLibDir: URL? {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["VELODIVE_TRANSCRIBE_DIR"],
           fm.fileExists(atPath: env + "/libtranscribe.dylib") {
            return URL(fileURLWithPath: env, isDirectory: true)
        }
        if let fw = Bundle.main.privateFrameworksURL?.appendingPathComponent("transcribe", isDirectory: true),
           fm.fileExists(atPath: fw.appendingPathComponent("libtranscribe.dylib").path) {
            return fw
        }
        // Development: walk up from the executable to find Vendor/transcribe/lib.
        var dir = URL(fileURLWithPath: CommandLine.arguments.first ?? "").resolvingSymlinksInPath()
            .deletingLastPathComponent()
        for _ in 0..<8 {
            let cand = dir.appendingPathComponent("Vendor/transcribe/lib", isDirectory: true)
            if fm.fileExists(atPath: cand.appendingPathComponent("libtranscribe.dylib").path) { return cand }
            dir = dir.deletingLastPathComponent()
        }
        return nil
    }

    /// The app's defaults domain (com.velodive.mac). Inside VeloDive.app that is `.standard`
    /// (asking for a suite named like our own bundle id logs a warning and returns nil);
    /// the CLI and tests reach the same domain through the suite name.
    public static var sharedDefaults: UserDefaults {
        // A developer check outside the app (--install-model) keeps its settings to itself.
        if Bundle.main.bundleIdentifier != bundleID, let test = ProcessInfo.processInfo.environment["VELODIVE_TEST_SETTINGS"],
           let d = UserDefaults(suiteName: test) { return d }
        let d: UserDefaults = Bundle.main.bundleIdentifier == bundleID ? .standard : (UserDefaults(suiteName: bundleID) ?? .standard)
        _ = defaultsMoved
        return d
    }

    /// Once: the settings saved under the old name (com.sayso.mac) are copied into VeloDive's own,
    /// without overwriting anything set since. Text that names the old app or points into the old
    /// folder is brought up to date (a saved speech model's path, a talk-key note, a wake word).
    /// Left out: whether macOS already asked for a permission (the new app is asked afresh) and the
    /// setup guide's progress (it walks through the permissions again, which the new name needs).
    private static let defaultsMoved: Bool = {
        let d: UserDefaults = Bundle.main.bundleIdentifier == bundleID ? .standard : (UserDefaults(suiteName: bundleID) ?? .standard)
        let marker = "migratedFromSayso"
        guard !d.bool(forKey: marker) else { return true }
        let old = UserDefaults.standard.persistentDomain(forName: legacyBundleID) ?? [:]
        let skip: (String) -> Bool = { key in
            key.hasPrefix("control.asked.") || key == "onboardingDone" || key == "ui.onboardingStep"
                || key.hasPrefix("NS") || key.hasPrefix("Apple")
        }
        var copied = 0
        for (key, value) in old where d.object(forKey: key) == nil && !skip(key) {
            var v = renamed(value)
            if key == "wakeWord", let w = value as? String, w.lowercased().filter({ $0.isLetter }).contains("sayso") { v = "VeloDive" }
            d.set(v, forKey: key)
            copied += 1
        }
        d.set(true, forKey: marker)
        if copied > 0 { FileHandle.standardError.write(Data("VeloDive: copied \(copied) settings from Sayso\n".utf8)) }
        return true
    }()

    /// A saved value with the old folder and the old name replaced (strings, data holding JSON
    /// text, arrays and dictionaries of them).
    static func renamed(_ value: Any) -> Any {
        func fix(_ s: String) -> String {
            return s.replacingOccurrences(of: "/Application Support/\(legacyFolder)/", with: "/Application Support/VeloDive/")
                .replacingOccurrences(of: "/Logs/\(legacyFolder)/", with: "/Logs/VeloDive/")
                .replacingOccurrences(of: "Sayso", with: "VeloDive")
        }
        switch value {
        case let s as String: return fix(s)
        case let data as Data:
            guard let text = String(data: data, encoding: .utf8), text.contains("Sayso") else { return data }
            return Data(fix(text).utf8)
        case let a as [Any]: return a.map(renamed)
        case let dict as [String: Any]: return dict.mapValues(renamed)
        default: return value
        }
    }

    @discardableResult
    static func ensure(_ url: URL) -> URL {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

// MARK: - Logging

/// Tiny thread-safe logger: stderr + ~/Library/Logs/VeloDive/velodive.log (rotated at 5 MB).
/// Never log secure field values, typed passwords, or audio.
public enum Log {
    private static let queue = DispatchQueue(label: "velodive.log")
    private static var handle: FileHandle?
    private static let df: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()
    public static var echoToStderr = true

    public static func info(_ msg: @autoclosure () -> String, _ tag: String = "") { write("INFO", tag, msg()) }
    public static func debug(_ msg: @autoclosure () -> String, _ tag: String = "") { write("DBG ", tag, msg()) }
    public static func error(_ msg: @autoclosure () -> String, _ tag: String = "") { write("ERR ", tag, msg()) }

    private static func write(_ level: String, _ tag: String, _ msg: String) {
        let line = "\(df.string(from: Date())) \(level) \(tag.isEmpty ? "" : "[\(tag)] ")\(msg)\n"
        queue.async {
            if echoToStderr { FileHandle.standardError.write(line.data(using: .utf8) ?? Data()) }
            if handle == nil { open() }
            handle?.write(line.data(using: .utf8) ?? Data())
        }
    }

    /// Empties the log and deletes its older copy (Settings › Forget Everything).
    public static func clear() {
        queue.sync {
            handle?.closeFile()
            handle = nil
            let url = Paths.logs.appendingPathComponent("velodive.log")
            try? FileManager.default.removeItem(at: url.appendingPathExtension("1"))
            try? FileManager.default.removeItem(at: url)
            // Logs from before the rename that came along with the folder.
            for old in ["sayso.log", "sayso.log.1"] { try? FileManager.default.removeItem(at: Paths.logs.appendingPathComponent(old)) }
        }
    }

    private static func open() {
        let url = Paths.logs.appendingPathComponent("velodive.log")
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? NSNumber, size.int64Value > 5_000_000 {
            try? fm.removeItem(at: url.appendingPathExtension("1"))
            try? fm.moveItem(at: url, to: url.appendingPathExtension("1"))
        }
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        handle = try? FileHandle(forWritingTo: url)
        handle?.seekToEndOfFile()
    }
}

// MARK: - Settings

/// What the user can change. Backed by UserDefaults (suite com.velodive.mac).
/// Read from any thread; write on the main thread. Posts `Settings.changed`.
public final class Settings {
    public static let shared = Settings()
    public static let changed = Notification.Name("VeloDiveSettingsChanged")

    public let defaults: UserDefaults

    public init(defaults: UserDefaults? = nil) {
        self.defaults = defaults ?? Paths.sharedDefaults
        self.defaults.register(defaults: [
            Key.actMode: ActMode.background.rawValue,
            Key.confirmRisky: true,
            Key.maxTurns: 15,   // only paces plan re-checks now: runs have no turn limit (AgentTurn.nextTurn)
            Key.talkTrigger: TalkTrigger.hotKey.rawValue,   // the only talk key since 21 Dec 2026
            Key.hotKeyCode: 0xFFFF,              // no key: modifiers alone
            Key.hotKeyModifiers: 0x20000 | 0x1000, // fn | controlKey (Carbon): hold fn + ⌃
            Key.showHUD: true,
            Key.useVisionFallback: true,
            Key.thinkFirst: true,
            Key.quickPicks: true,
            Key.screenSharing: ScreenSharing.always.rawValue,
            Key.screenScope: ScreenScope.wholeScreen.rawValue,
            Key.visionImageSize: 1024,
            Key.handsFree: false,
            Key.wakeWord: "",
            Key.voiceOnlyMine: false,
            Key.talkBack: true,
            Key.talkBackVoice: ReplyVoice.female,
            Key.talkBackAcknowledge: true,
            Key.voiceStrictness: VoiceStrictness.normal.rawValue,
            Key.onboardingDone: false,
            Key.checkForUpdatesAutomatically: true,
        ])
    }

    public enum Key {
        public static let actMode = "actMode"
        public static let confirmRisky = "confirmRisky"
        public static let maxTurns = "maxTurns"
        public static let talkTrigger = "talkTrigger"
        public static let hotKeyCode = "hotKeyCode"
        public static let hotKeyModifiers = "hotKeyModifiers"
        public static let speechModelID = "speechModelID"     // SpeechModelInfo.id
        public static let speechModelJSON = "speechModelJSON" // last chosen SpeechModelInfo
        public static let plannerModelID = "plannerModelID"   // LLMModelInfo.id
        public static let visionModelID = "visionModelID"
        public static let showHUD = "showHUD"
        public static let useVisionFallback = "useVisionFallback"
        /// The AI reads what was said before anything runs (Understand.swift).
        public static let thinkFirst = "thinkFirst"
        public static let quickPicks = "quickPicks"
        /// The person asked about a file once: Desktop, Documents and Downloads are listed too.
        public static let filesListed = "filesListed"
        public static let screenSharing = "screenSharing"
        public static let screenScope = "screenScope"
        public static let visionImageSize = "visionImageSize"
        public static let handsFree = "handsFree"
        public static let wakeWord = "wakeWord"
        /// Hands-free acts only on phrases in the person's voice (their voiceprint).
        public static let voiceOnlyMine = "voiceOnlyMine"
        /// Speak replies out loud (KokoroSpeaker), and with which voice.
        public static let talkBack = "talkBack"
        public static let talkBackVoice = "talkBackVoice"
        public static let talkBackAcknowledge = "talkBackAcknowledge"
        public static let voiceStrictness = "voiceStrictness"
        /// The person's voiceprint (Float32 little-endian), how many phrases it was made from, and when.
        public static let voicePrint = "voicePrint"
        public static let voicePrintCount = "voicePrintCount"
        public static let voicePrintDate = "voicePrintDate"
        public static let onboardingDone = "onboardingDone"
        /// Look for a new version at launch, hourly and after wake (Settings › General › Updates).
        public static let checkForUpdatesAutomatically = "checkForUpdatesAutomatically"
    }

    /// How much the AI sees. .always = a fresh picture of the target window goes to the vision
    /// model on EVERY planner turn (like sharing your screen with it), together with the
    /// accessibility element list. .whenNeeded = text only unless the model writes `look` or
    /// the app exposes no elements.
    public enum ScreenSharing: String {
        case always, whenNeeded
    }

    /// What the AI's picture shows. .wholeScreen (default) = the entire display the work is on
    /// (menu bar, Dock, every app), so it can click anywhere it sees; apps it opens come to the
    /// front so they are visible. .appWindow = only the target app's window (+ its pop-ups),
    /// captured even behind other windows, for working in the background.
    public enum ScreenScope: String {
        case wholeScreen, appWindow
    }

    public enum TalkTrigger: String {
        case rightOption   // hold the right Option key alone
        case hotKey        // hold the configurable key combo (Carbon hot key, default ⌃⌥Space)
    }

    private func set(_ value: Any?, _ key: String) {
        defaults.set(value, forKey: key)
        NotificationCenter.default.post(name: Settings.changed, object: self, userInfo: ["key": key])
    }

    public var actMode: ActMode {
        get { ActMode(rawValue: defaults.string(forKey: Key.actMode) ?? "") ?? .background }
        set { set(newValue.rawValue, Key.actMode) }
    }
    public var confirmRisky: Bool {
        get { defaults.bool(forKey: Key.confirmRisky) }
        set { set(newValue, Key.confirmRisky) }
    }
    /// Think before acting: the brain (thinking on) turns what speech recognition heard into
    /// what the user means, with the earlier requests in view, before anything opens or clicks.
    /// Short commands go to the small quick model first (QuickPick.swift): Kinglet's switch on the
    /// AI Model page.
    public var quickPicks: Bool {
        get { defaults.bool(forKey: Key.quickPicks) }
        set { set(newValue, Key.quickPicks) }
    }
    public var filesListed: Bool {
        get { defaults.bool(forKey: Key.filesListed) }
        set { set(newValue, Key.filesListed) }
    }
    public var thinkFirst: Bool {
        get { defaults.bool(forKey: Key.thinkFirst) }
        set { set(newValue, Key.thinkFirst) }
    }
    public var maxTurns: Int {
        get { max(1, min(40, defaults.integer(forKey: Key.maxTurns))) }
        set { set(newValue, Key.maxTurns) }
    }
    public var talkTrigger: TalkTrigger {
        get { TalkTrigger(rawValue: defaults.string(forKey: Key.talkTrigger) ?? "") ?? .rightOption }
        set { set(newValue.rawValue, Key.talkTrigger) }
    }
    public var hotKeyCode: Int {
        get { defaults.integer(forKey: Key.hotKeyCode) }
        set { set(newValue, Key.hotKeyCode) }
    }
    public var hotKeyModifiers: Int {
        get { defaults.integer(forKey: Key.hotKeyModifiers) }
        set { set(newValue, Key.hotKeyModifiers) }
    }
    public var speechModel: SpeechModelInfo? {
        get {
            guard let d = defaults.data(forKey: Key.speechModelJSON) else { return nil }
            return try? JSONDecoder().decode(SpeechModelInfo.self, from: d)
        }
        set {
            set(newValue.flatMap { try? JSONEncoder().encode($0) }, Key.speechModelJSON)
            set(newValue?.id, Key.speechModelID)
        }
    }
    public var plannerModelID: String? {
        get { defaults.string(forKey: Key.plannerModelID) }
        set { set(newValue, Key.plannerModelID) }
    }
    public var visionModelID: String? {
        get { defaults.string(forKey: Key.visionModelID) }
        set { set(newValue, Key.visionModelID) }
    }
    public var showHUD: Bool {
        get { defaults.bool(forKey: Key.showHUD) }
        set { set(newValue, Key.showHUD) }
    }
    public var screenSharing: ScreenSharing {
        get { ScreenSharing(rawValue: defaults.string(forKey: Key.screenSharing) ?? "") ?? .always }
        set { set(newValue.rawValue, Key.screenSharing) }
    }
    public var screenScope: ScreenScope {
        get { ScreenScope(rawValue: defaults.string(forKey: Key.screenScope) ?? "") ?? .wholeScreen }
        set { set(newValue.rawValue, Key.screenScope) }
    }
    /// Long edge in pixels of the screenshots sent to the vision model (smaller = faster).
    public var visionImageSize: Int {
        get { max(512, min(1600, defaults.integer(forKey: Key.visionImageSize))) }
        set { set(newValue, Key.visionImageSize) }
    }
    /// Mic always open; every phrase becomes a request.
    public var handsFree: Bool {
        get { defaults.bool(forKey: Key.handsFree) }
        set { set(newValue, Key.handsFree) }
    }
    /// When not empty, hands-free only acts on phrases that start with this word (e.g. "VeloDive").
    public var wakeWord: String {
        get { defaults.string(forKey: Key.wakeWord) ?? "" }
        set { set(newValue, Key.wakeWord) }
    }

    /// How close a phrase's voiceprint must be to the person's (cosine similarity). Loose lets
    /// short or noisy phrases of theirs through more often; strict lets other voices through less.
    public enum VoiceStrictness: String, CaseIterable {
        case loose, normal, strict
        public var title: String {
            switch self {
            case .loose: return "Loose"
            case .normal: return "Normal"
            case .strict: return "Strict"
            }
        }
    }

    public var voiceOnlyMine: Bool {
        get { defaults.bool(forKey: Key.voiceOnlyMine) }
        set { set(newValue, Key.voiceOnlyMine) }
    }
    /// Speak questions, answers and short results out loud (when the voice is installed).
    public var talkBack: Bool {
        get { defaults.bool(forKey: Key.talkBack) }
        set { set(newValue, Key.talkBack) }
    }
    /// ReplyVoice: the female one (the default) or the male one.
    public var talkBackVoice: String {
        get { ReplyVoice.from(saved: defaults.string(forKey: Key.talkBackVoice)) }
        set { set(newValue, Key.talkBackVoice) }
    }
    /// Say a short "On it" the moment a request is taken (when replies are spoken). 21 Dec 2026.
    public var talkBackAcknowledge: Bool {
        get { defaults.bool(forKey: Key.talkBackAcknowledge) }
        set { set(newValue, Key.talkBackAcknowledge) }
    }
    public var voiceStrictness: VoiceStrictness {
        get { VoiceStrictness(rawValue: defaults.string(forKey: Key.voiceStrictness) ?? "") ?? .normal }
        set { set(newValue.rawValue, Key.voiceStrictness) }
    }
    /// The person's voiceprint, or nil before VeloDive has learned it.
    public var voicePrint: [Float]? {
        get {
            guard let d = defaults.data(forKey: Key.voicePrint), d.count >= 4, d.count % 4 == 0 else { return nil }
            return d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }
        set {
            set(newValue.map { v in v.withUnsafeBufferPointer { Data(buffer: $0) } }, Key.voicePrint)
            if newValue == nil { set(nil as Int?, Key.voicePrintCount); set(nil as Double?, Key.voicePrintDate) }
        }
    }
    public var voicePrintCount: Int {
        get { defaults.integer(forKey: Key.voicePrintCount) }
        set { set(newValue, Key.voicePrintCount) }
    }
    public var voicePrintDate: Date? {
        get { let t = defaults.double(forKey: Key.voicePrintDate); return t > 0 ? Date(timeIntervalSince1970: t) : nil }
        set { set(newValue?.timeIntervalSince1970, Key.voicePrintDate) }
    }
    public var useVisionFallback: Bool {
        get { defaults.bool(forKey: Key.useVisionFallback) }
        set { set(newValue, Key.useVisionFallback) }
    }
    public var onboardingDone: Bool {
        get { defaults.bool(forKey: Key.onboardingDone) }
        set { set(newValue, Key.onboardingDone) }
    }
    /// The updater looks for a new version by itself (Check for Updates… in the menus always works).
    public var checkForUpdatesAutomatically: Bool {
        get { defaults.bool(forKey: Key.checkForUpdatesAutomatically) }
        set { set(newValue, Key.checkForUpdatesAutomatically) }
    }
}


/// One way to compare typed text with what an app shows. TextEdit and others turn ' into ’, -- into
/// — and ... into …, so an exact compare called correct text wrong (review finding). Smart quotes,
/// dashes (a run of any dashes is one), ellipses and non-breaking spaces become plain characters;
/// whitespace collapses; lowercased.
public enum TextMatch {
    public static func norm(_ s: String) -> String {
        var out = ""
        var lastDash = false
        for ch in s {
            let c: String
            switch ch {
            case "\u{2019}", "\u{2018}", "\u{201A}", "\u{201B}", "\u{2032}", "`": c = "'"
            case "\u{201C}", "\u{201D}", "\u{201E}", "\u{201F}", "\u{2033}": c = "\""
            case "\u{2026}": c = "..."
            case "\u{00A0}", "\u{2007}", "\u{202F}": c = " "
            case "-", "\u{2010}", "\u{2011}", "\u{2012}", "\u{2013}", "\u{2014}", "\u{2212}": c = "-"
            default: c = String(ch)
            }
            if c == "-" {
                if lastDash { continue }
                lastDash = true
            } else {
                lastDash = false
            }
            out += c
        }
        return out.lowercased().components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// `want` is in `text` (both normalized).
    public static func contains(_ text: String, _ want: String) -> Bool {
        let w = norm(want)
        return !w.isEmpty && norm(text).contains(w)
    }

    public static func same(_ a: String, _ b: String) -> Bool { norm(a) == norm(b) }
}
