// SpeechEngine on transcribe.cpp (GGUF Parakeet / Whisper / Moonshine and legacy
// whisper.cpp ggml-*.bin). Metal on Apple silicon, CPU on Intel or when Metal fails.
//
// Threads: every library call runs on one serial queue. The lock only guards the small
// shared state (generation, session pointer swap, flags), never a model call.
// Cancellation: unload() and a newer load() bump `generation` and raise the library's abort
// flag; work queued or finished under an older generation is dropped and its completion is
// never called.

import Foundation
import CTranscribe
import VeloDiveShared

final class TranscribeEngine: SpeechEngine {
    private let queue = DispatchQueue(label: "com.velodive.speech.transcribe", qos: .userInitiated)
    private let lock = NSLock()

    // Guarded by `lock`. The session is only created, used and freed on `queue`; the lock
    // just makes the pointer swap and the cross-thread abort safe.
    private var generation = 0
    private var session: OpaquePointer?
    private var loadingSession: OpaquePointer?   // opened, still warming up: abortable too
    private var loaded = false
    private var backendLabel = ""

    private static var threadCount: Int32 {
        return Int32(min(4, max(1, ProcessInfo.processInfo.activeProcessorCount)))
    }

    // Every engine that may hold a session, for freeAllBeforeExit(). Guarded by liveLock.
    private static let liveLock = NSLock()
    private static var live: [ObjectIdentifier: Weak] = [:]
    private struct Weak { weak var engine: TranscribeEngine? }
    private static var exiting = false                   // set once at quit: no new model work
    private static var unfreedAtExit: [DispatchSemaphore] = []   // frees that missed the deadline

    init() {
        Self.liveLock.lock()
        Self.live[ObjectIdentifier(self)] = Weak(engine: self)
        Self.liveLock.unlock()
    }

    deinit {
        Self.liveLock.lock()
        Self.live[ObjectIdentifier(self)] = nil
        Self.liveLock.unlock()
        // Queue blocks hold `self` strongly, so nothing can still be using the session here.
        if let s = session { ctr_free(s) }
    }

    /// Frees every loaded model and waits (up to `timeout` seconds in total) for it.
    /// Call before the process exits: ggml-metal's C++ static destructor aborts the process
    /// (GGML_ASSERT rsets count == 0, a crash report on every Quit) when a model is still
    /// loaded at exit().
    ///
    /// A load can't be interrupted inside the library (Metal setup takes 3-5 s on the first
    /// launch of a new build), so a free can miss the deadline. Then an exit handler is
    /// registered: it runs inside exit(), after the rest of the app's quit work and before
    /// ggml's destructors (exit handlers run newest first), and if a model is still busy it
    /// ends the process with _exit(0) instead of letting the destructor abort it.
    static func freeAllBeforeExit(timeout: Double) {
        liveLock.lock()
        exiting = true
        let engines = live.values.compactMap { $0.engine }
        liveLock.unlock()
        let deadline = DispatchTime.now() + timeout
        // Every engine at once: each free waits only behind its own queue.
        let frees: [DispatchSemaphore] = engines.map { e in
            _ = e.startNewGeneration(markUnloaded: true)   // aborts a run or warm-up in progress
            let done = DispatchSemaphore(value: 0)
            e.queue.async {
                e.freeSessionOnQueue()
                done.signal()
            }
            return done
        }
        let late = frees.filter { $0.wait(timeout: deadline) == .timedOut }
        guard !late.isEmpty else { return }
        Log.error("\(late.count) speech model(s) still loading at quit; VeloDive will skip the library's exit cleanup if they don't finish", "speech")
        liveLock.lock()
        unfreedAtExit = late
        liveLock.unlock()
        atexit { TranscribeEngine.endNowIfStillBusy() }
    }

    /// Exit handler (see freeAllBeforeExit): skips C++ static destructors while a model is
    /// still being loaded or freed on another thread.
    private static func endNowIfStillBusy() {
        liveLock.lock()
        let late = unfreedAtExit
        liveLock.unlock()
        guard late.contains(where: { $0.wait(timeout: .now()) == .timedOut }) else { return }
        fflush(stdout)
        fflush(stderr)
        Thread.sleep(forTimeInterval: 0.05)   // the logger writes on its own queue
        _exit(0)
    }

