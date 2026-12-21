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
    static let length = 48387994
    static let sha256 = "0bf34071cd9cb7a25edcd5129e11473d297becdf3ffb1305b515eecf62ff35b3"
    static let signature = "mZ5J2I9uaYjH7lCXdXEUAkHO7yDtLzeghjUrqkAhHAnrCSdR1h6gRC08lGvMOUyytqRTdy3YD3+IgKP1GS8ODA=="
    static let modelSHA256 = "98daf9bcf1c8abf3db374fec4c27a5eda7c58705bb3f180d057b085a72a88bb5"
    static let team = "37P86CG9SS"
}
