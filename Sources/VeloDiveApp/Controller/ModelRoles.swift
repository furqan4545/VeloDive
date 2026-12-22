// Two jobs, two models: the Planner (a big model) breaks a request into steps and decides what
// to do when something gets in the way; the Clicker (a small, fast model) looks at the screen
// and clicks. Settings › AI Model, the menu bar and the HUD all say which model does which job,
// so the user can switch them and see who is doing what.
//
// Saved as Settings.plannerModelID (Planner) and Settings.visionModelID (Clicker), applied with
// AgentRunning.setModels(planner:vision:).
//
// "Good for" is a plain rule, not a benchmark: computer-use models (GUI-Owl, UI-TARS, Holo, …)
// and models of about 9B parameters or fewer are good for clicking; bigger general models
// (qwen4:35b-a3b) are good for planning. A model that can't see the screen can only plan.
//
// Feed: VeloDiveBrain posts `VeloDiveModelRole` (NotificationCenter.default, in process, any thread)
// when it hands work to a model. userInfo:
//   "role":   "planning" | "clicking"   (also "planner", "clicker", "vision", "looking")
//   "model":  String                    the model's name as its server lists it (optional)
//   "reason": String                    why the planner is asked again mid-run, e.g. "Pop-up
//                                       appeared" or "popup" (optional; planning only)
// Without that feed the app reads the agent's own "Asking <model>" events instead.

import Foundation
import VeloDiveShared

enum ModelRole: String, CaseIterable {
    case planner, clicker

    /// "Planner" / "Clicker"
    var title: String { self == .planner ? "Planner" : "Clicker" }
    /// What the job is, in the user's own words.
    var blurb: String { self == .planner ? "Plans the steps (big model)" : "Looks and clicks (small, fast model)" }
    /// "Use for Planning" / "Use for Clicking"
    var useTitle: String { self == .planner ? "Use for Planning" : "Use for Clicking" }
    /// "Good for: planning" / "Good for: clicking"
    var goodFor: String { self == .planner ? "Good for: planning" : "Good for: clicking" }
    /// "planning" / "clicking", for sentences.
    var gerund: String { self == .planner ? "planning" : "clicking" }
    var other: ModelRole { self == .planner ? .clicker : .planner }
}

enum ModelRoles {
    /// Names of models trained to use computers (they find and click things; they don't plan).
    private static let guiFamilies = ["gui-owl", "guiowl", "ui-tars", "uitars", "holo", "showui", "uground",
                                      "os-atlas", "aguvis", "opencua", "gta1", "jedi", "infigui", "ui-venus"]

    static func isComputerUseModel(_ name: String) -> Bool {
        let n = name.lowercased()
        return guiFamilies.contains { n.contains($0) }
    }

    /// Billions of parameters: "35B" / "4.7B" / "700M" from the server; else from the name
    /// ("qwen3.5:4b", "UI-TARS-1.5-7B"); else estimated from the download (≈0.6 GB per 1B at Q4).
    static func billions(_ m: LLMModelInfo) -> Double? {
        if let p = m.parameterSize, let v = parse(p) { return v }
        if let v = fromName(m.name) { return v }
        if let s = m.sizeBytes, s > 0 { return Double(s) / 600_000_000 }
        return nil
    }

    private static func parse(_ s: String) -> Double? {
        let t = s.trimmingCharacters(in: .whitespaces).uppercased()
        if t.hasSuffix("B"), let v = Double(t.dropLast()) { return v }
        if t.hasSuffix("M"), let v = Double(t.dropLast()) { return v / 1000 }
        return nil
    }

