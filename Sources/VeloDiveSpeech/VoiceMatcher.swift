// Voiceprints for "Only listen to my voice" (hands-free): sherpa-onnx's speaker-embedding C API
// with 3D-Speaker's CAM++ model (VoxCeleb, 16 kHz, 512 numbers), through the csherpa_voice
// bridge in CTranscribe. Nothing links the library: it is dlopen'ed at first use, so VeloDive starts
// on any Mac without it, and a missing library only turns the feature off.
//
// Since 22 Dec 2026 the engine isn't in VeloDive.app: it is the voice pack, downloaded once when the
// person turns the feature on (VeloDiveShared/VoicePack.swift). Where it looks (first found wins):
//   1. debug builds: $VELODIVE_VOICE_DIR (the libraries) and $VELODIVE_VOICE_MODEL (folder or file)
//   2. VeloDive.app/Contents/Frameworks/voice + Contents/Resources/Voice (a full build,
//      scripts/build.sh with VELODIVE_VOICE_PACK=1)
//   3. the installed voice pack, ~/Library/Application Support/VeloDive/VoicePack/<version>
//   4. a full build's VeloDive.app next to this executable (the CLI in build/)
//   5. debug builds: ~/models/velodive-voiceprint (sherpa-onnx-*/lib and the model)
//
// Before anything is loaded, both libraries' code signatures are checked (LibraryTrust): strict,
// and signed by this process's team (Developer ID when this process has it), or by the pack's
// pinned team when this process has none. Only the debug-only places 1 and 5 accept any valid
// signature. A pack's model must also have the SHA-256 the pack was pinned with.
//
// Speed on the M5 Pro: ~10-30 ms per phrase on the processor (one thread).

import Foundation
import CTranscribe
import VeloDiveShared

public final class VoiceMatcher: VoiceMatching {
    public static let shared = VoiceMatcher()

    static let libraryName = VoicePack.libraryName
    static let modelName = VoicePack.modelName
    /// Shorter than this tells too little about a voice (the model needs ~0.5 s).
    static let minSamples = 8_000

    private let lock = NSLock()
    private var loaded: Int?      // voiceprint length once loaded or failed for good (0 = failed)
    private var loadProblem: String?
    private var saidMissing = false

    public var available: Bool { return load() > 0 }
    public var problem: String? { _ = load(); lock.lock(); defer { lock.unlock() }; return loadProblem }

    public func voiceprint(_ samples: [Float]) -> [Float]? {
        let dim = load()
        guard dim > 0, samples.count >= VoiceMatcher.minSamples else { return nil }
        var out = [Float](repeating: 0, count: dim)
        let n = samples.withUnsafeBufferPointer { pcm in
            out.withUnsafeMutableBufferPointer { o in
                csv_embed(pcm.baseAddress, Int32(pcm.count), 16_000, o.baseAddress, Int32(dim))
            }
        }
        guard n > 0 else { return nil }
        return VoicePrintMath.unit(Array(out.prefix(Int(n))))
    }

    /// After the voice pack is installed: forget a failed try, so the next use looks again.
    public func reload() {
        lock.lock()
        defer { lock.unlock() }
        if let d = loaded, d > 0 { return }
        loaded = nil
        loadProblem = nil
        saidMissing = false
    }

    /// Where the engine was found: its libraries' folder, the model, and what kind of place it is.
    struct Source {
        enum Kind { case developer, bundled, pack }
        var libraries: URL
        var model: URL
        var kind: Kind
        var pack: VoicePackInfo?
    }

    /// Loads once; later calls return the remembered result. Not finding the engine isn't
    /// remembered (the pack may be installed meanwhile); a refused or failed load is, until reload().
    private func load() -> Int {
        lock.lock()
        defer { lock.unlock() }
        if let d = loaded { return d }
        guard let source = VoiceMatcher.find() else {
            loadProblem = VoicePack.current.isPinned
                ? "Only Listen to My Voice needs its voice engine, a one-time download."
                : "The voice engine isn't available for this copy of VeloDive."
            if !saidMissing {
                saidMissing = true
                Log.info("voice: engine not on this Mac (voice pack not installed); Only my voice is off", "speech")
            }
            return 0
        }
        let t0 = Date()
        if let why = VoiceMatcher.refusal(source) {
            loaded = 0
            loadProblem = "The voice engine wasn't loaded: \(why)"
            Log.error("voice: \(why) (\(source.libraries.path))", "speech")
            return 0
        }
        var err = [CChar](repeating: 0, count: 512)
        let d = csv_load(source.libraries.appendingPathComponent(VoiceMatcher.libraryName).path, source.model.path, 1, &err, Int32(err.count))
        if d > 0 {
            loaded = Int(d)
            loadProblem = nil
            Log.info("voice: model ready (\(d) numbers per voiceprint, \(source.kind)) in \(Int(Date().timeIntervalSince(t0) * 1000)) ms", "speech")
        } else {
            loaded = 0
            loadProblem = "The voice model didn't load (\(String(cString: err)))."
            Log.error("voice: \(loadProblem ?? "")", "speech")
        }
        return loaded ?? 0
    }