    private static var isExiting: Bool {
        liveLock.lock(); defer { liveLock.unlock() }
        return exiting
    }

    // MARK: SpeechEngine

    var displayName: String {
        lock.lock(); defer { lock.unlock() }
        return backendLabel.isEmpty ? "transcribe.cpp" : "transcribe.cpp (\(backendLabel))"
    }

    var isLoaded: Bool {
        lock.lock(); defer { lock.unlock() }
        return loaded
    }

    func load(model: SpeechModelInfo, completion: @escaping (Result<Void, Error>) -> Void) {
        let gen = startNewGeneration(markUnloaded: true)
        queue.async {
            guard self.isCurrent(gen), !Self.isExiting else { return }
            let result = self.loadOnQueue(model, gen: gen)
            DispatchQueue.main.async {
                guard self.isCurrent(gen) else { return }   // unloaded or replaced meanwhile
                completion(result)
            }
        }
    }

    func transcribe(samples: [Float], completion: @escaping (Result<String, Error>) -> Void) {
        let gen = currentGeneration()
        // VeloDive is a menu-bar app that is rarely frontmost while someone talks to it: opt out
        // of App Nap / background throttling while the user waits. (Live runs took 747-909 ms
        // for 3.5-8.8 s of audio inside the app, vs 51-76 ms in a plain process on the same Mac,
        // also with Ollama generating or after idle gaps; the time was inside ctr_run.)
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "Transcribing speech")
        queue.async {
            defer { ProcessInfo.processInfo.endActivity(activity) }
            guard let result = self.transcribeOnQueue(samples, gen: gen) else { return }
            DispatchQueue.main.async {
                guard self.isCurrent(gen) else { return }
                completion(result)
            }
        }
    }

    func unload() {
        _ = startNewGeneration(markUnloaded: true)
        queue.async {
            if self.freeSessionOnQueue() { Log.info("speech model unloaded", "speech") }
        }
    }

    // MARK: Work on `queue`

    /// Frees the published session, if any. true when there was one.
    @discardableResult
    private func freeSessionOnQueue() -> Bool {
        lock.lock()
        let old = session
        session = nil
        backendLabel = ""
        lock.unlock()
        guard let s = old else { return false }
        ctr_free(s)
        return true
    }

    private func loadOnQueue(_ model: SpeechModelInfo, gen: Int) -> Result<Void, Error> {
        let cancelled = Result<Void, Error>.failure(VeloDiveError("Loading the speech model was cancelled."))
        if case .failure(let e) = TranscribeRuntime.load() { return .failure(e) }
        guard model.format == .gguf || model.format == .ggmlBin else {
            return .failure(VeloDiveError("VeloDive can't run \(model.name) — it is not a GGUF or whisper.cpp model. Choose another speech model."))
        }
        guard FileManager.default.fileExists(atPath: model.path) else {
            return .failure(VeloDiveError("The speech model file is missing: \(model.path). Choose another model or download one."))
        }
        TranscribeRuntime.prepareBackends()   // can't be interrupted: up to ~5 s once per new build
        guard isCurrent(gen) else { return cancelled }

        // Free the previous model first: two big models at once can double memory use.
        freeSessionOnQueue()

        let t0 = nowMillis()
        var opened: OpaquePointer?
        let status = TranscribeRuntime.open(path: model.path, threads: Self.threadCount, session: &opened)
        let openMs = nowMillis() - t0
        guard status == CTR_OK, let s = opened else {
            Log.error("opening \(model.path) failed: \(TranscribeRuntime.statusText(status))", "speech")
            return .failure(VeloDiveError(Self.openFailureMessage(status, model: model)))
        }

        // Publish the session as loading so unload(), a newer load() or quit can abort the
        // warm-up; re-check the generation under the same lock so none of them is missed.
        lock.lock()
        let wantedAfterOpen = (gen == generation)
        if wantedAfterOpen { loadingSession = s }
        lock.unlock()
        guard wantedAfterOpen else {
            ctr_free(s)
            return cancelled
        }

        let backend = Self.backendName(String(cString: ctr_backend(s)))
        let t1 = nowMillis()
        let warm = warmUp(s, onGPU: backend == "Metal", gen: gen)
        let warmMs = nowMillis() - t1

        lock.lock()
        loadingSession = nil
        let stillWanted = (gen == generation)
        if stillWanted {
            session = s
            loaded = true
            backendLabel = backend
        }
        lock.unlock()
        guard stillWanted else {
            ctr_free(s)
            return cancelled
        }
        Log.info(String(format: "speech model \"%@\" ready on %@: open %.0f ms, warm-up %.0f ms (%@, %d run%@), %d threads",
                        model.name, backend, openMs, warmMs,
                        warm.status == CTR_OK ? "ok" : TranscribeRuntime.statusText(warm.status),
                        warm.runs, warm.runs == 1 ? "" : "s", Int(Self.threadCount)), "speech")
        return .success(())
    }

    /// The first runs after a load pay one-time costs: buffers, and on Metal a pipeline
    /// compile for every kernel variant a new input shape needs. macOS caches those per app,
    /// so on a normal launch one short run is enough (~25 ms). On a Mac whose shader cache
    /// is empty (first launch after install or a macOS update) the variants change with the
    /// input length, and one 0.5 s run left 90-250 ms of compiling to the user's first
    /// commands of other lengths (measured, Parakeet 0.6B on M5 Pro). So when the first run
    /// was clearly compiling, a ladder of 1, 2 and 4 s covers the other length ranges
    /// (~350 ms more, only on that launch). The input is low noise: pure zeros made Moonshine
    /// decode to its repetition limit (95 ms instead of 15 ms).
    private func warmUp(_ s: OpaquePointer, onGPU: Bool, gen: Int) -> (status: Int32, runs: Int) {
        var t0 = nowMillis()
        let status = Self.runWarmUp(s, seconds: 0.5)
        let firstMs = nowMillis() - t0
        guard onGPU, firstMs > 120, isCurrent(gen) else { return (status, 1) }

        // Slow either because it compiled pipelines or because the model is big: a repeat
        // tells them apart (compiled: the repeat is many times faster).
        t0 = nowMillis()
        _ = Self.runWarmUp(s, seconds: 0.5)
        let againMs = nowMillis() - t0
        guard firstMs > 2 * againMs + 60 else { return (status, 2) }
        var runs = 2
        for seconds in [1.0, 2.0, 4.0] {
            guard isCurrent(gen) else { break }
            _ = Self.runWarmUp(s, seconds: seconds)
            runs += 1
        }
        return (status, runs)
    }

    private static func runWarmUp(_ s: OpaquePointer, seconds: Double) -> Int32 {
        let input = lowNoise(count: Int(seconds * AudioAnalysis.sampleRate))
        return input.withUnsafeBufferPointer { ctr_run(s, $0.baseAddress, Int32($0.count), nil) }
    }

    /// Deterministic soft noise at about -58 dBFS (no speech, so nothing to decode).
    static func lowNoise(count: Int) -> [Float] {
        var out = [Float](repeating: 0, count: count)
        var state: UInt32 = 0x1234_5678
        var smooth: Float = 0
        for i in 0..<count {
            state = state &* 1_664_525 &+ 1_013_904_223
            let white = Float(Int32(bitPattern: state)) / Float(Int32.max)
            smooth = 0.7 * smooth + 0.3 * white
            out[i] = smooth * 0.0054
        }
        return out
    }

    /// nil = dropped (cancelled / superseded): the caller must not complete.
    private func transcribeOnQueue(_ samples: [Float], gen: Int) -> Result<String, Error>? {
        guard isCurrent(gen) else { return nil }
        lock.lock()
        let s = session
        lock.unlock()
        guard let sess = s else {
            return .failure(VeloDiveError("No speech model is loaded yet. Choose one in VeloDive Settings › Voice."))
        }
        let seconds = Double(samples.count) / AudioAnalysis.sampleRate
        let loudest = AudioAnalysis.loudestWindowDB(samples)
        guard loudest > AudioAnalysis.speechGateDB else {
            Log.info(String(format: "%.2f s of audio is silent (loudest %.0f dBFS): not transcribed", seconds, loudest), "speech")
            return .success("")
        }

        // Clear the abort flag, then re-check the generation: an unload() that raced us
        // either fails this check or sets the flag after we cleared it (and aborts the run).
        ctr_set_abort(sess, false)
        guard isCurrent(gen) else { return nil }

        let input = AudioAnalysis.finiteCopyIfNeeded(samples) ?? samples
        let t0 = nowMillis()
        let status = input.withUnsafeBufferPointer {
            ctr_run(sess, $0.baseAddress, Int32($0.count), nil)
        }
        let runMs = nowMillis() - t0
        let backend = Self.backendName(String(cString: ctr_backend(sess)))
        lock.lock()
        backendLabel = backend          // a mid-run Metal failure may have moved us to the CPU
        lock.unlock()

        switch status {
        case CTR_OK, CTR_ERR_OUTPUT_TRUNCATED, CTR_ERR_OUTPUT_REPETITION:
            let raw = String(cString: ctr_text(sess))
            let text = TranscriptText.clean(raw, loudestDB: loudest)
            Log.info(String(format: "transcribed %.2f s in %.0f ms on %@ (%d chars%@)", seconds, runMs, backend,
                            text.count, status == CTR_OK ? "" : ", cut short"), "speech")
            return .success(text)
        case CTR_ERR_ABORTED:
            Log.info(String(format: "transcription stopped after %.0f ms", runMs), "speech")
            return nil
        default:
            Log.error("transcription failed after \(Int(runMs)) ms: \(TranscribeRuntime.statusText(status))", "speech")
            return .failure(VeloDiveError("VeloDive couldn't turn that into text (\(TranscribeRuntime.statusText(status))). Try again."))
        }
    }

    // MARK: Generation helpers

    /// Starts a new generation and stops whatever the old one is running.
    private func startNewGeneration(markUnloaded: Bool) -> Int {
        lock.lock(); defer { lock.unlock() }
        generation += 1
        if markUnloaded { loaded = false }
        if let s = session { ctr_set_abort(s, true) }
        if let s = loadingSession { ctr_set_abort(s, true) }
        return generation
    }

    private func currentGeneration() -> Int {
        lock.lock(); defer { lock.unlock() }
        return generation
    }

    private func isCurrent(_ gen: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return gen == generation
    }

    // MARK: Messages

    /// "MTL0" / "metal" -> "Metal", "CPU" -> "CPU".
    private static func backendName(_ raw: String) -> String {
        let r = raw.lowercased()
        if r.hasPrefix("mtl") || r.contains("metal") { return "Metal" }
        if r.isEmpty { return "" }
        if r.hasPrefix("cpu") { return "CPU" }
        return raw
    }

    private static func openFailureMessage(_ status: Int32, model: SpeechModelInfo) -> String {
        switch status {
        case CTR_ERR_FILE_NOT_FOUND:
            return "The speech model file is missing: \(model.path). Choose another model or download one."
        case CTR_ERR_GGUF, CTR_ERR_UNSUPPORTED_ARCH, CTR_ERR_UNSUPPORTED_VARIANT, CTR_ERR_UNSUPPORTED_ROLE:
            return "VeloDive can't run \(model.name) — this kind of speech model isn't supported. Choose another model."
        case CTR_ERR_OOM:
            return "There isn't enough free memory to load \(model.name). Quit some apps or choose a smaller model."
        case CTR_ERR_NOT_LOADED:
            return "VeloDive's speech engine isn't available on this Mac. Use Apple's built-in speech instead."
        default:
            return "VeloDive couldn't load \(model.name) (\(TranscribeRuntime.statusText(status)))."
        }
    }
}
