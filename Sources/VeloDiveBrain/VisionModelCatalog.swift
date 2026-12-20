// The models that can drive the screen, for the app's model list ("which model clicks more
// accurately?"): the catalog the user can download, which of them are installed, and the
// models already on this Mac. Each model is asked and understood in its own trained format
// (ModelDialect, ModelDialects.swift). GUI-Owl-1.5-4B is the default.
//
// Benchmark numbers are kept as text: "about" marks numbers that are not the maker's own
// paper result. Sizes are the exact bytes of the Ollama download (model + vision projector).

import Foundation
import VeloDiveShared

/// The output format a model was trained to write. Picked per model (catalog entry, or the
/// installed model's name); everything else (qwen*, llama, …) uses VeloDive's own command lines.
public enum ModelDialect: String, Codable, CaseIterable {
    /// VeloDive's command lines (click x y on a 0-1000 grid, press #N, type, key, say, done).
    case veloDiveLines
    /// GUI-Owl 1.5: "Action: …" then <tool_call>{"name": "computer_use", "arguments": {…}}</tool_call>,
    /// points on a 1000×1000 screen.
    case guiOwl
    /// UI-TARS: "Thought: …" then "Action: click(start_box='(x,y)')" and friends.
    case uiTars

    /// Plain words for the UI.
    public var displayName: String {
        switch self {
        case .veloDiveLines: return "VeloDive commands"
        case .guiOwl: return "GUI-Owl actions"
        case .uiTars: return "UI-TARS actions"
        }
    }
}

/// One downloadable model in the list.
public struct VisionModelEntry: Equatable {
    public let id: String              // stable: "gui-owl-1.5-4b"
    public let name: String            // "GUI-Owl-1.5-4B"
    public let maker: String           // "mPLUG (Alibaba)"
    public let licence: String         // "MIT"
    public let summary: String         // one plain sentence: what it is good at
    /// ScreenSpot-Pro (does it click the right spot), as text: "about 65 (unofficial)".
    public let clicksRight: String
    /// OSWorld-Verified (does it finish whole tasks), as text: "48.2".
    public let finishesTasks: String
    public let downloadBytes: Int64    // exact Ollama download, model + vision projector
    public let speed: String           // "Fast (4B)"
    public let ollamaName: String      // what `ollama pull` / ModelPulling.pull(tag:) takes
    public let dialect: ModelDialect
    public let isDefault: Bool
    public let recommended: Bool

    /// "3.0 GB"
    public var downloadSizeText: String {
        return String(format: "%.1f GB", Double(downloadBytes) / 1_000_000_000)
    }

    /// The LLMModelInfo.id this model has once Ollama has it ("ollama:<name>"), for
    /// Settings.visionModelID / plannerModelID.
    public var modelID: String { return "\(LLMServerKind.ollama.rawValue):\(ollamaName)" }

    /// The shared-contract form, for code that only sees VeloDiveShared (pull with its ollamaTag).
    public var suggestion: VisionSuggestion {
        return VisionSuggestion(name: name, ollamaTag: ollamaName, sizeBytes: downloadBytes, why: summary)
    }

    /// Every field as text, for code that can't import VeloDiveBrain (keys are the property names;
    /// downloadBytes as a decimal string, isDefault/recommended as "1"/"0").
    public var fields: [String: String] {
        return ["id": id, "name": name, "maker": maker, "licence": licence, "summary": summary,
                "clicksRight": clicksRight, "finishesTasks": finishesTasks, "downloadBytes": String(downloadBytes),
                "downloadSizeText": downloadSizeText, "speed": speed, "ollamaName": ollamaName,
                "dialect": dialect.rawValue, "modelID": modelID,
                "isDefault": isDefault ? "1" : "0", "recommended": recommended ? "1" : "0"]
    }
}

/// One row of the app's model list: a catalog model (installed or not) or a model already on
/// this Mac that isn't in the catalog.
public struct VisionModelRow {
    public enum State: String {
        case installed       // a catalog model Ollama has: ready to use
        case notInstalled    // a catalog model to download
        case onThisMac       // a model that can see, found on this Mac, not in the catalog
    }
    public let state: State
    public let entry: VisionModelEntry?     // nil for .onThisMac
    public let model: LLMModelInfo?         // the installed model (nil for .notInstalled)
    public let dialect: ModelDialect

    /// What to show: the catalog name, or the installed model's name.
    public var name: String { return entry?.name ?? model?.name ?? "" }
    /// The id to store in Settings.visionModelID once it is installed.
    public var modelID: String { return model?.id ?? entry?.modelID ?? "" }
    public var isInstalled: Bool { return state != .notInstalled }
}

public enum VisionModelCatalog {
    static let ollamaBase = "http://127.0.0.1:11434"

    /// The download list, default first.
    public static let entries: [VisionModelEntry] = [
        VisionModelEntry(
            id: "gui-owl-1.5-4b", name: "GUI-Owl-1.5-4B", maker: "mPLUG (Alibaba)", licence: "MIT",
            summary: "Trained to use computers: it finds buttons on the screen and clicks them very accurately.",
            clicksRight: "about 65 (unofficial)", finishesTasks: "48.2",
            downloadBytes: 2_951_256_783, speed: "Fast (4B)",
            ollamaName: "hf.co/mradermacher/GUI-Owl-1.5-4B-Instruct-GGUF:Q4_K_M",
            dialect: .guiOwl, isDefault: true, recommended: true),
        // Qwen3.5-4B was here; removed 20 Dec 2026 with the Qwen models (Muse Glimmer replaced them).
        VisionModelEntry(
            id: "ui-tars-1.5-7b", name: "UI-TARS-1.5-7B", maker: "ByteDance", licence: "Apache-2.0",
            summary: "ByteDance's computer-use model; bigger, so each step takes about twice as long.",
            clicksRight: "about 39-50", finishesTasks: "lower",
            downloadBytes: 5_539_205_669, speed: "About 2× slower (7B)",
            ollamaName: "hf.co/mradermacher/UI-TARS-1.5-7B-GGUF:Q4_K_M",
            dialect: .uiTars, isDefault: false, recommended: false),
        VisionModelEntry(
            id: "ui-tars-2b", name: "UI-TARS 2B", maker: "ByteDance", licence: "Apache-2.0",
            summary: "The smallest and quickest option; an older model, less accurate.",
            clicksRight: "no ScreenSpot-Pro score; older", finishesTasks: "lower",
            downloadBytes: 2_448_976_413, speed: "Fastest (2B)",
            ollamaName: "hf.co/bartowski/UI-TARS-2B-SFT-GGUF:Q4_K_M",
            dialect: .uiTars, isDefault: false, recommended: false),
    ]

