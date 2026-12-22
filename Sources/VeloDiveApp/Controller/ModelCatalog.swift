// The models VeloDive offers in Settings › AI Model: name, maker, what each is good at, published
// scores, download size and the Ollama name to pull. VeloDiveApp can't import VeloDiveBrain, so the
// composition root (Sources/VeloDive/main.swift) may hand in the Brain module's own catalog with
// VeloDiveAppController.setModelCatalog(_:); until it does, `ModelChoice.builtIn` is used.
//
// Scores are the ones the user compared in chat, with their source notes ("about 65
// (unofficial)"); the pane's footnote says what each score measures in plain words.

import Foundation
import VeloDiveShared

/// One model the user can download, switch to and compare.
public struct ModelChoice: Equatable {
    /// Stable key (never shown), e.g. "gui-owl-1.5-4b".
    public var id: String
    /// "GUI-Owl-1.5-4B"
    public var name: String
    /// For tight places like the HUD: "GUI-Owl is viewing Safari".
    public var shortName: String
    /// "mPLUG · MIT licence"
    public var maker: String
    /// One plain line: what it is good at.
    public var goodAt: String
    /// What Ollama pulls and lists, e.g. "qwen3.5:4b" or "hf.co/<repo>:Q4_K_M".
    public var ollamaTag: String
    /// Approximate download (model + image reader), bytes.
    public var sizeBytes: Int64
    /// ScreenSpot-Pro score in words ("about 65"), nil = not shown.
    public var clicksRight: String?
    /// OSWorld-Verified score in words ("48"), nil = not shown.
    public var finishesTasks: String?
    /// "Fast", "Fastest", "About 2× slower".
    public var speed: String
    /// VeloDive uses it when the user hasn't chosen one and it is installed.
    public var isDefault: Bool

    /// `shortName` "" = derived from the name ("GUI-Owl-1.5-4B" → "GUI-Owl").
    public init(id: String, name: String, shortName: String = "", maker: String, goodAt: String,
                ollamaTag: String, sizeBytes: Int64, clicksRight: String?, finishesTasks: String?,
                speed: String, isDefault: Bool = false) {
        self.id = id; self.name = name; self.maker = maker
        self.shortName = shortName.isEmpty ? ModelChoice.shortName(for: name) : shortName
        self.goodAt = goodAt; self.ollamaTag = ollamaTag; self.sizeBytes = sizeBytes
        self.clicksRight = clicksRight; self.finishesTasks = finishesTasks
        self.speed = speed; self.isDefault = isDefault
    }

    /// "Clicks right: about 65 · Finishes tasks: 48 · 2.9 GB · Fast"
    var statLine: String {
        var parts: [String] = []
        if let c = clicksRight { parts.append("Clicks right: \(c)") }
        if let f = finishesTasks { parts.append("Finishes tasks: \(f)") }
        parts.append(ModelNames.size(sizeBytes))
        parts.append(speed)
        return ModelNames.statParts(parts)
    }

    /// The name up to its version numbers: "GUI-Owl-1.5-4B" → "GUI-Owl", "Qwen3.5-4B" → "Qwen3.5",
    /// "UI-TARS-1.5-7B" → "UI-TARS", "UI-TARS 2B" stays.
    public static func shortName(for name: String) -> String {
        let parts = name.split(separator: "-").map(String.init)
        var kept: [String] = []
        for (i, p) in parts.enumerated() {
            if i > 0, let first = p.first, first.isNumber { break }
            kept.append(p)
        }
        let s = kept.joined(separator: "-")
        return s.isEmpty ? name : s
    }

    /// True when `m` is this model as a local server lists it.
    func matches(_ m: LLMModelInfo) -> Bool {
        return m.server == .ollama && ModelNames.sameTag(m.name, ollamaTag)
    }

