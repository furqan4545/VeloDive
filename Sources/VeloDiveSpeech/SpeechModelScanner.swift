// Finds speech-to-text models already on this Mac, before VeloDive ever offers a download.
//
// Where it looks (in priority order; the first copy of a file wins):
//   VeloDive's own folder, other dictation apps (Hex, Handy, VoiceInk, MacWhisper, Superwhisper,
//   Buzz, FluidAudio, Freefall), whisper.cpp caches, ~/models, the Hugging Face cache
//   (snapshots/*, symlinks into blobs), and Spotlight (mdfind, 1.5 s cap) for ggml-*.bin and
//   speech *.gguf files anywhere else.
// It never enumerates or opens files in ~/Library/Containers (macOS asks the user before an app
// reads other apps' data) or the Desktop / Documents / Downloads / iCloud folders (each one
// prompts too): files there come only from Spotlight and are judged by name and size.
//
// Runnable = GGUF or whisper.cpp ggml with valid magic bytes, confirmed (when the engine is
// available) by transcribe.cpp's metadata-only probe, which also gives arch and languages.
// Other formats (sherpa-onnx ONNX, Core ML, MLX, faster-whisper CTranslate2, Transformers)
// are reported with runnable = false and a plain note.

import CTranscribe
import Darwin
import Foundation
import VeloDiveShared

final class SpeechModelScanner: SpeechModelScanning {
    struct Root {
        let url: URL
        let source: String
        let depth: Int
    }

    static let spotlightLimitMillis = 1_500.0
    /// Deliberately broad: Spotlight's wildcard matching breaks on "-" ("ggml-*.bin" finds
    /// nothing) and its word matching is fuzzy, so names are filtered in consider().
    static let spotlightQuery = #"kMDItemFSName == "ggml*" || kMDItemFSName == "*.gguf""#

    private let home: URL
    private let useSpotlight: Bool

    init(home: URL = URL(fileURLWithPath: NSHomeDirectory()), useSpotlight: Bool = true) {
        self.home = home
        self.useSpotlight = useSpotlight
    }

    // MARK: - SpeechModelScanning

    func scan() -> [SpeechModelInfo] {
        let t0 = nowMillis()
        var spotlight: SpotlightSearch?
        if useSpotlight {
            spotlight = SpotlightSearch(query: Self.spotlightQuery)
            spotlight?.start()                        // runs while the folders are walked
        }

        let collector = ModelCollector(home: home.path)
        for root in roots() { collector.walk(root.url, source: root.source, depth: root.depth) }
        let tFolders = nowMillis()
        for hub in hubCaches() { collector.scanHubCache(hub) }
        let tHub = nowMillis()
        var spotHits = 0
        if let s = spotlight {
            let paths = s.results(deadline: t0 + Self.spotlightLimitMillis)
            spotHits = paths.count
            for p in paths {
                collector.consider(file: URL(fileURLWithPath: p), source: "Spotlight search", hint: "")
            }
        }
        let tSpot = nowMillis()
        let models = SpeechModelRanking.sorted(collector.finish())
        let tEnd = nowMillis()

        Log.info(String(format: "speech scan: %d found (%d runnable) in %.0f ms [folders %.0f, HF cache %.0f, Spotlight %.0f (%d hits), probe %.0f]",
                        models.count, models.filter { $0.runnable }.count, tEnd - t0,
                        tFolders - t0, tHub - tFolders, tSpot - tHub, spotHits, tEnd - tSpot), "speech")
        return models
    }

    func describe(fileAt path: String) -> SpeechModelInfo? {
        SpeechModelScanner.describe(fileAt: path, source: "Your file")
    }

    func best(from models: [SpeechModelInfo]) -> SpeechModelInfo? {
        return SpeechModelRanking.best(from: models)
    }

    /// One file (a download that just finished, or a path given on the command line):
    /// validated and probed like a scan would. nil when it isn't a runnable-format model.
    static func describe(fileAt path: String, source: String) -> SpeechModelInfo? {
        let collector = ModelCollector(home: NSHomeDirectory(), requireSpeechName: false, openProtected: true)
        collector.consider(file: URL(fileURLWithPath: path), source: source, hint: "")
        return collector.finish().first
    }

    // MARK: - Locations

