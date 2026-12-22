// Moving on from Caramel-2, the voice up to 1.0.12 (2.6 GB in ~/models/caramel-2, its server in
// ~/models/caramel-tools): a Mac that has it gets Kokoro (290 MB) by itself when replies are spoken, and then
// the old voice goes to the Trash. Cancelling the download is remembered: the voice step offers it again.

import AppKit
import VeloDiveShared

enum OldVoice {
    private static let models = URL(fileURLWithPath: LocalModel.models)
    private static let server = models.appendingPathComponent("caramel-tools/velodive_voice_server.py")

    /// VeloDive put it there: its own server script lies beside it.
    static var isHere: Bool { FileManager.default.fileExists(atPath: server.path) }

    /// Ends its server and puts its two folders in the Trash, with the short lines it made.
    static func putInTrash() {
        DispatchQueue.global(qos: .utility).async {
            guard isHere else { return }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            p.arguments = ["-f", server.path]
            if (try? p.run()) != nil { p.waitUntilExit() }
            let fm = FileManager.default
            // The folder with its script last: until it is gone, the next start tries again.
            for name in ["caramel-2", "caramel-tools"] {
                let folder = models.appendingPathComponent(name)
                guard fm.fileExists(atPath: folder.path) else { continue }
                do { try fm.trashItem(at: folder, resultingItemURL: nil) } catch {
                    Log.error("old voice: \(name) couldn't go to the Trash: \(error.localizedDescription)", "talk")
                    return
                }
            }
            let clips = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("VeloDive/voice-clips")
            for f in (try? fm.contentsOfDirectory(at: clips, includingPropertiesForKeys: nil)) ?? [] where f.lastPathComponent.hasPrefix("caramel-2-") {
                try? fm.removeItem(at: f)
            }
            Log.info("old voice: in the Trash", "talk")
        }
    }
}

extension VeloDiveAppController {
    static let newVoiceDeclinedKey = "voice.newVoiceDeclined"

    /// At launch, on a Mac with the old voice.
    func moveOnFromOldVoice() {
        guard OldVoice.isHere else { return }
        if LocalModel.kokoro.isInstalled { OldVoice.putInTrash(); return }
        guard settings.talkBack, naturalVoicePossible, !settings.defaults.bool(forKey: VeloDiveAppController.newVoiceDeclinedKey) else { return }
        Log.info("old voice: downloading the new one", "talk")
        installLocalModel(.kokoro)
    }

    /// The voice can run here.
    var naturalVoicePossible: Bool { LocalModel.lacking == nil }
}