    /// The last "<number>b" in the name: "qwen4:35b-a3b" → 35, "qwen3.5:4b" → 4, "UI-TARS-1.5-7B" → 7.
    private static func fromName(_ name: String) -> Double? {
        let lower = name.lowercased()
        guard let re = try? NSRegularExpression(pattern: #"(?<![a-z0-9.])(\d+(?:\.\d+)?)b(?![a-z])"#) else { return nil }
        let ns = lower as NSString
        let found = re.matches(in: lower, range: NSRange(location: 0, length: ns.length))
        // The first size wins ("35b-a3b": 35B total, 3B active).
        guard let first = found.first, let v = Double(ns.substring(with: first.range(at: 1))) else { return nil }
        return v
    }

    /// The job an installed model is good for.
    static func goodFor(_ m: LLMModelInfo) -> ModelRole {
        if m.isCloud { return .planner }                     // big online models: they plan (and click)
        if !m.vision { return .planner }                     // can't see: it can only plan
        if isComputerUseModel(m.name) { return .clicker }
        if let b = billions(m) { return b <= 9 ? .clicker : .planner }
        return .clicker
    }

    /// The job a catalog model is good for (the catalog is computer-use and 4B-class models).
    static func goodFor(_ c: ModelChoice) -> ModelRole {
        if isComputerUseModel(c.name) || isComputerUseModel(c.ollamaTag) { return .clicker }
        let estimate = Double(c.sizeBytes) / 600_000_000
        return estimate <= 9 ? .clicker : .planner
    }

    /// Muse Glimmer when it's here and can see: VeloDive's brain since 20 Dec 2026, one model in
    /// memory for both jobs (it plans and points well).
    static func glimmer(_ report: LLMScanReport) -> LLMModelInfo? {
        return report.models.first { $0.vision && $0.isMuseGlimmer && !$0.isCloud }
    }

    /// Default Planner: Muse Glimmer, else the biggest installed model that can see and is good
    /// for planning.
    static func defaultPlanner(_ report: LLMScanReport) -> LLMModelInfo? {
        if let g = glimmer(report) { return g }
        // Online models are used only when the person picks them (Settings › AI Model).
        let big = report.models.filter { $0.vision && goodFor($0) == .planner && !$0.isCloud }
        return big.max { (billions($0) ?? 0, Double($0.sizeBytes ?? 0)) < (billions($1) ?? 0, Double($1.sizeBytes ?? 0)) }
    }

    /// Default Clicker: Muse Glimmer (the Planner too), else the catalog's default when installed,
    /// else the first installed catalog model, else the smallest installed model that can see and
    /// is good for clicking.
    static func defaultClicker(_ report: LLMScanReport, catalog: [ModelChoice]) -> LLMModelInfo? {
        if let g = glimmer(report) { return g }
        let seeing = report.models.filter { $0.vision }
        if let d = catalog.first(where: { $0.isDefault }), let m = seeing.first(where: { d.matches($0) }) { return m }
        for c in catalog { if let m = seeing.first(where: { c.matches($0) }) { return m } }
        let small = seeing.filter { goodFor($0) == .clicker }
        return small.min { (billions($0) ?? 99) < (billions($1) ?? 99) } ?? report.bestVision
    }

    /// The name in role sentences: the catalog name ("Qwen3.5-4B"), else the short server name
    /// ("qwen4" for qwen4:35b-a3b).
    static func name(_ m: LLMModelInfo, catalog: [ModelChoice]) -> String {
        if let c = ModelNames.choice(for: m, in: catalog) { return c.name }
        return ModelNames.short(m, catalog: catalog)
    }

    /// The same for a bare model name (from the Brain's feed or an "Asking …" event).
    static func name(forModelNamed raw: String, models: [LLMModelInfo], catalog: [ModelChoice]) -> String {
        if let m = models.first(where: { ModelNames.sameTag($0.name, raw) || $0.name == raw }) { return name(m, catalog: catalog) }
        if let c = catalog.first(where: { ModelNames.sameTag($0.ollamaTag, raw) || $0.name == raw }) { return c.name }
        var base = raw
        if base.lowercased().hasPrefix("hf.co/"), let last = base.split(separator: "/").last { base = String(last) }
        if let colon = base.firstIndex(of: ":") { base = String(base[..<colon]) }
        return base.isEmpty ? raw : base
    }
}

// MARK: - What the HUD says about the models while acting

/// One "model at work" note: which job, which model, and (planning) why it was asked again.
struct ModelRoleNote: Equatable {
    var role: ModelRole
    /// Name for sentences ("qwen4", "Qwen3.5-4B"); nil = not known.
    var model: String?
    /// Plain reason the planner was asked again ("Pop-up appeared"); nil = the first plan.
    var reason: String?

