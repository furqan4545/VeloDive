// The voice pack this copy of VeloDive downloads for "Only Listen to My Voice" (VoicePack.swift), pinned at build time.
// scripts/make-voice-pack.sh writes this file from the pack it made (don't edit it by hand): the pack's number, its
// address on GitHub (the release voicepack-<n>, never "latest"), its exact length, its SHA-256, the Ed25519 signature
// made with the update key (checked against Info.plist's VDUpdatePublicKey), the SHA-256 of the speaker model inside
// it, and the team whose Developer ID signs its libraries.
//
// An empty sha256 means no pack has been made for this build yet: the feature then says it isn't available, and
// scripts/release.sh refuses to publish.

enum VoicePackPin {
    static let version = 1
    static let url = "https://github.com/furqan4545/VeloDive/releases/download/voicepack-1/VeloDive-VoicePack-1.zip"
    static let length = 0
    static let sha256 = ""
    static let signature = ""
    static let modelSHA256 = ""
    static let team = "37P86CG9SS"
}