    /// GUI-Owl-1.5-4B.
    public static var defaultEntry: VisionModelEntry {
        return entries.first(where: { $0.isDefault }) ?? entries[0]
    }

    public static func entry(id: String) -> VisionModelEntry? {
        return entries.first { $0.id == id || $0.modelID == id || $0.ollamaName.lowercased() == id.lowercased() }
    }

    /// The catalog entry an installed model is ("hf.co/mradermacher/GUI-Owl-1.5-4B-Instruct-GGUF:Q8_0"
    /// is GUI-Owl-1.5-4B too), or nil.
    public static func entry(matching modelName: String) -> VisionModelEntry? {
        let n = normalized(modelName)
        if let exact = entries.first(where: { normalized($0.ollamaName) == n }) { return exact }
        if n.contains("gui-owl-1.5-4b") || n.contains("guiowl-1.5-4b") || n.contains("gui-owl1.5-4b") {
            return entry(id: "gui-owl-1.5-4b")
        }
        if n.contains("ui-tars-1.5-7b") || n.contains("uitars-1.5-7b") { return entry(id: "ui-tars-1.5-7b") }
        if n.contains("ui-tars-2b") || n.contains("uitars-2b") { return entry(id: "ui-tars-2b") }
        return nil
    }

    /// The format to ask a model in, from its name. GUI-Owl and UI-TARS models (any size or
    /// quantisation) use their own; every other model uses VeloDive's command lines.
    public static func dialect(forModelName name: String) -> ModelDialect {
        return DialectProfile.forModel(name).dialect
    }

    public static func dialect(for model: LLMModelInfo) -> ModelDialect {
        return dialect(forModelName: model.name)
    }

    /// The installed model for a catalog entry, from a scan (Ollama's /api/tags names), or nil.
    public static func installedModel(for entry: VisionModelEntry, in report: LLMScanReport) -> LLMModelInfo? {
        let ollama = report.models.filter { $0.server == .ollama }
        if let exact = ollama.first(where: { normalized($0.name) == normalized(entry.ollamaName) }) { return exact }
        return ollama.first { $0.vision && VisionModelCatalog.entry(matching: $0.name)?.id == entry.id }
    }

    /// Same, from a plain list of Ollama model names (e.g. /api/tags), as an LLMModelInfo that
    /// can see (the catalog only lists vision models).
    public static func installedModel(for entry: VisionModelEntry, ollamaNames: [String],
                                      baseURL: String = "http://127.0.0.1:11434") -> LLMModelInfo? {
        let name = ollamaNames.first { normalized($0) == normalized(entry.ollamaName) }
            ?? ollamaNames.first { VisionModelCatalog.entry(matching: $0)?.id == entry.id }
        return name.map { LLMModelInfo(server: .ollama, baseURL: baseURL, name: $0, vision: true) }
    }

    /// The list to show: every catalog model (installed ones first keep catalog order), then
    /// the other models on this Mac that can see ("On this Mac").
    public static func rows(for report: LLMScanReport) -> [VisionModelRow] {
        var rows: [VisionModelRow] = []
        var used = Set<String>()
        for e in entries {
            if let m = installedModel(for: e, in: report) {
                used.insert(m.id)
                rows.append(VisionModelRow(state: .installed, entry: e, model: m, dialect: e.dialect))
            } else {
                rows.append(VisionModelRow(state: .notInstalled, entry: e, model: nil, dialect: e.dialect))
            }
        }
        for m in report.models where m.vision && !used.contains(m.id) {
            rows.append(VisionModelRow(state: .onThisMac, entry: nil, model: m, dialect: dialect(for: m)))
        }
        return rows
    }

    /// The model as Ollama will list it once pulled (before a fresh scan has seen it), so the
    /// app can make a client right after the download finishes.
    public static func modelInfo(for entry: VisionModelEntry, baseURL: String = "http://127.0.0.1:11434") -> LLMModelInfo {
        return LLMModelInfo(server: .ollama, baseURL: baseURL, name: entry.ollamaName, sizeBytes: entry.downloadBytes,
                            vision: true, tools: entry.dialect == .guiOwl, thinking: false, loaded: nil, parameterSize: nil)
    }

    /// Lowercased, huggingface.co/ written hf.co/ and a ":latest" tag dropped, so names compare
    /// as Ollama shows them.
    static func normalized(_ name: String) -> String {
        var n = name.lowercased().trimmingCharacters(in: .whitespaces)
        for p in ["https://", "http://"] where n.hasPrefix(p) { n = String(n.dropFirst(p.count)) }
        if n.hasPrefix("huggingface.co/") { n = "hf.co/" + n.dropFirst("huggingface.co/".count) }
        if n.hasSuffix(":latest") { n = String(n.dropLast(":latest".count)) }
        return n
    }
}
