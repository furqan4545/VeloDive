// The speech models VeloDive offers to download when nothing usable is on the Mac.
// All GGUF files from Handy's Hugging Face org, run by transcribe.cpp.
// Sizes and SHA-256 come from https://huggingface.co/api/models/<repo>/tree/main (lfs.oid),
// read 2026-12-18. URLs are pinned to that commit, so a later upstream change can't break
// the checksum (the file is identical to resolve/main at the time of writing).

import Foundation
import VeloDiveShared

enum SpeechCatalog {
    private struct Entry {
        let id, name, family, repo, commit, file: String
        let bytes: Int64
        let sha256: String
        let blurb: String
        let recommended: Bool
    }

    private static let entries: [Entry] = [
        // Added 2026-12-20 (the user's choice); size and sha256 from the tree API (lfs.oid) that day.
        Entry(id: "cohere-2-nano-q8", name: "Cohere Transcribe 2 Nano", family: "cohere",
              repo: "handy-computer/cohere-transcribe-2.0-nano-gguf", commit: "e964315c3683c5c767418452ccce0819f455ac11",
              file: "cohere-transcribe-2.0-nano-Q8_0.gguf", bytes: 527_797_280,
              sha256: "2afb16bce03e75f2c25aefc3dbc0eaba8734a98a6ddb3bba50147d6b6fcbcd89",
              blurb: "14 languages. Very accurate; best on Apple silicon. 528 MB.", recommended: true),
        Entry(id: "parakeet-110m-q4", name: "Parakeet Small", family: "parakeet",
              repo: "handy-computer/parakeet-tdt_ctc-110m-gguf", commit: "1c3f0d5378fdd358905cc410a93ed9e64f52d170",
              file: "parakeet-tdt_ctc-110m-Q4_K_M.gguf", bytes: 89_989_600,
              sha256: "486414fd90185a8c8a4ced7c123cfb133ff4f7958426c6b8bd9049946b56b448",
              blurb: "English. Fast and accurate on any Mac. 90 MB.", recommended: false),
        Entry(id: "whisper-small-q4", name: "Whisper Small", family: "whisper",
              repo: "handy-computer/whisper-small-gguf", commit: "4afdc7942ecf1997f359deae48a63506b062eac4",
              file: "whisper-small-Q4_K_M.gguf", bytes: 171_630_656,
              sha256: "b204d2005a3e5d4fe6153bd61e5e8b32e757ff7b017ac8f61c6f051c2f80e939",
              blurb: "99 languages. A little slower than Parakeet. 172 MB.", recommended: false),
        Entry(id: "moonshine-tiny-q8", name: "Moonshine Tiny", family: "moonshine",
              repo: "handy-computer/moonshine-tiny-gguf", commit: "c71a93b8f1cb2b7f7336f31bb54bc96960c16f41",
              file: "moonshine-tiny-Q8_0.gguf", bytes: 35_466_912,
              sha256: "2fd348d7b38f97d309cc3ec6848f3f57f537b80244950f07d2637e463f95a3a1",
              blurb: "English. The smallest download; less accurate. 35 MB.", recommended: false),
        Entry(id: "parakeet-0.6b-v2-q4", name: "Parakeet Best", family: "parakeet",
              repo: "handy-computer/parakeet-tdt-0.6b-v2-gguf", commit: "58239cf6d0ecb0af921e7936c1e5e0a8dba91dbb",
              file: "parakeet-tdt-0.6b-v2-Q4_K_M.gguf", bytes: 475_491_840,
              sha256: "4853f9653f641d376e6f7de65d73c7a34a73677704a606727bf51acc83f999f3",
              blurb: "English. The most accurate; best on Apple silicon. 475 MB.", recommended: false),
    ]

    static var options: [SpeechDownloadOption] {
        return entries.map { e in
            SpeechDownloadOption(id: e.id, name: e.name, family: e.family,
                                 url: URL(string: "https://huggingface.co/\(e.repo)/resolve/\(e.commit)/\(e.file)")!,
                                 fileName: e.file, sizeBytes: e.bytes, sha256: e.sha256,
                                 blurb: e.blurb, recommended: e.recommended)
        }
    }
}