    /// The table the user compared (December 2026), worded as VeloDiveBrain's VisionModelCatalog
    /// (main.swift passes that one in; this copy is the fallback and the --render-ui data).
    /// Ollama names checked against ollama.com and the Hugging Face repos (each has the
    /// image-reader "mmproj" file Ollama needs); sizes are model + image reader.
    public static let builtIn: [ModelChoice] = [
        ModelChoice(id: "gui-owl-1.5-4b", name: "GUI-Owl-1.5-4B",
                    maker: "mPLUG (Alibaba) · MIT licence",
                    goodAt: "Trained to use computers: it finds buttons on the screen and clicks them very accurately.",
                    ollamaTag: "hf.co/mradermacher/GUI-Owl-1.5-4B-Instruct-GGUF:Q4_K_M",
                    sizeBytes: 2_951_256_783, clicksRight: "about 65 (unofficial)", finishesTasks: "48.2",
                    speed: "Fast (4B)", isDefault: true),
        ModelChoice(id: "ui-tars-1.5-7b", name: "UI-TARS-1.5-7B",
                    maker: "ByteDance · Apache-2.0 licence",
                    goodAt: "ByteDance's computer-use model; bigger, so each step takes about twice as long.",
                    ollamaTag: "hf.co/mradermacher/UI-TARS-1.5-7B-GGUF:Q4_K_M",
                    sizeBytes: 5_539_205_669, clicksRight: "about 39-50", finishesTasks: "lower",
                    speed: "About 2× slower (7B)"),
        ModelChoice(id: "ui-tars-2b", name: "UI-TARS 2B",
                    maker: "ByteDance · Apache-2.0 licence",
                    goodAt: "The smallest and quickest option; an older model, less accurate.",
                    ollamaTag: "hf.co/bartowski/UI-TARS-2B-SFT-GGUF:Q4_K_M",
                    sizeBytes: 2_448_976_413, clicksRight: "no ScreenSpot-Pro score; older", finishesTasks: "lower",
                    speed: "Fastest (2B)"),
    ]
}

/// Names and sizes for models in sentences, menus and the HUD.
enum ModelNames {
    /// Ollama names compared the way Ollama does: case-insensitive, ":latest" implied.
    static func sameTag(_ a: String, _ b: String) -> Bool {
        return normalized(a) == normalized(b)
    }

    static func normalized(_ tag: String) -> String {
        var t = tag.trimmingCharacters(in: .whitespaces).lowercased()
        for prefix in ["registry.ollama.ai/", "ollama.com/", "library/"] where t.hasPrefix(prefix) {
            t.removeFirst(prefix.count)
        }
        let last = t.split(separator: "/").last.map(String.init) ?? t
        return last.contains(":") ? t : t + ":latest"
    }

    /// The catalog entry for an installed model, if it is one.
    static func choice(for m: LLMModelInfo?, in catalog: [ModelChoice]) -> ModelChoice? {
        guard let m = m else { return nil }
        return catalog.first { $0.matches(m) }
    }

    /// Rows and menus: the catalog name, else the server's name without a hf.co/<user>/ prefix.
    /// Readable names of online models ("Claude Opus 5.5"), set at launch (CloudSetup).
    static var cloudNamer: ((LLMModelInfo) -> String)?

    static func display(_ m: LLMModelInfo, catalog: [ModelChoice]) -> String {
        if m.isCloud {
            let name = cloudNamer?(m) ?? m.name
            return m.server == .chatGPT ? name + " (ChatGPT plan)" : name
        }
        if let c = choice(for: m, in: catalog) { return c.name }
        if m.name.lowercased().contains("muse-glimmer-1.5") { return LocalModel.glimmer.name }
        if m.name.lowercased().hasPrefix("hf.co/"), let last = m.name.split(separator: "/").last {
            return String(last)
        }
        return m.name
    }

    /// The HUD's "<short> is viewing Safari": "GUI-Owl", "qwen4", "holo2-7b".
    static func short(_ m: LLMModelInfo, catalog: [ModelChoice]) -> String {
        if let c = choice(for: m, in: catalog) { return c.shortName }
        var base = display(m, catalog: catalog)
        if let colon = base.firstIndex(of: ":") { base = String(base[..<colon]) }
        for suffix in ["-GGUF", "-gguf"] where base.hasSuffix(suffix) { base = String(base.dropLast(suffix.count)) }
        return base.isEmpty ? m.name : base
    }

    /// "a · b · c" that wraps only between parts ("3.3" and "GB" never split), with the dot
    /// kept at the end of a line rather than starting the next one.
    static func statParts(_ parts: [String]) -> String {
        return parts.map { $0.replacingOccurrences(of: " ", with: "\u{00A0}") }.joined(separator: "\u{00A0}· ")
    }

    /// "2.9 GB" / "850 MB": one decimal, like the scores table.
    static func size(_ bytes: Int64) -> String {
        let b = Double(bytes)
        if b >= 1_000_000_000 { return String(format: "%.1f GB", b / 1_000_000_000) }
        return String(format: "%.0f MB", max(1, b / 1_000_000))
    }
}
