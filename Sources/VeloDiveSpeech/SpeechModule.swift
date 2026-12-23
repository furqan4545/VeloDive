// Public entry point of the speech module: microphone, model detection, downloads and the
// two engines (transcribe.cpp, Apple's on-device recognizer). Everything else in this
// target is internal; the app and the CLI use only these factories and the shared contract.

import Foundation
import VeloDiveShared

public enum SpeechModule {
    /// The push-to-talk microphone. Call prepare() at launch (once mic access is granted).
    public static func makeRecorder() -> AudioCapturing {
        return AudioRecorder()
    }

    /// Hands-free mode: the mic stays open and voice-activity detection hands over each
    /// finished phrase (16 kHz mono). Nothing is opened until start(); stop() closes the mic.
    /// Pause it while push to talk records (both can run at once on macOS).
    public static func makeListener() -> ContinuousListening {
        return HandsFreeListener()
    }

    #if DEBUG
    /// Tests: the same listener, with a recording (16 kHz mono) played at real speed and then silence in place of
    /// the microphone, which is never opened. `own`: VeloDive's voice as it is played meanwhile.
    public static func makeListener(playing samples: [Float], own: [Float]? = nil) -> ContinuousListening {
        return HandsFreeListener(playing: samples, own: own)
    }
    #endif

    /// Finds speech models on this Mac. scan() is synchronous (< 1 s): call it off main.
    public static func makeScanner() -> SpeechModelScanning {
        return SpeechModelScanner()
    }

    /// Apple's recognizer for `.appleBuiltIn`, transcribe.cpp for everything else
    /// (formats it can't run fail in load() with a plain message).
    public static func makeEngine(for model: SpeechModelInfo) -> SpeechEngine {
        return model.format == .appleBuiltIn ? AppleSpeechEngine() : TranscribeEngine()
    }

    /// Downloads catalog models into Paths.models.
    public static func makeDownloader() -> ModelDownloading {
        return ModelDownloader()
    }

    /// Same, into another folder (tests, or a user-chosen location).
    public static func makeDownloader(destination: URL) -> ModelDownloading {
        return ModelDownloader(destinationDir: destination)
    }

    /// The download menu shown when nothing runnable is installed (exact sizes + SHA-256).
    public static var catalog: [SpeechDownloadOption] {
        return SpeechCatalog.options
    }

    /// Apple's on-device recognizer as a model choice; nil when this Mac can't recognize
    /// speech on device or Speech Recognition was denied. Never prompts.
    public static func appleBuiltInModel() -> SpeechModelInfo? {
        return AppleSpeechSupport.builtInModel()
    }

    /// True when the transcribe.cpp library loads on this Mac (macOS 11+, files present).
    /// The first call dlopens it (~10 ms); later calls are free.
    public static var engineAvailable: Bool {
        return TranscribeRuntime.isAvailable
    }

    /// Describes one model file (e.g. `velodive-cli transcribe --model <path>`): magic bytes
    /// checked and probed like a scan. nil when it isn't a GGUF / whisper.cpp model.
    public static func describeModel(atPath path: String) -> SpeechModelInfo? {
        return SpeechModelScanner.describe(fileAt: path, source: "Chosen file")
    }

    /// Frees every loaded transcribe.cpp model, waiting up to `timeout` seconds. Call it from
    /// applicationWillTerminate (or before exit() in any tool): a model still loaded at
    /// exit() makes ggml-metal's static destructor abort the process.
    public static func prepareForExit(timeout: Double = 1.5) {
        TranscribeEngine.freeAllBeforeExit(timeout: timeout)
    }

    /// Reads an audio file (WAV, AIFF, CAF, M4A, ...) as 16 kHz mono Float32 (max 10 min).
    public static func loadAudio(contentsOf url: URL) throws -> [Float] {
        return try AudioFileReader.read16kMono(url)
    }
}
