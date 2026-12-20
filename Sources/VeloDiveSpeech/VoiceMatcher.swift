// Voiceprints for "Only listen to my voice" (hands-free): sherpa-onnx's speaker-embedding C API
// with 3D-Speaker's CAM++ model (VoxCeleb, 16 kHz, 512 numbers), through the csherpa_voice
// bridge in CTranscribe. Nothing links the library: it is dlopen'ed at first use, so VeloDive starts
// on any Mac without it, and a missing library only turns the feature off.
//
// Where it looks (first found wins):
//   library: $VELODIVE_VOICE_DIR, VeloDive.app/Contents/Frameworks/voice, build/VeloDive.app next to the
//            CLI, ~/models/velodive-voiceprint/sherpa-onnx-*/lib
//   model:   $VELODIVE_VOICE_MODEL, VeloDive.app/Contents/Resources/Voice, build/VeloDive.app next to the
//            CLI, ~/models/velodive-voiceprint
//
// Speed on the M5 Pro: ~10-30 ms per phrase on the processor (one thread).

import Foundation
import CTranscribe
import VeloDiveShared

public final class VoiceMatcher: VoiceMatching {
    public static let shared = VoiceMatcher()

    static let libraryName = "libsherpa-onnx-c-api.dylib"
    static let modelName = "campplus_en_voxceleb_16k.onnx"
    /// Shorter than this tells too little about a voice (the model needs ~0.5 s).
    static let minSamples = 8_000

    private let lock = NSLock()
    private var loaded: Int?      // voiceprint length once tried (0 = failed)
    private var loadProblem: String?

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

    /// Loads once; later calls return the remembered result.
    private func load() -> Int {
        lock.lock()
        defer { lock.unlock() }
        if let d = loaded { return d }
        guard let lib = VoiceMatcher.find(VoiceMatcher.libraryName, env: "VELODIVE_VOICE_DIR",
                                          bundled: Bundle.main.privateFrameworksURL?.appendingPathComponent("voice"),
                                          inApp: "Contents/Frameworks/voice", dev: VoiceMatcher.devLibDirs()) else {
            loaded = 0
            loadProblem = "The voice library isn't in this copy of VeloDive."
            Log.info("voice: library not found; Only my voice is unavailable", "speech")
            return 0
        }
        guard let model = VoiceMatcher.find(VoiceMatcher.modelName, env: "VELODIVE_VOICE_MODEL",
                                            bundled: Bundle.main.resourceURL?.appendingPathComponent("Voice"),
                                            inApp: "Contents/Resources/Voice",
                                            dev: [URL(fileURLWithPath: NSHomeDirectory() + "/models/velodive-voiceprint")]) else {
            loaded = 0
            loadProblem = "The voice model isn't in this copy of VeloDive."
            Log.info("voice: model not found; Only my voice is unavailable", "speech")
            return 0
        }
        let t0 = Date()
        var err = [CChar](repeating: 0, count: 512)
        let d = csv_load(lib.path, model.path, 1, &err, Int32(err.count))
        if d > 0 {
            loaded = Int(d)
            Log.info("voice: model ready (\(d) numbers per voiceprint) in \(Int(Date().timeIntervalSince(t0) * 1000)) ms", "speech")
        } else {
            loaded = 0
            loadProblem = "The voice model didn't load (\(String(cString: err)))."
            Log.error("voice: \(loadProblem ?? "")", "speech")
        }
        return loaded ?? 0
    }

    /// `file` in the first folder that has it: the environment variable's folder (or file), the
    /// app bundle, a VeloDive.app built next to this executable (the CLI in build/), then `dev`.
    private static func find(_ file: String, env: String, bundled: URL?, inApp: String, dev: [URL]) -> URL? {
        let fm = FileManager.default
        var dirs: [URL] = []
        if let e = ProcessInfo.processInfo.environment[env], !e.isEmpty {
            if e.hasSuffix(file), fm.fileExists(atPath: e) { return URL(fileURLWithPath: e) }
            dirs.append(URL(fileURLWithPath: e, isDirectory: true))
        }
        if let b = bundled { dirs.append(b) }
        let exe = URL(fileURLWithPath: CommandLine.arguments.first ?? "").resolvingSymlinksInPath().deletingLastPathComponent()
        dirs.append(exe.appendingPathComponent("VeloDive.app").appendingPathComponent(inApp))
        dirs += dev
        for d in dirs {
            let f = d.appendingPathComponent(file)
            if fm.fileExists(atPath: f.path) { return f }
        }
        return nil
    }

    private static func devLibDirs() -> [URL] {
        let root = URL(fileURLWithPath: NSHomeDirectory() + "/models/velodive-voiceprint", isDirectory: true)
        let subs = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return subs.filter { $0.hasPrefix("sherpa-onnx") }.sorted().reversed()
            .map { root.appendingPathComponent($0).appendingPathComponent("lib") }
    }
}

extension SpeechModule {
    /// The voiceprint maker (one per process; it loads at first use).
    public static var voiceMatcher: VoiceMatching { return VoiceMatcher.shared }
}
