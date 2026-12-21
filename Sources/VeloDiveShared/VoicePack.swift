// The voice pack: the engine behind "Only Listen to My Voice" (sherpa-onnx's C API, its onnxruntime and the CAM++
// speaker model, about 98 MB unpacked), kept out of VeloDive.app and downloaded once when the person turns the
// feature on (VeloDiveApp/Updates/VoicePackInstaller.swift). It is installed in
//
//   ~/Library/Application Support/VeloDive/VoicePack/<pack version>/
//       libsherpa-onnx-c-api.dylib  libonnxruntime.dylib  campplus_en_voxceleb_16k.onnx  .pack-sha256
//
// .pack-sha256 names the download it came from: a folder from another pack with the same number (a test pack, say)
// isn't used. Everything here is cheap (a few file checks) and safe from any thread.
//
// Debug builds only (never a released copy), for testing a pack made by scripts/make-voice-pack.sh --dry-run:
//   VELODIVE_VOICE_PACK_PIN   a pin file (KEY=value lines, as make-voice-pack.sh writes voice-pack.pin) used instead
//                             of VoicePackPin, with the throwaway key that signed the test pack
//   VELODIVE_VOICE_PACK_URL   the pack's address instead (https, or http://localhost)
//   VELODIVE_VOICE_PACK_ROOT  the folder packs are installed in instead of Application Support

import Foundation

/// One voice pack: what this copy downloads and how it checks it.
public struct VoicePackInfo: Equatable {
    public var version: Int
    public var url: URL?
    /// The ZIP's exact length in bytes.
    public var length: Int
    public var sha256: String
    /// Ed25519 signature of the ZIP made with the update key (64 bytes), or nil.
    public var signature: Data?
    /// SHA-256 of the speaker model inside, checked again each time it loads.
    public var modelSHA256: String
    /// The team whose Developer ID signs the pack's libraries.
    public var team: String
    /// A test pin's own key (debug builds only), trusted instead of VDUpdatePublicKey.
    public var testPublicKeys: String?

    /// Every value a download needs is there (a build made before the first pack has none).
    public var isPinned: Bool {
        guard let u = url, length > 0, length <= VoicePack.maxBytes, signature?.count == 64 else { return false }
        return VoicePack.isHex64(sha256) && VoicePack.isHex64(modelSHA256) && (u.scheme == "https" || u.scheme == "http")
    }
}

public enum VoicePack {
    public static let libraryName = "libsherpa-onnx-c-api.dylib"
    public static let runtimeName = "libonnxruntime.dylib"
    public static let modelName = "campplus_en_voxceleb_16k.onnx"
    /// The files a pack holds, nothing more.
    public static let files = [libraryName, runtimeName, modelName]
    /// The folder inside the ZIP that holds them.
    public static let zipFolder = "VoicePack"
    /// Written after a pack is installed: the ZIP's SHA-256.
    public static let marker = ".pack-sha256"
    /// No pack is larger (the first is about 45 MB).
    public static let maxBytes = 256 * 1024 * 1024

    static func isHex64(_ s: String) -> Bool {
        s.count == 64 && s.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "0123456789abcdef").contains($0) }
    }

    /// The pack this build downloads: VoicePackPin, or in a debug build a test pin from the environment.
    public static var current: VoicePackInfo {
        var info = VoicePackInfo(version: VoicePackPin.version, url: URL(string: VoicePackPin.url), length: VoicePackPin.length,
                                 sha256: VoicePackPin.sha256.lowercased(), signature: Data(base64Encoded: VoicePackPin.signature),
                                 modelSHA256: VoicePackPin.modelSHA256.lowercased(), team: VoicePackPin.team, testPublicKeys: nil)
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        if let path = env["VELODIVE_VOICE_PACK_PIN"], !path.isEmpty, let test = pin(file: URL(fileURLWithPath: path)) {
            info = test
        }
        if let u = env["VELODIVE_VOICE_PACK_URL"], !u.isEmpty { info.url = URL(string: u) }
        #endif
        return info
    }

    /// A pin file: VOICE_PACK_VERSION, _URL, _LENGTH, _SHA256, _SIGNATURE, _MODEL_SHA256, _TEAM and (a test pack)
    /// _TEST_PUBLIC_KEY, one KEY=value per line. Nil when it can't be read.
    public static func pin(file: URL) -> VoicePackInfo? {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        var values: [String: String] = [:]
        for line in text.split(whereSeparator: { $0.isNewline }) {
            let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2, !line.hasPrefix("#") { values[parts[0].trimmingCharacters(in: .whitespaces)] = parts[1].trimmingCharacters(in: .whitespaces) }
        }
        guard let v = values["VOICE_PACK_VERSION"].flatMap(Int.init), v > 0 else { return nil }
        return VoicePackInfo(version: v, url: values["VOICE_PACK_URL"].flatMap(URL.init(string:)),
                             length: values["VOICE_PACK_LENGTH"].flatMap(Int.init) ?? 0,
                             sha256: (values["VOICE_PACK_SHA256"] ?? "").lowercased(),
                             signature: values["VOICE_PACK_SIGNATURE"].flatMap { Data(base64Encoded: $0) },
                             modelSHA256: (values["VOICE_PACK_MODEL_SHA256"] ?? "").lowercased(),
                             team: values["VOICE_PACK_TEAM"] ?? VoicePackPin.team,
                             testPublicKeys: values["VOICE_PACK_TEST_PUBLIC_KEY"].flatMap { $0.isEmpty ? nil : $0 })
    }

    /// ~/Library/Application Support/VeloDive/VoicePack (not created here).
    public static var root: URL {
        #if DEBUG
        if let r = ProcessInfo.processInfo.environment["VELODIVE_VOICE_PACK_ROOT"], !r.isEmpty {
            return URL(fileURLWithPath: r, isDirectory: true)
        }
        #endif
        return Paths.appSupport.appendingPathComponent("VoicePack", isDirectory: true)
    }

    public static func folder(_ version: Int) -> URL { root.appendingPathComponent(String(version), isDirectory: true) }

    /// The installed folder of `info` when every file is there and it came from that very download.
    public static func installedFolder(_ info: VoicePackInfo = current) -> URL? {
        let dir = folder(info.version)
        let fm = FileManager.default
        guard files.allSatisfy({ fm.fileExists(atPath: dir.appendingPathComponent($0).path) }),
              let mark = try? String(contentsOf: dir.appendingPathComponent(marker), encoding: .utf8),
              !info.sha256.isEmpty, mark.trimmingCharacters(in: .whitespacesAndNewlines) == info.sha256 else { return nil }
        return dir
    }

    /// The engine inside this app bundle (a full build, scripts/build.sh with VELODIVE_VOICE_PACK=1): the libraries'
    /// folder and the model, when all three files are there.
    public static var bundled: (libraries: URL, model: URL)? {
        guard let libs = Bundle.main.privateFrameworksURL?.appendingPathComponent("voice", isDirectory: true),
              let model = Bundle.main.resourceURL?.appendingPathComponent("Voice/\(modelName)") else { return nil }
        let fm = FileManager.default
        guard fm.fileExists(atPath: libs.appendingPathComponent(libraryName).path),
              fm.fileExists(atPath: libs.appendingPathComponent(runtimeName).path),
              fm.fileExists(atPath: model.path) else { return nil }
        return (libs, model)
    }

    /// The engine is on this Mac: in the bundle, or the pack installed.
    public static var engineOnDisk: Bool { bundled != nil || installedFolder() != nil }
}
