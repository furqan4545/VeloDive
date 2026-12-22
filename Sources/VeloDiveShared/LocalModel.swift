// The two models VeloDive is made for, on this Mac: Kinglet does short commands at once, Muse Glimmer
// does everything longer (QuickPick.swift decides which one a request gets). And Kokoro, the voice
// that says its replies (KokoroSpeaker.swift). None comes from
// Ollama: VeloDive downloads them itself (Resources/LocalModels/setup.sh, run by LocalModelSetup.swift)
// into ~/models, outside the iCloud-synced Desktop. Every checksum and address: Resources/LocalModels/*.files.

import Foundation

public enum LocalModel: String, CaseIterable {
    case glimmer, kinglet, kokoro

    /// The two that do the work, on the AI Model page. Kokoro is on the voice step.
    public static let brains: [LocalModel] = [.glimmer, .kinglet]

    public var name: String {
        switch self {
        case .glimmer: return "Muse Glimmer 1.5"
        case .kinglet: return "Kinglet 2B"
        case .kokoro: return "VeloDive's voice"
        }
    }
    /// "Meta · Apache-2.0 licence". Kinglet's LFM 1.0 licence allows business use below 10 million
    /// dollars of yearly revenue.
    public var maker: String {
        switch self {
        case .glimmer: return "Meta · Apache-2.0 licence"
        case .kinglet: return "Sahil Mahendrakar · LFM 1.0 licence"
        case .kokoro: return "hexgrad · Apache-2.0 licence"
        }
    }
    /// The whole download: the model with its engine or its Python parts.
    public var sizeText: String {
        switch self {
        case .glimmer: return "19.3 GB"
        case .kinglet: return "4.3 GB"
        case .kokoro: return "290 MB"
        }
    }

    /// What this Mac lacks to run any of them ("Apple silicon", "macOS 14 or later"), nil when it has it.
    /// setup.sh asks for the same.
    public static let lacking: String? = {
        var info = utsname()
        uname(&info)
        let machine = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        if machine != "arm64" { return "Apple silicon" }
        return ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 14 ? "macOS 14 or later" : nil
    }()

    /// ~/models
    public static var models: String { NSHomeDirectory() + "/models" }
    /// What starts its server. The two scripts are copied last by setup.sh, so with the model file they mean
    /// "installed". Kokoro needs none: VeloDive starts the engine itself, always the one that came with a
    /// download (an older one built on this Mac may not know Kokoro).
    public var script: String {
        switch self {
        case .glimmer: return LocalModel.models + "/glimmer-tools/glimmer-server.sh"
        case .kinglet: return LocalModel.models + "/kinglet-tools/kinglet-server.sh"
        case .kokoro: return LocalModel.models + "/llama.cpp-b13546/llama-server"
        }
    }
    /// Its folder in ~/models: what is there of a download that stopped half way.
    public var folder: String {
        switch self {
        case .glimmer: return LocalModel.models + "/Muse-Glimmer-1.5-30B-GGUF"
        case .kinglet: return LocalModel.models + "/kinglet"
        case .kokoro: return LocalModel.models + "/Kokoro-82M-GGUF"
        }
    }
    /// Kokoro's two files: words to sounds, and sounds to voice.
    public static let voiceFiles = ["Kokoro-82M-F32.gguf", "mmproj-Kokoro-82M-F16.gguf"]
    private static let voiceFileSizes = [61_774_240, 208_456_512]      // kokoro.files

    /// What runs Muse Glimmer: the engine that comes with its download, else llama.cpp built on this Mac
    /// (the order of glimmer-server.sh).
    public static var engine: String? {
        [models + "/llama.cpp-b13546/llama-server", models + "/llama.cpp/build/bin/llama-server"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Everything it needs to run is on this Mac. Something missing: the page offers the download again,
    /// and setup.sh gets only that.
    public var isInstalled: Bool {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: script) else { return false }
        switch self {
        case .glimmer:
            let files = ["Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf", "mmproj-Muse-Glimmer-1.5-30B-INT4.gguf",
                         "dflash-Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf"]
            return LocalModel.engine != nil && files.allSatisfy { fm.fileExists(atPath: folder + "/" + $0) }
        // ~/models/opendive-study: the copy Kinglet was first tested with.
        case .kinglet: return fm.isExecutableFile(atPath: folder + "/venv/bin/python")
            || fm.isExecutableFile(atPath: LocalModel.models + "/opendive-study/venv/bin/python")
        // A file gets its name only after its checksum matched (setup.sh).
        // One cut short since then counts as missing, so the voice step offers the download, which repairs it.
        case .kokoro:
            return zip(LocalModel.voiceFiles, LocalModel.voiceFileSizes).allSatisfy { name, bytes in
                ((try? fm.attributesOfItem(atPath: folder + "/" + name))?[.size] as? NSNumber)?.intValue == bytes
            }
        }
    }

    /// How much of a download that stopped half way is here (its few big files; not Kinglet's Python parts).
    public var bytesHere: Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        for dir in self == .kinglet ? [folder + "/hf", folder + "/home"] : [folder] {
            guard let e = fm.enumerator(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: [.fileSizeKey]) else { continue }
            for case let f as URL in e { total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        }
        return total
    }

    /// The memory it needs, in GB. Kinglet's 4 GB fit beside Muse Glimmer (20 GB and what it
    /// keeps of earlier prompts) only on a Mac with 48; alone, 16 is enough.
    public func memoryNeeded(besideGlimmer: Bool) -> Int {
        switch self {
        case .glimmer: return 32
        case .kinglet: return besideGlimmer ? 48 : 16
        case .kokoro: return 8      // it takes 0.4 GB
        }
    }

    /// nil when this Mac has the memory for it, else how much it needs, in GB.
    public func missingMemory(besideGlimmer: Bool, memory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Int? {
        let need = memoryNeeded(besideGlimmer: besideGlimmer)
        return memory >= UInt64(need) << 30 ? nil : need
    }
}