    private func roots() -> [Root] {
        func h(_ rel: String, _ source: String, _ depth: Int = 2) -> Root {
            return Root(url: home.appendingPathComponent(rel, isDirectory: true), source: source, depth: depth)
        }
        var out: [Root] = [Root(url: Paths.models, source: "VeloDive", depth: 1)]
        out += [
            h("Library/Application Support/hex/models", "Hex app", 1),
            h("Library/Application Support/com.kitlangton.Hex", "Hex app", 3),
            h("Library/Application Support/com.pais.handy/models", "Handy app"),
            h("Library/Application Support/Handy/models", "Handy app"),
            h("Library/Application Support/com.prakashjoshipax.VoiceInk", "VoiceInk app", 3),
            h("Library/Application Support/MacWhisper", "MacWhisper app", 3),
            h("Library/Application Support/com.goodsnooze.MacWhisper", "MacWhisper app", 3),
            h("Library/Application Support/superwhisper", "Superwhisper app", 3),
            h("Library/Application Support/com.superduper.superwhisper", "Superwhisper app", 3),
            h("Library/Application Support/Buzz", "Buzz app", 3),
            h("Library/Caches/Buzz", "Buzz app", 3),
            h("Library/Application Support/FluidAudio/Models", "FluidAudio (VoiceInk, Hex)", 2),
            h("Library/Application Support/Freefall/models", "Freefall app", 2),
            h(".cache/whisper", "whisper.cpp cache", 1),
            h(".cache/whisper.cpp", "whisper.cpp cache", 2),
            h(".cache/hyperframes/whisper/models", "HyperFrames cache", 1),
            h("models", "~/models folder", 2),
        ]
        for prefix in ["/opt/homebrew", "/usr/local"] {
            out.append(Root(url: URL(fileURLWithPath: prefix + "/share/whisper-cpp", isDirectory: true),
                            source: "Homebrew whisper-cpp", depth: 2))
        }
        return out
    }

    /// $HF_HUB_CACHE, $HF_HOME/hub, ~/.cache/huggingface/hub (deduplicated).
    private func hubCaches() -> [URL] {
        let env = ProcessInfo.processInfo.environment
        var paths: [String] = []
        if let c = env["HF_HUB_CACHE"], !c.isEmpty { paths.append(c) }
        if let h = env["HF_HOME"], !h.isEmpty { paths.append(h + "/hub") }
        paths.append(home.path + "/.cache/huggingface/hub")
        var seen = Set<String>()
        return paths.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }
            .filter { seen.insert($0.path).inserted }
    }
}

// MARK: - Collector

/// Gathers candidates during one scan, de-duplicates them and turns them into infos.
final class ModelCollector {
    private struct Candidate {
        var path: String            // as found (HF snapshot path, not the blob)
        var realPath: String
        var size: Int64
        var source: String
        var hint: String            // extra naming context (HF repo id, parent folder)
        var format: SpeechModelFormat
        var unopened: Bool          // protected folder or iCloud placeholder: judged by name only
        var dataless: Bool
    }

    private static let minModelBytes: Int64 = 8_000_000   // whisper.cpp test fixtures are ~0.5 MB

    private let fm = FileManager.default
    private let home: String
    private let requireSpeechName: Bool
    private let openProtected: Bool             // a file the user picked: reading it is expected
    private var candidates: [Candidate] = []
    private var reports: [SpeechModelInfo] = []
    private var onnxDirs: [String: (source: String, hint: String)] = [:]
    private var seenFiles = Set<String>()       // "dev:inode"
    private var seenNameSize = Set<String>()    // same file name and size in two places
    private var seenReports = Set<String>()

    init(home: String, requireSpeechName: Bool = true, openProtected: Bool = false) {
        self.home = home
        self.requireSpeechName = requireSpeechName
        self.openProtected = openProtected
    }

    // MARK: Folder walk

