// Picks the best local models from a scan: vision models by known screen-pointing families,
// fit in memory and already loaded; the planner is the best vision model when there is one
// (only one model in memory), else the best text model with tools. Suggests a download
// when nothing can see. Names are used only to RANK; whether a model can see always comes
// from the server's capability data.

import Foundation
import VeloDiveShared

enum ModelRanking {
    /// Best first. Known good at finding things on screens.
    /// Muse Glimmer first: VeloDive's brain since 20 Dec 2026 (it plans and clicks; it pointed at a
    /// Save button's exact centre on the 0-1000 grid). Then GUI-Owl 1.5, the default download.
    static let visionFamilies = ["glimmer", "gui-owl", "guiowl", "holo2", "holo", "qwen3.5", "qwen4", "qwen3-vl", "qwen3vl",
                                 "ui-tars", "uitars", "molmo", "qwen2.5vl", "qwen2.5-vl", "qwen2-vl"]
    /// Can see, but not trained to point at things: last.
    static let weakVisionFamilies = ["gemma3", "gemma", "llava", "moondream", "bakllava", "minicpm"]
    /// Good at following a short command language.
    static let textFamilies = ["glimmer", "qwen3.5", "qwen4", "qwen3", "qwen2.5", "llama3.3", "llama3.2", "llama3.1",
                               "gemma3", "mistral", "phi4", "granite", "llama3"]

    struct Machine {
        var memoryBytes: Double
        var appleSilicon: Bool
        var macOSMajor: Int

        static var current: Machine {
            return Machine(memoryBytes: Double(ProcessInfo.processInfo.physicalMemory),
                           appleSilicon: isAppleSilicon(),
                           macOSMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
        }
    }

    /// True on Apple silicon, even when this process runs under Rosetta.
    static func isAppleSilicon() -> Bool {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 { return value == 1 }
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }

    static func familyRank(_ name: String, _ families: [String], weak: [String] = []) -> Int {
        let n = name.lowercased()
        if let i = families.firstIndex(where: { n.contains($0) }) { return i }
        if let i = weak.firstIndex(where: { n.contains($0) }) { return families.count + 1 + i }
        return families.count   // unknown family: after the known good ones, before the weak ones
    }

    /// Fits in memory with room for the user's apps. Unknown size counts as fitting.
    static func fits(_ m: LLMModelInfo, _ machine: Machine) -> Bool {
        guard let size = m.sizeBytes, size > 0 else { return true }
        let share = machine.appleSilicon ? 0.75 : 0.6
        return Double(size) <= machine.memoryBytes * share
    }

    /// Small enough to stay fast and leave plenty of memory.
    static func comfortable(_ m: LLMModelInfo, _ machine: Machine) -> Bool {
        guard let size = m.sizeBytes, size > 0 else { return true }
        return Double(size) <= machine.memoryBytes * 0.4
    }

    /// Vision models, best first.
    static func rankVision(_ models: [LLMModelInfo], _ machine: Machine) -> [LLMModelInfo] {
        return rank(models.filter { $0.vision }, families: visionFamilies, weak: weakVisionFamilies, machine)
    }

    /// Text models for the planner (models with tools first), best first.
    static func rankText(_ models: [LLMModelInfo], _ machine: Machine) -> [LLMModelInfo] {
        let withTools = rank(models.filter { $0.tools }, families: textFamilies, weak: [], machine)
        let others = rank(models.filter { !$0.tools }, families: textFamilies, weak: [], machine)
        return withTools + others
    }

