// "Your runs" per model, so the user can compare models on their own requests: how many
// requests a model ran, how many worked, and how long one look-and-act step took on average
// (from asking the model to asking it again, or to the end of the request). Built from the
// agent's events; kept in the app's defaults ("ui.modelStats"), keyed by the model's name as
// the server lists it. Instant commands (no model), dry runs and runs the user stopped don't
// count. Main queue only.

import Foundation
import VeloDiveShared

struct ModelRunStats: Codable, Equatable {
    var runs = 0
    var worked = 0
    var failed = 0
    var steps = 0
    var stepMillis: Double = 0

    var averageStepMillis: Double? { steps > 0 ? stepMillis / Double(steps) : nil }

    /// "Your runs: 12 · 10 worked · 1.4 s per step"
    var line: String {
        guard runs > 0 else { return "Your runs: none yet" }
        var parts = ["Your runs: \(runs)", "\(worked) worked"]
        if let ms = averageStepMillis {
            parts.append(String(format: "%.1f s per step", ms / 1000))
        }
        return ModelNames.statParts(parts)
    }

    /// "As clicker: 12 runs · 10 worked · 1.4 s/step"
    func roleLine(_ role: ModelRole) -> String {
        let head = role == .planner ? "As planner" : "As clicker"
        guard runs > 0 else { return "\(head): no runs yet" }
        var parts = ["\(head): \(runs) \(runs == 1 ? "run" : "runs")", "\(worked) worked"]
        if let ms = averageStepMillis { parts.append(String(format: "%.1f s/step", ms / 1000)) }
        return ModelNames.statParts(parts)
    }

    static let defaultsKey = "ui.modelStats"
    /// Per job: "planner|<model name>" / "clicker|<model name>".
    static let roleDefaultsKey = "ui.modelRoleStats"

    static func roleKey(_ role: ModelRole, _ name: String) -> String { "\(role.rawValue)|\(name)" }

    static func loadRoles(_ defaults: UserDefaults) -> [String: ModelRunStats] {
        guard let data = defaults.data(forKey: roleDefaultsKey),
              let all = try? JSONDecoder().decode([String: ModelRunStats].self, from: data) else { return [:] }
        return all
    }

    static func saveRoles(_ all: [String: ModelRunStats], to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(all) else { return }
        defaults.set(data, forKey: roleDefaultsKey)
    }

    static func load(_ defaults: UserDefaults) -> [String: ModelRunStats] {
        guard let data = defaults.data(forKey: defaultsKey),
              let all = try? JSONDecoder().decode([String: ModelRunStats].self, from: data) else { return [:] }
        return all
    }

    static func save(_ all: [String: ModelRunStats], to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(all) else { return }
        defaults.set(data, forKey: defaultsKey)
    }
}

/// Watches one run's events. `observe` returns what to add to the model's totals on the final
/// event (nil = the run doesn't count); `roleRuns` then holds the same run split by job.
final class RunStatsRecorder {
    private(set) var modelName: String?
    private var turnStartedAt: Double?
    private var turnRole: ModelRole = .planner
    private var turns = 0
    private var steps = 0
    private var stepMillis: Double = 0
    private var done = false
    /// The planner's and the clicker's names as their servers list them, when the run began.
    private let plannerName: String?
    private let clickerName: String?
    /// The job the Brain last said it handed out (VeloDiveModelRole), for when one model has both.
    private let roleHint: () -> ModelRole?
    /// Per (job, model): steps and time this run.
    private var perRole: [String: (role: ModelRole, name: String, steps: Int, millis: Double)] = [:]
    /// Filled on the final event: one run per job the run used.
    private(set) var roleRuns: [(role: ModelRole, model: String, stats: ModelRunStats)] = []

    init(plannerName: String? = nil, clickerName: String? = nil, roleHint: @escaping () -> ModelRole? = { nil }) {
        self.plannerName = plannerName
        self.clickerName = clickerName
        self.roleHint = roleHint
    }

