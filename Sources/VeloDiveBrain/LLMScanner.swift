// Finds local model servers and their models, in parallel, loopback only, no proxy.
//  Ollama :11434     /api/tags (capabilities), else POST /api/show; /api/ps for what's loaded
//  LM Studio :1234   /api/v1/models (capabilities.vision), else /api/v0/models (type "vlm")
//  llama.cpp :9931 and :8080   /props (modalities.vision) + /v1/models
//  Jan :1337         /v1/models
// Also notices Ollama / LM Studio / Jan installed but not running. Always calls back within
// about 1.4 s, on the main queue, even when nothing answers.

import Foundation
import VeloDiveShared

final class LLMScanner: LLMScanning {
    static let ollamaBase = "http://127.0.0.1:11434"
    static let lmStudioBase = "http://127.0.0.1:1234"
    static let janBase = "http://127.0.0.1:1337"
    /// llama-server's default port moved from 8080 to 9931 in 2026, so probe both.
    var llamaBases = ["http://127.0.0.1:9931", "http://127.0.0.1:8080"]

    /// Overall deadline: whatever has answered by then is reported.
    var deadline: TimeInterval = 1.35
    var machine = ModelRanking.Machine.current

    func scan(completion: @escaping (LLMScanReport) -> Void) {
        let t0 = nowMillis()
        let results = ScanResults()
        let group = DispatchGroup()
        let probe = Loopback.session(requestTimeout: 0.35)     // first contact
        let detail = Loopback.session(requestTimeout: 0.9)     // follow-up calls on a live server
        let reportQueue = DispatchQueue(label: "velodive.brain.scan")

        group.enter()
        probeOllama(probe, detail, results) { group.leave() }
        group.enter()
        probeLMStudio(probe, detail, results) { group.leave() }
        for base in llamaBases {
            group.enter()
            probeLlamaCpp(base, probe, detail, results) { group.leave() }
        }
        group.enter()
        probeJan(probe, results) { group.leave() }

        let once = OnceFlag()
        let machine = self.machine
        let finish: (String) -> Void = { why in
            guard once.claim() else { return }
            var report = results.makeReport(machine: machine)
            // Online models the person connected (Claude, OpenAI, ChatGPT plan) come last and never
            // become a default on their own (bestPlanner / bestVision are from this Mac only).
            report.models += CloudAccounts.shared.models
            Log.info("LLM scan (\(why)) in \(Int(nowMillis() - t0)) ms: \(report.models.count) models, "
                     + "planner \(report.bestPlanner?.name ?? "none"), vision \(report.bestVision?.name ?? "none")", "brain")
            DispatchQueue.main.async { completion(report) }
        }
        group.notify(queue: reportQueue) {
            finish("all answered")
            // Only now: a probe still running may start a follow-up request on these sessions.
            probe.finishTasksAndInvalidate()
            detail.finishTasksAndInvalidate()
        }
        reportQueue.asyncAfter(deadline: .now() + deadline) { finish("deadline") }
    }

    // MARK: - Ollama