    func walk(_ dir: URL, source: String, depth: Int) {
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil,
                                                      options: [.skipsHiddenFiles]) else { return }
        for url in items {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            let lower = url.lastPathComponent.lowercased()
            if isDir.boolValue {
                if lower.hasSuffix(".mlmodelc") || lower.hasSuffix(".mlpackage") {
                    considerCoreML(url, source: source)
                } else if depth > 0 {
                    walk(url, source: source, depth: depth - 1)
                }
            } else if lower.hasSuffix(".onnx") {
                let parent = url.deletingLastPathComponent().path
                if onnxDirs[parent] == nil { onnxDirs[parent] = (source, "") }
            } else {
                consider(file: url, source: source, hint: url.deletingLastPathComponent().lastPathComponent)
            }
        }
    }

    // MARK: Hugging Face cache

    func scanHubCache(_ hub: URL) {
        guard let repos = try? fm.contentsOfDirectory(atPath: hub.path) else { return }
        for repo in repos where repo.hasPrefix("models--") {
            let repoID = String(repo.dropFirst("models--".count)).replacingOccurrences(of: "--", with: "/")
            let snapshotsDir = hub.appendingPathComponent(repo).appendingPathComponent("snapshots")
            guard let snaps = try? fm.contentsOfDirectory(at: snapshotsDir, includingPropertiesForKeys: [.contentModificationDateKey],
                                                          options: [.skipsHiddenFiles]) else { continue }
            let newestFirst = snaps.sorted { modified($0) > modified($1) }
            var reported = false
            for snap in newestFirst {
                let files = listFiles(snap, depth: 2)
                var hasRunnableFile = false
                for f in files {
                    let lower = f.lastPathComponent.lowercased()
                    if lower.hasSuffix(".gguf") || (lower.hasSuffix(".bin") && lower.hasPrefix("ggml")) {
                        hasRunnableFile = true
                        consider(file: f, source: "Hugging Face cache", hint: repoID)
                    }
                }
                if !hasRunnableFile && !reported {
                    reported = reportOtherFormat(repoID: repoID, snapshot: snap, files: files)
                }
            }
        }
    }

    /// One entry per speech repo in a format VeloDive can't run. True when one was added.
    private func reportOtherFormat(repoID: String, snapshot: URL, files: [URL]) -> Bool {
        guard let _ = ModelNaming.family(in: repoID), !ModelNaming.isAuxiliary(repoID), !files.isEmpty else { return false }
        let names = files.map { $0.lastPathComponent.lowercased() }
        let lowerRepo = repoID.lowercased()
        let format: SpeechModelFormat
        if names.contains(where: { $0.hasSuffix(".onnx") }) {
            format = .onnx
        } else if names.contains(where: { $0.hasSuffix(".mlmodelc") || $0.hasSuffix(".mlpackage") }) || lowerRepo.contains("coreml") {
            format = .coreml
        } else if lowerRepo.contains("mlx") && names.contains(where: { $0.hasSuffix(".safetensors") || $0.hasSuffix(".npz") }) {
            format = .mlx
        } else if names.contains("model.bin") && (lowerRepo.contains("faster-whisper") || lowerRepo.contains("ct2")
                                                    || names.contains(where: { $0.hasPrefix("vocabulary.") })) {
            format = .ctranslate2
        } else if names.contains(where: { $0.hasSuffix(".safetensors") || $0.hasSuffix(".pt") || $0.hasSuffix(".pth") }) {
            format = .unknown
        } else {
            return false
        }
        var size: Int64 = 0
        var counted = Set<String>()
        for f in files where !f.lastPathComponent.hasPrefix(".") {
            let real = f.resolvingSymlinksInPath().path
            guard counted.insert(real).inserted, let st = statFile(real) else { continue }
            size += Int64(st.st_size)
        }
        let id = snapshot.path
        guard seenReports.insert(id).inserted else { return false }
        let traits = ModelNaming.traits(text: repoID, probe: nil)
        reports.append(SpeechModelInfo(id: id, name: traits.name, family: traits.family, path: id, sizeBytes: size,
                                       format: format, source: "Hugging Face cache (\(repoID))", runnable: false,
                                       note: Self.formatNote(format), englishOnly: traits.englishOnly))
        return true
    }

    // MARK: Files

    /// A file that may be a GGUF / ggml speech model. Cheap checks first (name, size,
    /// same-file), then 4 magic bytes (skipped in protected folders).
    func consider(file url: URL, source: String, hint: String) {
        let name = url.lastPathComponent
        let lower = name.lowercased()
        let isGGUF = lower.hasSuffix(".gguf")
        let isGGML = lower.hasSuffix(".bin") && (lower.hasPrefix("ggml") || lower.contains("whisper"))
        guard isGGUF || isGGML else { return }
        guard !ModelNaming.isAuxiliary(lower) else { return }
        if requireSpeechName {
            // Legacy ggml-*.bin is whisper.cpp's naming; a .gguf needs a speech word in its
            // name or context (LLM GGUFs share the extension).
            let context = lower + " " + hint.lowercased()
            if isGGUF && ModelNaming.family(in: context) == nil { return }
            if isGGML && ModelNaming.family(in: context) == nil
                && !["tiny", "base", "small", "medium", "large"].contains(where: { lower.contains($0) }) { return }
        }
        let real = url.resolvingSymlinksInPath().path
        guard let st = statFile(real), (st.st_mode & S_IFMT) == S_IFREG else { return }
        let size = Int64(st.st_size)
        guard size >= Self.minModelBytes else { return }
        guard seenFiles.insert("\(st.st_dev):\(st.st_ino)").inserted else { return }
        guard seenNameSize.insert("\(lower):\(size)").inserted else { return }

        let dataless = (st.st_flags & 0x4000_0000) != 0           // SF_DATALESS: iCloud placeholder
        let unopened = dataless || (!openProtected && (isProtected(url.path) || isProtected(real)))
        var format: SpeechModelFormat = isGGUF ? .gguf : .ggmlBin
        if !unopened {
            guard let magic = Self.magicFormat(real) else { return }   // not a model file
            format = magic
        }
        candidates.append(Candidate(path: url.path, realPath: real, size: size, source: source, hint: hint,
                                    format: format, unopened: unopened, dataless: dataless))
    }

    private func considerCoreML(_ url: URL, source: String) {
        let lower = url.lastPathComponent.lowercased()
        if lower.hasPrefix("ggml-") && lower.contains("-encoder") { return }   // whisper.cpp companion
        let dir = url.deletingLastPathComponent()
        let context = dir.lastPathComponent + " " + url.lastPathComponent
        guard ModelNaming.family(in: context) != nil, !ModelNaming.isAuxiliary(context) else { return }
        let id = ModelNaming.family(in: url.lastPathComponent) != nil ? url.path : dir.path
        guard seenReports.insert(id).inserted else { return }
        let traits = ModelNaming.traits(text: context, probe: nil)
        reports.append(SpeechModelInfo(id: id, name: traits.name, family: traits.family, path: id,
                                       sizeBytes: directorySize(URL(fileURLWithPath: id)), format: .coreml,
                                       source: source, runnable: false, note: Self.formatNote(.coreml),
                                       englishOnly: traits.englishOnly))
    }

    // MARK: Finish

    /// Probes the runnable candidates (in parallel; header reads only) and builds the list.
    func finish() -> [SpeechModelInfo] {
        flushOnnxDirs()
        let engine = TranscribeRuntime.load()
        let engineOK: Bool
        if case .success = engine { engineOK = true } else { engineOK = false }

        var probes: [Int: (ModelProbe?, Int32)] = [:]
        let probeLock = NSLock()
        let toProbe = engineOK ? candidates.indices.filter { !candidates[$0].unopened } : []
        let snapshot = candidates
        DispatchQueue.concurrentPerform(iterations: toProbe.count) { k in
            let i = toProbe[k]
            var status: Int32 = 0
            let p = TranscribeRuntime.probe(path: snapshot[i].realPath, status: &status)
            probeLock.lock(); probes[i] = (p, status); probeLock.unlock()
        }

        var out: [SpeechModelInfo] = []
        for (i, c) in candidates.enumerated() {
            let name = (c.path as NSString).lastPathComponent
            let text = name + " " + c.hint
            var note: String?
            var runnable = engineOK
            var probe: ModelProbe?
            if let (p, status) = probes[i] {
                if let p = p {
                    guard p.isSpeechToText else { continue }               // VAD, diarization, ...
                    probe = p
                } else if status == CTR_ERR_UNSUPPORTED_ARCH || status == CTR_ERR_UNSUPPORTED_VARIANT {
                    runnable = false
                    note = "VeloDive's speech engine can't run this kind of model yet."
                } else {
                    Log.debug("skipping \(c.path): not a speech model the engine can read (\(TranscribeRuntime.statusText(status)))", "speech")
                    continue
                }
            }
            if case .failure(let e) = engine { note = e.message }
            if c.dataless {
                runnable = false
                note = "Stored in iCloud and not downloaded to this Mac."
            } else if c.unopened, note == nil {
                note = protectedNote(c.path)
            }
            let traits = ModelNaming.traits(text: text, probe: probe)
            out.append(SpeechModelInfo(id: c.path, name: traits.name, family: traits.family, path: c.path,
                                       sizeBytes: c.size, format: c.format, source: c.source, runnable: runnable,
                                       note: note, englishOnly: traits.englishOnly))
        }
        return out + reports
    }

    private func flushOnnxDirs() {
        for (dir, info) in onnxDirs {
            let url = URL(fileURLWithPath: dir)
            let context = url.deletingLastPathComponent().lastPathComponent + " " + url.lastPathComponent
            guard ModelNaming.family(in: context) != nil, !ModelNaming.isAuxiliary(url.lastPathComponent),
                  seenReports.insert(dir).inserted else { continue }
            let traits = ModelNaming.traits(text: context, probe: nil)
            reports.append(SpeechModelInfo(id: dir, name: traits.name, family: traits.family, path: dir,
                                           sizeBytes: directorySize(url), format: .onnx, source: info.source,
                                           runnable: false, note: Self.formatNote(.onnx), englishOnly: traits.englishOnly))
        }
        onnxDirs.removeAll()
    }

    // MARK: Helpers

    static func formatNote(_ format: SpeechModelFormat) -> String {
        let label: String
        switch format {
        case .onnx: label = "sherpa-onnx / ONNX"
        case .coreml: label = "Core ML (WhisperKit / FluidAudio)"
        case .mlx: label = "MLX"
        case .ctranslate2: label = "faster-whisper (CTranslate2)"
        default: label = "PyTorch / Transformers"
        }
        return "Found, but it's in \(label) format, which VeloDive can't run. VeloDive runs GGUF and whisper.cpp models."
    }

    /// GGUF ("GGUF") or legacy whisper.cpp ggml (uint32 0x67676d6c, little-endian), else nil.
    static func magicFormat(_ path: String) -> SpeechModelFormat? {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var magic = [UInt8](repeating: 0, count: 4)
        guard read(fd, &magic, 4) == 4 else { return nil }
        if magic == [0x47, 0x47, 0x55, 0x46] { return .gguf }
        if magic == [0x6C, 0x6D, 0x67, 0x67] { return .ggmlBin }
        return nil
    }

    private func statFile(_ path: String) -> stat? {
        var st = stat()
        return stat(path, &st) == 0 ? st : nil
    }

    /// Opening a file here can show a macOS privacy prompt (or download it from iCloud), so a
    /// scan never reads them. Containers = other apps' sandboxes ("access data from other apps").
    private static let protectedFolders = ["Desktop", "Documents", "Downloads", "Library/Mobile Documents",
                                           "Library/CloudStorage", "Library/Containers", "Library/Group Containers",
                                           "Pictures", "Movies", "Music"]

    /// Folders macOS guards with a privacy prompt (or removable / network volumes).
    private func isProtected(_ path: String) -> Bool {
        if path.hasPrefix("/Volumes/") { return true }
        return Self.protectedFolders.contains { path.hasPrefix(home + "/" + $0 + "/") }
    }

    /// Plain note for a model VeloDive didn't open. Keeps the words "macOS may ask", which the
    /// ranking uses to prefer a model that won't prompt.
    private func protectedNote(_ path: String) -> String {
        if path.hasPrefix("/Volumes/") { return "On an external drive: macOS may ask to let VeloDive open it." }
        for f in Self.protectedFolders where path.hasPrefix(home + "/" + f + "/") {
            if f.contains("Containers") { return "Inside another app's private folder: macOS may ask to let VeloDive open it." }
            let place = f.hasPrefix("Library/") ? "iCloud Drive" : "your \(f) folder"
            return "In \(place): macOS may ask to let VeloDive open it."
        }
        return "macOS may ask to let VeloDive open it."
    }

    private func modified(_ url: URL) -> Date {
        return (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    /// Files (symlinks included, not followed into folders) up to `depth` levels down.
    private func listFiles(_ dir: URL, depth: Int) -> [URL] {
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: []) else { return [] }
        var out: [URL] = []
        for url in items {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            let lower = url.lastPathComponent.lowercased()
            if isDir.boolValue && !(lower.hasSuffix(".mlmodelc") || lower.hasSuffix(".mlpackage")) {
                if depth > 0 { out += listFiles(url, depth: depth - 1) }
            } else {
                out.append(url)
            }
        }
        return out
    }

    /// Total size of the regular files in a folder (two levels deep, links resolved once).
    private func directorySize(_ dir: URL) -> Int64 {
        var total: Int64 = 0
        var seen = Set<String>()
        for f in listFiles(dir, depth: 3) {
            let real = f.resolvingSymlinksInPath().path
            guard seen.insert(real).inserted, let st = statFile(real), (st.st_mode & S_IFMT) == S_IFREG else { continue }
            total += Int64(st.st_size)
        }
        return total
    }
}