    private static func rank(_ list: [LLMModelInfo], families: [String], weak: [String],
                             _ machine: Machine) -> [LLMModelInfo] {
        func key(_ m: LLMModelInfo) -> (Int, Int, Int, Int, Double) {
            let size = Double(m.sizeBytes ?? 0)
            let fit = fits(m, machine) ? 0 : 1
            let family = familyRank(m.name, families, weak: weak)
            let loaded = m.loaded == true ? 0 : 1
            let comfy = comfortable(m, machine) ? 0 : 1
            // On Apple silicon prefer the bigger comfortable model (smarter, still fast);
            // on Intel (CPU only) prefer the smallest.
            let sizeOrder = (machine.appleSilicon && comfy == 0) ? -size : size
            return (fit, family, loaded, comfy, sizeOrder)
        }
        return list.sorted { a, b in
            let ka = key(a), kb = key(b)
            if ka.0 != kb.0 { return ka.0 < kb.0 }
            if ka.1 != kb.1 { return ka.1 < kb.1 }
            if ka.2 != kb.2 { return ka.2 < kb.2 }
            if ka.3 != kb.3 { return ka.3 < kb.3 }
            if ka.4 != kb.4 { return ka.4 < kb.4 }
            return a.name < b.name
        }
    }

    /// What to download when no installed model can see (the user clicks to pull it).
    static func suggestions(_ machine: Machine) -> [VisionSuggestion] {
        // Ollama needs macOS 14 or newer.
        guard machine.macOSMajor >= 14 else { return [] }
        let gb = machine.memoryBytes / 1_073_741_824
        if machine.appleSilicon && gb >= 15.5 {
            // The catalog's default: GUI-Owl-1.5-4B (VisionModelCatalog).
            return [VisionModelCatalog.defaultEntry.suggestion]
        }
        // Kept for Intel Macs and Apple silicon under 16 GB (not this Mac): the small models in the
        // catalog only click, and understanding and planning need a model that writes VeloDive's own
        // commands (PlanGate.canPlan).
        let why = machine.appleSilicon
            ? "The smallest current model that can see the screen; it fits this Mac's memory."
            : "The smallest current model that can see the screen. On Intel Macs it runs on the processor, so each look takes a few seconds."
        return [VisionSuggestion(name: "Qwen3.5 2B", ollamaTag: "qwen3.5:2b", sizeBytes: 2_700_000_000, why: why)]
    }

    /// GUI-grounding models: trained for one action per reply (good clickers), not for planning.
    static let groundingOnlyFamilies = ["gui-owl", "guiowl", "ui-tars", "uitars", "holo", "showui", "os-atlas", "aguvis",
                                        "opencua", "uground"]

    /// The planner, the "thinking model" (plan-then-act, TaskPlan.swift): the biggest general model that
    /// fits in memory, one that can see first (it plans from the screen's picture). On Apple silicon
    /// only: on Intel (CPU only) a big model would take many seconds per plan.
    static func rankThinkers(_ models: [LLMModelInfo], _ machine: Machine) -> [LLMModelInfo] {
        let general = models.filter { m in
            fits(m, machine) && (m.vision || m.tools) && !groundingOnlyFamilies.contains { m.name.lowercased().contains($0) }
        }
        return general.sorted { a, b in
            if a.vision != b.vision { return a.vision }
            // Muse Glimmer first among the ones that see: VeloDive's brain (smaller than qwen4 on disk).
            if a.isMuseGlimmer != b.isMuseGlimmer { return a.isMuseGlimmer }
            let sa = a.sizeBytes ?? 0, sb = b.sizeBytes ?? 0
            if sa != sb { return sa > sb }
            return a.name < b.name
        }
    }

    /// Fills in the best picks and suggestions. The planner is the biggest capable model (it plans,
    /// and answers turns without a picture); the vision pick is the clicker.
    static func report(servers: [LLMServerStatus], models: [LLMModelInfo], machine: Machine) -> LLMScanReport {
        let usable = models.filter { fits($0, machine) }
        let vision = rankVision(usable, machine).first
        let thinker = machine.appleSilicon ? rankThinkers(usable, machine).first : nil
        let planner = thinker ?? vision ?? rankText(usable, machine).first
        return LLMScanReport(servers: servers, models: models, bestPlanner: planner, bestVision: vision,
                             suggestions: vision == nil ? suggestions(machine) : [])
    }
}