    /// The job of a turn sent to `name`.
    private func role(for name: String) -> ModelRole {
        let isPlanner = plannerName.map { ModelNames.sameTag($0, name) } ?? false
        let isClicker = clickerName.map { ModelNames.sameTag($0, name) } ?? false
        if isClicker && !isPlanner { return .clicker }
        if isPlanner && !isClicker { return .planner }
        // One model for both jobs (or a name we don't know): the Brain's word, else the first
        // turn plans and the rest click.
        return roleHint() ?? (turns == 0 ? .planner : .clicker)
    }

    /// Feed every event of the run, in order. Returns (model name, one run's stats) on the
    /// final event when the run asked a model and wasn't stopped by the user.
    func observe(_ event: AgentEvent) -> (String, ModelRunStats)? {
        guard !done else { return nil }
        switch event {
        case .thinking(let detail):
            // AgentTurn says "Asking <model name>" as it sends each turn to the model.
            guard detail.hasPrefix("Asking ") else { return nil }
            closeStep()
            let name = String(detail.dropFirst("Asking ".count))
            turnRole = role(for: name)
            turns += 1
            turnStartedAt = nowMillis()
            modelName = name
            return nil
        case .finished(let success, let summary):
            done = true
            closeStep()
            guard let name = modelName, !name.isEmpty else { return nil }   // instant command: no model
            if summary.hasPrefix("Stopped") { return nil }                   // the user stopped it
            var s = ModelRunStats()
            s.runs = 1
            s.worked = success ? 1 : 0
            s.failed = success ? 0 : 1
            s.steps = steps
            s.stepMillis = stepMillis
            roleRuns = perRole.values.map { r in
                var one = ModelRunStats()
                one.runs = 1
                one.worked = success ? 1 : 0
                one.failed = success ? 0 : 1
                one.steps = r.steps
                one.stepMillis = r.millis
                return (r.role, r.name, one)
            }
            return (name, s)
        default:
            return nil
        }
    }

    private func closeStep() {
        guard let t = turnStartedAt else { return }
        let ms = nowMillis() - t
        steps += 1
        stepMillis += ms
        if let name = modelName {
            let key = ModelRunStats.roleKey(turnRole, name)
            var r = perRole[key] ?? (turnRole, name, 0, 0)
            r.steps += 1
            r.millis += ms
            perRole[key] = r
        }
        turnStartedAt = nil
    }
}

extension ModelStore {
    /// Adds one run to a model's totals and saves them.
    func addRun(_ run: ModelRunStats, model name: String, defaults: UserDefaults) {
        var s = modelStats[name] ?? ModelRunStats()
        s.runs += run.runs
        s.worked += run.worked
        s.failed += run.failed
        s.steps += run.steps
        s.stepMillis += run.stepMillis
        modelStats[name] = s
        ModelRunStats.save(modelStats, to: defaults)
    }

    /// Adds one run to a model's totals for one job, and saves them.
    func addRoleRun(_ run: ModelRunStats, role: ModelRole, model name: String, defaults: UserDefaults) {
        let key = ModelRunStats.roleKey(role, name)
        var s = roleStats[key] ?? ModelRunStats()
        s.runs += run.runs
        s.worked += run.worked
        s.failed += run.failed
        s.steps += run.steps
        s.stepMillis += run.stepMillis
        roleStats[key] = s
        ModelRunStats.saveRoles(roleStats, to: defaults)
    }

    /// An installed model's stats in one job.
    func roleStats(for m: LLMModelInfo, role: ModelRole) -> ModelRunStats {
        let prefix = role.rawValue + "|"
        if let s = roleStats[prefix + m.name] { return s }
        return roleStats.first { $0.key.hasPrefix(prefix) && ModelNames.sameTag(String($0.key.dropFirst(prefix.count)), m.name) }?.value
            ?? ModelRunStats()
    }

    /// Stats for an installed model (by the name its server lists).
    func stats(for m: LLMModelInfo) -> ModelRunStats {
        if let s = modelStats[m.name] { return s }
        // The same model listed under a different spelling (":latest", case).
        return modelStats.first { ModelNames.sameTag($0.key, m.name) }?.value ?? ModelRunStats()
    }
}
