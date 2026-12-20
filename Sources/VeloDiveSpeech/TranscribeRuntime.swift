// The process-wide transcribe.cpp runtime: loads libtranscribe.dylib once (dlopen through
// the CTranscribe shim), registers its compute backends once, routes its log lines into
// VeloDive's log, and offers the cheap metadata-only model probe the scanner uses.

import Foundation
import CTranscribe
import VeloDiveShared

/// What a metadata-only read of a model file says (no weights, no GPU).
struct ModelProbe {
    var arch: String          // "parakeet", "whisper", "moonshine", "silero_vad", ...
    var variant: String       // "unified-en-0.6b", "whisper-base.en", ...
    var name: String          // GGUF general.name, often empty for legacy .bin
    var languages: [String]   // advertised language codes (may be a prefix of a long list)
    var languageCount: Int    // 0 = not advertised
    var roles: UInt32         // CTR_ROLE_* bits

    var isSpeechToText: Bool { roles & CTR_ROLE_ASR != 0 }
    /// true / false when the file says so, nil when it doesn't.
    var englishOnly: Bool? {
        if languageCount == 1 { return languages.first?.lowercased().hasPrefix("en") == true }
        if languageCount > 1 { return false }
        return nil
    }
}

enum TranscribeRuntime {
    private static let lock = NSLock()
    private static var loadResult: Result<Void, VeloDiveError>?
    private static var backendsReady = false

    /// transcribe_init_backends mutates the global device registry and must not overlap a
    /// model load (header contract). Loads and probes run inside `gate` (concurrently with
    /// each other); backend registration runs as a barrier.
    private static let gate = DispatchQueue(label: "com.velodive.speech.runtime-gate", attributes: .concurrent)

    /// Loads the library once (about 10 ms; no compute device is touched). Thread-safe.
    /// Fails on macOS 10.15 (the dylibs need 11+), when the files are missing, or when the
    /// library doesn't match the vendored header.
    @discardableResult
    static func load() -> Result<Void, VeloDiveError> {
        lock.lock(); defer { lock.unlock() }
        if let r = loadResult { return r }
        let r = loadOnce()
        loadResult = r
        return r
    }

    static var isAvailable: Bool {
        if case .success = load() { return true }
        return false
    }

    /// Registers the compute backends (Metal device init on Apple silicon: ~50 ms, or ~3 s on
    /// the first run of a new app build while macOS compiles and caches the shaders). Once per
    /// process; call off the main thread (TranscribeEngine.load does).
    static func prepareBackends() {
        guard isAvailable else { return }
        lock.lock()
        let done = backendsReady
        backendsReady = true
        lock.unlock()
        guard !done else { return }
        let t0 = nowMillis()
        let status = gate.sync(flags: .barrier) { ctr_init_backends() }
        let ms = Int(nowMillis() - t0)
        if status == CTR_OK {
            Log.info("speech engine backends ready in \(ms) ms", "speech")
        } else {
            Log.error("speech engine backend setup returned \(statusText(status)) after \(ms) ms; models will try the CPU", "speech")
        }
    }

    /// Reads only the header of a GGUF / ggml file. nil when the library isn't available or
    /// the file can't be read as a model (the status is returned through `status`).
    static func probe(path: String, status: inout Int32) -> ModelProbe? {
        guard isAvailable else { status = CTR_ERR_NOT_LOADED; return nil }
        var info = ctr_model_info()
        status = gate.sync { ctr_probe(path, &info) }
        guard status == CTR_OK else { return nil }
        let langs = cString(info.languages)
        return ModelProbe(arch: cString(info.arch),
                          variant: cString(info.variant),
                          name: cString(info.name),
                          languages: langs.isEmpty ? [] : langs.components(separatedBy: ","),
                          languageCount: Int(info.n_languages),
                          roles: info.roles)
    }

    /// Opens a model + session (see ctr_open), never overlapping backend registration.
    static func open(path: String, threads: Int32, session: inout OpaquePointer?) -> Int32 {
        var opened: OpaquePointer?
        let status = gate.sync { ctr_open(path, threads, false, &opened) }
        session = opened
        return status
    }

    static func statusText(_ status: Int32) -> String {
        return String(cString: ctr_status_string(status))
    }

    // MARK: - Private

    private static func loadOnce() -> Result<Void, VeloDiveError> {
        guard #available(macOS 11.0, *) else {
            Log.info("speech engine needs macOS 11+; Apple's on-device speech will be used", "speech")
            return .failure(VeloDiveError("VeloDive's speech engine needs macOS 11 or later. Apple's built-in speech is used instead."))
        }
        guard let dir = Paths.transcribeLibDir else {
            Log.error("speech engine files not found (Frameworks/transcribe, VELODIVE_TRANSCRIBE_DIR, Vendor/transcribe/lib)", "speech")
            return .failure(VeloDiveError("VeloDive's speech engine files are missing. Reinstall VeloDive, or use Apple's built-in speech."))
        }
        ctr_log_route(transcribeLogSink)
        var err = [CChar](repeating: 0, count: 512)
        let t0 = nowMillis()
        let ok = ctr_library_load(dir.path, &err, err.count)
        let ms = Int(nowMillis() - t0)
        guard ok else {
            let reason = String(cString: err)
            Log.error("speech engine failed to load in \(ms) ms: \(reason)", "speech")
            return .failure(VeloDiveError(reason.isEmpty ? "VeloDive's speech engine could not load on this Mac." : reason))
        }
        Log.info("transcribe.cpp \(String(cString: ctr_library_version())) loaded in \(ms) ms from \(dir.path)", "speech")
        return .success(())
    }

    /// Copies a fixed-size C char array (imported as a tuple) into a String, stopping at
    /// the first NUL (or at the end of the array if there is none).
    private static func cString<T>(_ tuple: T) -> String {
        return withUnsafeBytes(of: tuple) { raw -> String in
            let bytes = raw.bindMemory(to: UInt8.self)
            let end = bytes.firstIndex(of: 0) ?? bytes.count
            return String(decoding: bytes[0..<end], as: UTF8.self)
        }
    }
}

/// Library and ggml log lines. Called from any thread (including ggml workers).
/// Errors and warnings always go to VeloDive's log; chatter only with VELODIVE_SPEECH_VERBOSE=1.
private func transcribeLogSink(_ level: Int32, _ msg: UnsafePointer<CChar>?) {
    guard let msg = msg else { return }
    let text = String(cString: msg).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }
    switch level {
    case CTR_LOG_ERROR: Log.error(text, "transcribe")
    case CTR_LOG_WARN: Log.info(text, "transcribe")
    default:
        if transcribeVerbose { Log.debug(text, "transcribe") }
    }
}

private let transcribeVerbose = ProcessInfo.processInfo.environment["VELODIVE_SPEECH_VERBOSE"] == "1"