    /// Why `source` mustn't be loaded, or nil: both libraries' signatures, and a pack's model checksum.
    static func refusal(_ source: Source) -> String? {
        let policy: LibraryTrust.Policy
        switch source.kind {
        case .developer: policy = LibraryTrust.Policy(team: nil, developerID: false)
        case .bundled:
            // Inside this app (or a full build next to the CLI): this process's own team, else any signature.
            policy = LibraryTrust.policy(fallbackTeam: nil)
        case .pack:
            policy = LibraryTrust.policy(fallbackTeam: source.pack?.team ?? VoicePack.current.team)
        }
        for name in [VoicePack.runtimeName, VoicePack.libraryName] {
            if let why = LibraryTrust.refusal(source.libraries.appendingPathComponent(name), policy: policy) { return why }
        }
        if source.kind == .pack, let pack = source.pack {
            guard let sum = sha256(of: source.model), sum == pack.modelSHA256 else {
                return "the speaker model isn't the one this copy of VeloDive expects."
            }
        }
        return nil
    }

    /// For a pack's check (VeloDive --check-voice-pack): loads the engine from `folder` under `policy` (not this
    /// process's), and makes the voiceprint of `samples`. Returns its length, or 0 and why. The engine stays loaded
    /// for the rest of the process.
    public static func check(folder: URL, pack: VoicePackInfo, policy: LibraryTrust.Policy, samples: [Float]) -> (dimensions: Int, problem: String?) {
        for name in [VoicePack.runtimeName, VoicePack.libraryName] {
            if let why = LibraryTrust.refusal(folder.appendingPathComponent(name), policy: policy) { return (0, why) }
        }
        let model = folder.appendingPathComponent(modelName)
        guard sha256(of: model) == pack.modelSHA256 else { return (0, "the speaker model isn't the pinned one") }
        var err = [CChar](repeating: 0, count: 512)
        let d = csv_load(folder.appendingPathComponent(libraryName).path, model.path, 1, &err, Int32(err.count))
        guard d > 0 else { return (0, "it didn't load: \(String(cString: err))") }
        var out = [Float](repeating: 0, count: Int(d))
        let n = samples.withUnsafeBufferPointer { pcm in
            out.withUnsafeMutableBufferPointer { csv_embed(pcm.baseAddress, Int32(pcm.count), 16_000, $0.baseAddress, d) }
        }
        return n > 0 ? (Int(n), nil) : (0, "it made no voiceprint")
    }

    static func find() -> Source? {
        let fm = FileManager.default
        func engine(_ libs: URL, _ model: URL, _ kind: Source.Kind, _ pack: VoicePackInfo? = nil) -> Source? {
            guard fm.fileExists(atPath: libs.appendingPathComponent(libraryName).path),
                  fm.fileExists(atPath: libs.appendingPathComponent(VoicePack.runtimeName).path),
                  fm.fileExists(atPath: model.path) else { return nil }
            return Source(libraries: libs, model: model, kind: kind, pack: pack)
        }
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        if let dir = env["VELODIVE_VOICE_DIR"], !dir.isEmpty {
            var model = URL(fileURLWithPath: env["VELODIVE_VOICE_MODEL"] ?? dir)
            if !model.path.hasSuffix(".onnx") { model = model.appendingPathComponent(modelName) }
            if let s = engine(URL(fileURLWithPath: dir, isDirectory: true), model, .developer) { return s }
        }
        #endif
        if let b = VoicePack.bundled, let s = engine(b.libraries, b.model, .bundled) { return s }
        let pack = VoicePack.current
        if let dir = VoicePack.installedFolder(pack), let s = engine(dir, dir.appendingPathComponent(modelName), .pack, pack) { return s }
        let exe = URL(fileURLWithPath: CommandLine.arguments.first ?? "").resolvingSymlinksInPath().deletingLastPathComponent()
        let nextTo = exe.appendingPathComponent("VeloDive.app/Contents", isDirectory: true)
        if let s = engine(nextTo.appendingPathComponent("Frameworks/voice", isDirectory: true),
                          nextTo.appendingPathComponent("Resources/Voice/\(modelName)"), .bundled) { return s }
        #if DEBUG
        let root = URL(fileURLWithPath: NSHomeDirectory() + "/models/velodive-voiceprint", isDirectory: true)
        let subs = ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).filter { $0.hasPrefix("sherpa-onnx") }.sorted().reversed()
        for sub in subs {
            if let s = engine(root.appendingPathComponent(sub).appendingPathComponent("lib"), root.appendingPathComponent(modelName), .developer) {
                return s
            }
        }
        #endif
        return nil
    }

    /// SHA-256 of a file in lowercase hex (the model is ~28 MB: ~30 ms).
    static func sha256(of url: URL) -> String? {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value else { return nil }
        let hasher = SHA256Stream()
        guard hasher.update(file: url.path, length: size) == size else { return nil }
        return hasher.finish()
    }
}

extension SpeechModule {
    /// The voiceprint maker (one per process; it loads at first use).
    public static var voiceMatcher: VoiceMatching { return VoiceMatcher.shared }
}