    private func probeOllama(_ probe: URLSession, _ detail: URLSession, _ r: ScanResults, done: @escaping () -> Void) {
        let base = LLMScanner.ollamaBase
        guard let tags = Loopback.url(base, "/api/tags") else { done(); return }
        Loopback.fetchJSON(probe, Loopback.request(tags, timeout: 0.35)) { obj, code in
            guard code == 200, let rows = (obj as? [String: Any])?["models"] as? [[String: Any]] else {
                r.addServer(.ollama, base, running: false, app: LLMScanner.installedApp(["Ollama.app"]))
                done(); return
            }
            r.addServer(.ollama, base, running: true, app: nil)
            let inner = DispatchGroup()
            var loaded = Set<String>()
            let lock = NSLock()
            if let ps = Loopback.url(base, "/api/ps") {
                inner.enter()
                Loopback.fetchJSON(detail, Loopback.request(ps, timeout: 0.9)) { obj, _ in
                    let names = ((obj as? [String: Any])?["models"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
                    lock.lock(); loaded.formUnion(names); lock.unlock()
                    inner.leave()
                }
            }
            var infos: [LLMModelInfo] = []
            for row in rows {
                guard let name = (row["name"] as? String) ?? (row["model"] as? String) else { continue }
                let size = (row["size"] as? NSNumber)?.int64Value
                let details = row["details"] as? [String: Any]
                let params = (details?["parameter_size"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                if let caps = row["capabilities"] as? [String] {
                    if let info = LLMScanner.ollamaInfo(name, base, size, params, caps) {
                        lock.lock(); infos.append(info); lock.unlock()
                    }
                    continue
                }
                // Older Ollama: ask /api/show for this model's capabilities.
                guard let show = Loopback.url(base, "/api/show") else { continue }
                inner.enter()
                Loopback.fetchJSON(detail, Loopback.request(show, method: "POST", json: ["model": name], timeout: 0.9)) { obj, _ in
                    let o = obj as? [String: Any]
                    var caps = o?["capabilities"] as? [String]
                    if caps == nil {
                        // Very old servers: a CLIP projector in the model families means it can see.
                        let fams = ((o?["details"] as? [String: Any])?["families"] as? [String]) ?? []
                        caps = ["completion"] + (fams.contains { $0.lowercased() == "clip" || $0.lowercased() == "mllama" } ? ["vision"] : [])
                    }
                    if let info = LLMScanner.ollamaInfo(name, base, size, params, caps ?? ["completion"]) {
                        lock.lock(); infos.append(info); lock.unlock()
                    }
                    inner.leave()
                }
            }
            inner.notify(queue: .global()) {
                lock.lock()
                let found = infos.map { m -> LLMModelInfo in
                    var m = m
                    m.loaded = loaded.contains(m.name)
                    return m
                }
                lock.unlock()
                r.addModels(found)
                done()
            }
        }
    }

    static func ollamaInfo(_ name: String, _ base: String, _ size: Int64?, _ params: String?, _ caps: [String]) -> LLMModelInfo? {
        let c = Set(caps.map { $0.lowercased() })
        // Embedding-only models can't write commands.
        if c.contains("embedding") && !c.contains("completion") { return nil }
        return LLMModelInfo(server: .ollama, baseURL: base, name: name, sizeBytes: size,
                            vision: c.contains("vision"), tools: c.contains("tools"),
                            thinking: c.contains("thinking"), loaded: nil, parameterSize: params)
    }

    // MARK: - LM Studio

    private func probeLMStudio(_ probe: URLSession, _ detail: URLSession, _ r: ScanResults, done: @escaping () -> Void) {
        let base = LLMScanner.lmStudioBase
        guard let v1 = Loopback.url(base, "/api/v1/models"), let v0 = Loopback.url(base, "/api/v0/models") else { done(); return }
        Loopback.fetchJSON(probe, Loopback.request(v1, timeout: 0.35)) { obj, code in
            if code == 200, let rows = (obj as? [String: Any])?["models"] as? [[String: Any]] {
                r.addServer(.lmStudio, base, running: true, app: nil)
                var infos: [LLMModelInfo] = []
                for row in rows {
                    let type = (row["type"] as? String)?.lowercased() ?? "llm"
                    guard type == "llm" || type == "vlm", let key = (row["key"] as? String) ?? (row["id"] as? String) else { continue }
                    let caps = row["capabilities"] as? [String: Any]
                    let loadedList = row["loaded_instances"] as? [Any]
                    infos.append(LLMModelInfo(
                        server: .lmStudio, baseURL: base, name: key,
                        sizeBytes: (row["size_bytes"] as? NSNumber)?.int64Value,
                        vision: (caps?["vision"] as? Bool) == true || type == "vlm",
                        tools: (caps?["trained_for_tool_use"] as? Bool) == true,
                        thinking: caps?["reasoning"] != nil,
                        loaded: loadedList.map { !$0.isEmpty },
                        parameterSize: row["params_string"] as? String))
                }
                r.addModels(infos)
                done()
                return
            }
            if code == 0 {   // nothing listening
                r.addServer(.lmStudio, base, running: false, app: LLMScanner.installedApp(["LM Studio.app"]))
                done(); return
            }
            // Older LM Studio: the v0 API.
            Loopback.fetchJSON(detail, Loopback.request(v0, timeout: 0.9)) { obj, code in
                guard code == 200, let rows = (obj as? [String: Any])?["data"] as? [[String: Any]] else {
                    r.addServer(.lmStudio, base, running: code != 0, app: LLMScanner.installedApp(["LM Studio.app"]))
                    done(); return
                }
                r.addServer(.lmStudio, base, running: true, app: nil)
                let infos = rows.compactMap { row -> LLMModelInfo? in
                    let type = (row["type"] as? String)?.lowercased() ?? "llm"
                    guard type == "llm" || type == "vlm", let id = row["id"] as? String else { return nil }
                    return LLMModelInfo(server: .lmStudio, baseURL: base, name: id, sizeBytes: nil,
                                        vision: type == "vlm", tools: false, thinking: false,
                                        loaded: (row["state"] as? String).map { $0 == "loaded" }, parameterSize: nil)
                }
                r.addModels(infos)
                done()
            }
        }
    }

    // MARK: - llama.cpp (llama-server)

    private func probeLlamaCpp(_ base: String, _ probe: URLSession, _ detail: URLSession, _ r: ScanResults,
                               done: @escaping () -> Void) {
        guard let props = Loopback.url(base, "/props"), let models = Loopback.url(base, "/v1/models") else { done(); return }
        Loopback.fetchJSON(probe, Loopback.request(props, timeout: 0.35)) { pobj, pcode in
            if pcode == 0 { done(); return }     // nothing on this port
            let p = pobj as? [String: Any]
            let isLlama = pcode == 200 && (p?["modalities"] != nil || p?["default_generation_settings"] != nil
                                           || p?["model_path"] != nil || p?["build_info"] != nil)
            let propVision = ((p?["modalities"] as? [String: Any])?["vision"] as? Bool) == true
            Loopback.fetchJSON(detail, Loopback.request(models, timeout: 0.9)) { mobj, mcode in
                let o = mobj as? [String: Any]
                let rows = (o?["data"] as? [[String: Any]]) ?? (o?["models"] as? [[String: Any]]) ?? []
                guard mcode == 200, !rows.isEmpty else {
                    if isLlama { r.addServer(.llamaCpp, base, running: true, app: nil) }
                    done(); return
                }
                let kind: LLMServerKind = isLlama ? .llamaCpp : .openAICompatible
                r.addServer(kind, base, running: true, app: nil)
                let infos = rows.compactMap { row -> LLMModelInfo? in
                    guard let id = (row["id"] as? String) ?? (row["model"] as? String) ?? (row["name"] as? String) else { return nil }
                    let inputs = ((row["architecture"] as? [String: Any])?["input_modalities"] as? [String]) ?? []
                    let vision = propVision || inputs.contains { $0.lowercased() == "image" }
                    let meta = row["meta"] as? [String: Any]
                    return LLMModelInfo(server: kind, baseURL: base, name: id,
                                        sizeBytes: (meta?["size"] as? NSNumber)?.int64Value,
                                        vision: vision, tools: false, thinking: false,
                                        loaded: true, parameterSize: nil)
                }
                r.addModels(infos)
                done()
            }
        }
    }

    // MARK: - Jan

    private func probeJan(_ probe: URLSession, _ r: ScanResults, done: @escaping () -> Void) {
        let base = LLMScanner.janBase
        guard let url = Loopback.url(base, "/v1/models") else { done(); return }
        Loopback.fetchJSON(probe, Loopback.request(url, timeout: 0.35)) { obj, code in
            guard code != 0 else {
                r.addServer(.jan, base, running: false, app: LLMScanner.installedApp(["Jan.app"]))
                done(); return
            }
            r.addServer(.jan, base, running: true, app: nil)
            let rows = ((obj as? [String: Any])?["data"] as? [[String: Any]]) ?? []
            let infos = rows.compactMap { row -> LLMModelInfo? in
                guard let id = row["id"] as? String else { return nil }
                let inputs = ((row["architecture"] as? [String: Any])?["input_modalities"] as? [String]) ?? []
                return LLMModelInfo(server: .jan, baseURL: base, name: id, sizeBytes: nil,
                                    vision: inputs.contains { $0.lowercased() == "image" },
                                    tools: false, thinking: false, loaded: nil, parameterSize: nil)
            }
            r.addModels(infos)
            done()
        }
    }

    /// Path of an installed app bundle (/Applications or ~/Applications), or nil.
    static func installedApp(_ names: [String]) -> String? {
        let fm = FileManager.default
        for dir in ["/Applications", NSHomeDirectory() + "/Applications"] {
            for n in names where fm.fileExists(atPath: dir + "/" + n) { return dir + "/" + n }
        }
        return nil
    }
}

/// Thread-safe collection of what the probes found.
private final class ScanResults {
    private let lock = NSLock()
    private var servers: [LLMServerStatus] = []
    private var models: [LLMModelInfo] = []

    func addServer(_ kind: LLMServerKind, _ base: String, running: Bool, app: String?) {
        lock.lock(); defer { lock.unlock() }
        servers.removeAll { $0.kind == kind && $0.baseURL == base }
        servers.append(LLMServerStatus(kind: kind, baseURL: base, running: running, installedAppPath: app))
    }

    func addModels(_ list: [LLMModelInfo]) {
        lock.lock(); defer { lock.unlock() }
        for m in list where !models.contains(where: { $0.id == m.id && $0.baseURL == m.baseURL }) { models.append(m) }
    }

    func makeReport(machine: ModelRanking.Machine) -> LLMScanReport {
        lock.lock()
        let s = servers.sorted { $0.kind.rawValue < $1.kind.rawValue }
        let m = models
        lock.unlock()
        return ModelRanking.report(servers: s, models: m, machine: machine)
    }
}

/// True only for the first caller.
final class OnceFlag {
    private let lock = NSLock()
    private var used = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if used { return false }
        used = true
        return true
    }
}
