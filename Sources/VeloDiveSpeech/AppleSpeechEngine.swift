// SpeechEngine on Apple's SFSpeechRecognizer, strictly on device: it is only used when the
// recognizer reports supportsOnDeviceRecognition, and every request sets
// requiresOnDeviceRecognition, so audio never goes to Apple's servers.
// Fixes Freefall's version (app/Sources/FreefallClient/OnDeviceSpeech.swift): the recognizer
// is kept alive for the whole task, and a timeout (6 s, longer for long clips) means it can
// never hang. Only a final result counts: a timeout or an error mid-way is a failure, never
// the last partial text (a cut-off command must not run).
//
// Permission: load() never asks (it runs at launch, before onboarding has explained
// anything). Speech Recognition is asked for in context, the first time something is
// transcribed (the app asks before calling transcribe; this engine asks for other callers).
//
// Threads: all state lives on the main queue (entry points hop there); the recognizer
// delivers its callbacks on a private serial OperationQueue.

import AVFoundation
import Foundation
import Speech
import VeloDiveShared

enum AppleSpeechSupport {
    /// Apple's on-device recognizer as a model choice, or nil when this Mac can't recognize
    /// speech on device (no on-device assets for the language) or Speech Recognition was
    /// denied. Never prompts. Tries the Mac's language first, then US English.
    /// Takes ~10-70 ms (recognizer asset lookup): call it off the main thread.
    static func builtInModel() -> SpeechModelInfo? {
        let status = SFSpeechRecognizer.authorizationStatus()
        if status == .denied || status == .restricted { return nil }
        for locale in candidateLocales() {
            guard let r = SFSpeechRecognizer(locale: locale), r.supportsOnDeviceRecognition else { continue }
            let id = r.locale.identifier
            let language = Locale.current.localizedString(forIdentifier: id) ?? id
            let english = id.lowercased().hasPrefix("en")
            return SpeechModelInfo(id: "apple:\(id)",
                                   name: "Apple Speech (\(language))",
                                   family: "apple", path: "", sizeBytes: 0,
                                   format: .appleBuiltIn, source: "Built into macOS",
                                   runnable: true,
                                   note: "On device. Less accurate than Parakeet or Whisper; no download needed.",
                                   englishOnly: english)
        }
        return nil
    }

    static func candidateLocales() -> [Locale] {
        var out = [Locale.current]
        if Locale.current.identifier != "en_US" { out.append(Locale(identifier: "en_US")) }
        return out
    }

    /// "apple:en_US" -> en_US. Anything else -> the Mac's locale.
    static func locale(fromModelID id: String) -> Locale {
        guard id.hasPrefix("apple:") else { return Locale.current }
        let ident = String(id.dropFirst("apple:".count))
        return ident.isEmpty ? Locale.current : Locale(identifier: ident)
    }
}

final class AppleSpeechEngine: SpeechEngine {
    let displayName = "Apple Speech (built in)"

