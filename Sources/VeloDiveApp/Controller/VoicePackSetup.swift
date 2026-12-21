// The voice engine behind Only Listen to My Voice is a one-time download, not part of VeloDive.app (22 Dec 2026: the
// app went from 124 MB to about 26 MB). Turning the feature on (Settings › Hands-Free, the setup window's My Voice
// step, or the CLI) downloads it when it isn't on this Mac yet, and so does a launch with the feature already on (a
// copy updated from a version that had the engine inside). VoicePackInstaller does the work on a background queue;
// store.voicePack carries the progress, a failure (Try Again) or Cancel back to the My Voice card. Nothing else waits
// for it: hands-free acts on every phrase until the engine is in.

import Foundation
import VeloDiveShared

extension VeloDiveAppController {
    /// Where the engine stands, from disk (a few file checks). A download in progress, or the failure it ended with,
    /// stays as it is.
    func refreshVoicePack() {
        if store.voicePack.isBusy { return }
        let info = VoicePack.current
        let total = Int64(max(0, info.length))
        if VoicePack.engineOnDisk {
            store.voicePack = .init(phase: .ready, total: total)
        } else if let why = VoicePackInstaller.unavailableReason(info, keys: VoicePackInstaller.keys(for: info)) {
            store.voicePack = .init(phase: .unavailable(why), total: total)
        } else if case .failed = store.voicePack.phase {
            return
        } else {
            store.voicePack = .init(phase: .needed, total: total)
        }
    }

    /// Only Listen to My Voice is on: download the engine if it isn't here (again after a failure: the person asked).
    func ensureVoicePack() {
        refreshVoicePack()
        switch store.voicePack.phase {
        case .needed, .failed: downloadVoicePack()
        default: break
        }
    }

    func downloadVoicePack() {
        guard !store.voicePack.isBusy else { return }
        if case .failed = store.voicePack.phase { store.voicePack.phase = .needed }
        refreshVoicePack()
        guard store.voicePack.phase == .needed else { return }
        let info = VoicePack.current
        let keys = VoicePackInstaller.keys(for: info)
        let cancellation = TransferCancellation()
        voicePackCancellation = cancellation
        voicePackToken += 1
        let token = voicePackToken
        let total = Int64(info.length)
        store.voicePack = .init(phase: .downloading, received: 0, total: total)
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        Log.info("voice pack \(info.version): downloading \(info.length) bytes from \(info.url?.host ?? "?")", "voice")
        let started = nowMillis()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let outcome: Result<URL, Error>
            do {
                let folder = try VoicePackInstaller.install(info, keys: keys, userAgent: "VeloDive/\(version)", cancellation: cancellation,
                                                            progress: { received in
                    DispatchQueue.main.async {
                        guard let self = self, self.voicePackToken == token, self.store.voicePack.phase == .downloading else { return }
                        self.store.voicePack.received = received
                    }
                }, verifying: {
                    DispatchQueue.main.async {
                        guard let self = self, self.voicePackToken == token else { return }
                        self.store.voicePack = .init(phase: .installing, received: total, total: total)
                    }
                })
                outcome = .success(folder)
            } catch {
                outcome = .failure(error)
            }
            DispatchQueue.main.async {
                guard let self = self, self.voicePackToken == token else { return }
                self.voicePackCancellation = nil
                self.voicePackFinished(outcome, info: info, seconds: (nowMillis() - started) / 1000)
            }
        }
    }

    func cancelVoicePackDownload() {
        guard store.voicePack.phase == .downloading else { return }
        voicePackCancellation?.cancel()
        voicePackCancellation = nil
        voicePackToken += 1          // what the transfer says from here on is ignored
        Log.info("voice pack: download canceled", "voice")
        store.voicePack = .init(phase: .needed, total: store.voicePack.total)
        refreshVoicePack()
    }

    private func voicePackFinished(_ outcome: Result<URL, Error>, info: VoicePackInfo, seconds: Double) {
        switch outcome {
        case .success(let folder):
            Log.info(String(format: "voice pack %d: installed in %.1f s (%@)", info.version, seconds, folder.path), "voice")
            store.voicePack = .init(phase: .ready, received: Int64(info.length), total: Int64(info.length))
            store.voiceNote = nil
            // Load it now, off the main thread, so the first phrase doesn't wait (and a problem shows at once).
            guard let voice = deps.voice else { return }
            voice.reload()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let ok = voice.available
                let problem = ok ? nil : voice.problem
                DispatchQueue.main.async { if let p = problem { self?.store.voiceNote = p } }
            }
        case .failure(let error):
            if case UpdateError.canceled? = error as? UpdateError {
                store.voicePack = .init(phase: .needed, total: Int64(info.length))
                refreshVoicePack()
                return
            }
            let why = VoicePackInstaller.describe(error)
            Log.error("voice pack \(info.version): \(why)", "voice")
            store.voicePack = .init(phase: .failed(why), total: Int64(info.length))
        }
    }
}