    /// "Planning with qwen4…" · "Working with Qwen3.5-4B" · "Pop-up appeared — asking qwen4 what to do"
    var line: String {
        let who = model ?? (role == .planner ? "the planner" : "the clicker")
        switch role {
        case .planner:
            if let r = reason { return "\(r) — asking \(who) what to do" }
            return "Planning with \(who)…"
        case .clicker:
            return "Working with \(who)"      // it reads, types and runs things too
        }
    }

    /// An interruption is news: the HUD shows it in the primary text colour.
    var isInterruption: Bool { role == .planner && reason != nil }

    /// Reads a `VeloDiveModelRole` notification's userInfo. `nameFor` turns a server name into the
    /// name for sentences.
    static func parse(_ info: [AnyHashable: Any]?, nameFor: (String) -> String) -> ModelRoleNote? {
        guard let info = info else { return nil }
        let rawRole = ((info["role"] ?? info["job"]) as? String ?? "").lowercased()
        let role: ModelRole
        switch rawRole {
        case "planning", "planner", "plan", "replanning", "replan", "thinking": role = .planner
        case "clicking", "clicker", "click", "vision", "looking", "acting", "grounding": role = .clicker
        default: return nil
        }
        let rawModel = ((info["model"] ?? info["name"]) as? String)?.trimmingCharacters(in: .whitespaces)
        let model = rawModel.flatMap { $0.isEmpty ? nil : nameFor($0) }
        let reason = (info["reason"] as? String).flatMap(plainReason)
        return ModelRoleNote(role: role, model: model, reason: role == .planner ? reason : nil)
    }

    /// "popup" → "Pop-up appeared"; "a dialog opened." → "A dialog opened"; "" → nil.
    static func plainReason(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = s.last, last == "." || last == "!" { s.removeLast() }
        guard !s.isEmpty else { return nil }
        switch s.lowercased() {
        case "popup", "pop-up", "pop up", "popup appeared", "pop-up appeared", "alert", "sheet":
            return "Pop-up appeared"
        case "dialog", "dialog appeared", "window", "new window", "unexpected window":
            return "A window appeared"
        case "stuck", "no change", "nothing changed":
            return "Nothing changed"
        case "failed", "step failed", "error":
            return "A step didn't work"
        default:
            return s.prefix(1).uppercased() + s.dropFirst()
        }
    }
}

/// Listens for `VeloDiveModelRole` and hands the latest note to the HUD on the main queue.
final class ModelRoleFeed {
    static let notification = Notification.Name("VeloDiveModelRole")

    var onChange: ((ModelRoleNote?) -> Void)?
    /// Notes are taken only while this answers true (a run is going). Nil = always.
    var accepts: (() -> Bool)?
    /// Server name → name for sentences (main queue).
    var nameFor: ((String) -> String)?
    private(set) var current: ModelRoleNote?
    private var observer: NSObjectProtocol?

    deinit { stop() }

    func start() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: ModelRoleFeed.notification, object: nil, queue: nil) { [weak self] n in
            let info = n.userInfo
            DispatchQueue.main.async {
                guard let self = self else { return }
                let note = ModelRoleNote.parse(info, nameFor: self.nameFor ?? { $0 })
                self.set(note)
            }
        }
    }

    func stop() {
        if let o = observer { NotificationCenter.default.removeObserver(o) }
        observer = nil
    }

    /// Also used for the agent's own "Asking <model>" events. Main queue.
    func set(_ note: ModelRoleNote?) {
        if let ok = accepts, !ok() { return }
        guard note != current else { return }
        current = note
        onChange?(note)
    }

    /// A new run (or the end of one). Main queue.
    func reset() {
        guard current != nil else { return }
        current = nil
        onChange?(nil)
    }
}
