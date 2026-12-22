// The two models VeloDive is made for, on this Mac: Kinglet does short commands at once, Muse Glimmer
// does everything longer (QuickPick.swift decides which one a request gets). Neither comes from
// Ollama: VeloDive downloads them itself (Resources/LocalModels/setup.sh, run by LocalModelSetup.swift)
// into ~/models, outside the iCloud-synced Desktop. Every checksum and address: Resources/LocalModels/*.files.

import Foundation

public enum LocalModel: String, CaseIterable {
    case glimmer, kinglet

    public var name: String { self == .glimmer ? "Muse Glimmer 1.5" : "Kinglet 2B" }
    /// "Meta · Apache-2.0 licence". Kinglet's LFM 1.0 licence allows business use below 10 million
    /// dollars of yearly revenue.
    public var maker: String { self == .glimmer ? "Meta · Apache-2.0 licence" : "Sahil Mahendrakar · LFM 1.0 licence" }
    /// The whole download: the model with its engine or its Python parts.
    public var sizeText: String { self == .glimmer ? "19.3 GB" : "4.3 GB" }

    /// ~/models
    public static var models: String { NSHomeDirectory() + "/models" }
    /// The script that starts its server. setup.sh copies it last, so with the model file it means "installed".
    public var script: String {
        LocalModel.models + (self == .glimmer ? "/glimmer-tools/glimmer-server.sh" : "/kinglet-tools/kinglet-server.sh")
    }
    /// Its folder in ~/models: what is there of a download that stopped half way.
    public var folder: String { LocalModel.models + (self == .glimmer ? "/Muse-Glimmer-1.5-30B-GGUF" : "/kinglet") }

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
        }
    }

    /// How much of a download that stopped half way is here (its few big files; not Kinglet's Python parts).
    public var bytesHere: Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        for dir in self == .glimmer ? [folder] : [folder + "/hf", folder + "/home"] {
            guard let e = fm.enumerator(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: [.fileSizeKey]) else { continue }
            for case let f as URL in e { total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        }
        return total
    }

    /// The memory it needs, in GB. Kinglet's 4 GB fit beside Muse Glimmer (20 GB and what it
    /// keeps of earlier prompts) only on a Mac with 48; alone, 16 is enough.
    public func memoryNeeded(besideGlimmer: Bool) -> Int { self == .glimmer ? 32 : besideGlimmer ? 48 : 16 }

    /// nil when this Mac has the memory for it, else how much it needs, in GB.
    public func missingMemory(besideGlimmer: Bool, memory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Int? {
        let need = memoryNeeded(besideGlimmer: besideGlimmer)
        return memory >= UInt64(need) << 30 ? nil : need
    }
}