    /// At least 6 s; long clips get more (on-device recognition on Intel is slow).
    private static func timeoutSeconds(forAudioSeconds seconds: Double) -> Double {
        return max(6, 3 + 0.5 * seconds)
    }
    private static let permissionMessage = "VeloDive can't use Apple's speech recognition — turn on VeloDive in System Settings › Privacy & Security › Speech Recognition."
    private static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                              channels: 1, interleaved: false)!

    private let stateLock = NSLock()
    private var loadedFlag = false

    // Main queue only.
    private var recognizer: SFSpeechRecognizer?
    private var task: SFSpeechRecognitionTask?
    private var generation = 0
    private let callbackQueue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        q.name = "com.velodive.speech.apple"
        return q
    }()

    var isLoaded: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return loadedFlag
    }

    func load(model: SpeechModelInfo, completion: @escaping (Result<Void, Error>) -> Void) {
        onMain {
            self.generation += 1
            let gen = self.generation
            self.task?.cancel()
            self.task = nil
            self.setLoaded(false)
            let locale = AppleSpeechSupport.locale(fromModelID: model.id)
            // Creating a recognizer can take ~70 ms (asset lookup): keep it off the main thread.
            DispatchQueue.global(qos: .userInitiated).async {
                let made = SFSpeechRecognizer(locale: locale)
                let onDevice = made?.supportsOnDeviceRecognition ?? false
                let status = SFSpeechRecognizer.authorizationStatus()
                DispatchQueue.main.async {
                    guard gen == self.generation else { return }
                    guard let r = made, onDevice else {
                        let name = Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
                        completion(.failure(VeloDiveError("Apple's on-device speech isn't available for \(name) on this Mac. Turn on Dictation for that language in System Settings › Keyboard, or download a VeloDive speech model.")))
                        return
                    }
                    // Undecided is fine here: the question comes at the first transcription.
                    guard status == .authorized || status == .notDetermined else {
                        completion(.failure(VeloDiveError(Self.permissionMessage)))
                        return
                    }
                    r.queue = self.callbackQueue
                    r.defaultTaskHint = .dictation
                    self.recognizer = r
                    self.setLoaded(true)
                    Log.info("Apple on-device speech ready (\(r.locale.identifier))\(status == .notDetermined ? "; Speech Recognition will be asked for at first use" : "")", "speech")
                    completion(.success(()))
                }
            }
        }
    }

    func transcribe(samples: [Float], completion: @escaping (Result<String, Error>) -> Void) {
        onMain { self.startTask(samples, completion: completion) }
    }

    func unload() {
        onMain {
            self.generation += 1
            self.task?.cancel()
            self.task = nil
            self.recognizer = nil
            self.setLoaded(false)
        }
    }

    // MARK: - Private (main queue)

    private func startTask(_ samples: [Float], completion: @escaping (Result<String, Error>) -> Void) {
        guard let recognizer = recognizer, recognizer.supportsOnDeviceRecognition else {
            completion(.failure(VeloDiveError("Apple's on-device speech isn't ready. Choose a speech model in VeloDive Settings › Voice.")))
            return
        }
        let loudest = AudioAnalysis.loudestWindowDB(samples)
        guard loudest > AudioAnalysis.speechGateDB,
              let buffer = Self.makeBuffer(AudioAnalysis.finiteCopyIfNeeded(samples) ?? samples) else {
            completion(.success(""))
            return
        }

        task?.cancel()
        task = nil
        generation += 1
        let gen = generation
        // Asks only when still undecided: this is the first use, so the question is in context.
        authorize(SFSpeechRecognizer.authorizationStatus()) { [weak self] granted in
            guard let self = self, gen == self.generation else { return }
            guard granted else {
                completion(.failure(VeloDiveError(Self.permissionMessage)))
                return
            }
            self.runTask(recognizer, buffer: buffer, seconds: Double(samples.count) / 16_000,
                         loudest: loudest, gen: gen, completion: completion)
        }
    }

    private func runTask(_ recognizer: SFSpeechRecognizer, buffer: AVAudioPCMBuffer, seconds: Double,
                         loudest: Double, gen: Int, completion: @escaping (Result<String, Error>) -> Void) {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true      // never Apple's servers
        request.contextualStrings = ["VeloDive"]        // a made-up name: help the recognizer spell it
        request.shouldReportPartialResults = true       // partial text is only counted for the log
        if #available(macOS 13.0, *) { request.addsPunctuation = true }
        request.append(buffer)
        request.endAudio()

        let t0 = nowMillis()
        var finished = false
        var lastPartial = ""

        // Runs on main: delivers once, and only for the current generation.
        let finish: (Result<String, Error>) -> Void = { [weak self] result in
            guard let self = self, !finished else { return }
            finished = true
            if gen == self.generation { self.task = nil }
            guard gen == self.generation else { return }
            if case .success(let text) = result {
                Log.info(String(format: "Apple speech: %.2f s in %.0f ms (%d chars)",
                                seconds, nowMillis() - t0, text.count), "speech")
            }
            completion(result)
        }

        task = recognizer.recognitionTask(with: request) { result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            DispatchQueue.main.async {
                if let t = text, !t.isEmpty { lastPartial = t }
                if isFinal {
                    finish(.success(TranscriptText.clean(text ?? lastPartial, loudestDB: loudest)))
                } else if let error = error {
                    if lastPartial.isEmpty && Self.isNoSpeech(error) {
                        finish(.success(""))
                        return
                    }
                    // A partial may be the first half of the command ("delete the files in
                    // Downloads" of "... except the PDFs"): never hand it on as the result.
                    Log.error("Apple speech failed (\(lastPartial.count) chars of partial text dropped): \(error.localizedDescription)", "speech")
                    finish(.failure(VeloDiveError(lastPartial.isEmpty
                        ? "Apple's speech recognition failed: \(error.localizedDescription)"
                        : "Apple's speech recognition stopped before it finished. Try again.")))
                }
            }
        }

        let timeout = Self.timeoutSeconds(forAudioSeconds: seconds)
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self = self, !finished, gen == self.generation else { return }
            self.task?.cancel()
            Log.error(String(format: "Apple speech: no final result after %.0f s (%d chars of partial text dropped)",
                             timeout, lastPartial.count), "speech")
            finish(.failure(VeloDiveError("Apple's speech recognition took too long. Try again.")))
        }
    }

    /// Asks once when undecided (needs NSSpeechRecognitionUsageDescription in Info.plist,
    /// or macOS kills the process; without it we fail with a message instead).
    private func authorize(_ status: SFSpeechRecognizerAuthorizationStatus, _ done: @escaping (Bool) -> Void) {
        switch status {
        case .authorized:
            done(true)
        case .notDetermined:
            guard Bundle.main.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") != nil else {
                Log.error("NSSpeechRecognitionUsageDescription missing from Info.plist: can't ask for Speech Recognition", "speech")
                done(false)
                return
            }
            SFSpeechRecognizer.requestAuthorization { status in
                DispatchQueue.main.async { done(status == .authorized) }
            }
        default:
            done(false)
        }
    }

    private static func makeBuffer(_ samples: [Float]) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty,
              let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let dst = buf.floatChannelData?[0] else { return nil }
        samples.withUnsafeBufferPointer { src in
            if let base = src.baseAddress { memcpy(dst, base, samples.count * MemoryLayout<Float>.size) }
        }
        buf.frameLength = AVAudioFrameCount(samples.count)
        return buf
    }

    /// kAFAssistantErrorDomain 1110 = "No speech detected".
    private static func isNoSpeech(_ error: Error) -> Bool {
        let e = error as NSError
        return e.domain == "kAFAssistantErrorDomain" && e.code == 1110
    }

    private func setLoaded(_ v: Bool) {
        stateLock.lock(); loadedFlag = v; stateLock.unlock()
    }

    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }
}
