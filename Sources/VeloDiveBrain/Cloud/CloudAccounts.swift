// Online models, connected by the person: a Claude API key, an OpenAI API key, or Sign in with
// ChatGPT (their ChatGPT plan). Each connected provider lists its models; they join every LLM
// scan (LLMScanner) and show in Settings › AI Model like the models on this Mac. The credentials
// are in CloudStore (a 0600 file); this keeps the model lists and the readable names.

import Foundation
import VeloDiveShared

public final class CloudAccounts: CloudConnecting {
    public static let shared = CloudAccounts()
    /// How many models each provider offers in the pickers (best first).
    static let listed = 5

    // MARK: - Status

    public func status(_ p: CloudProvider) -> CloudStatus {
        let file = CloudStore.read()
        return CloudAccounts.status(p, file)
    }

    static func status(_ p: CloudProvider, _ file: CloudAccountsFile) -> CloudStatus {
        let connected: Bool
        var account: String?
        switch p {
        case .claude:
            connected = !(file.claudeKey ?? "").isEmpty
            account = file.claudeKey.map(keyHint)
        case .openAI:
            connected = !(file.openAIKey ?? "").isEmpty
            account = file.openAIKey.map(keyHint)
        case .chatGPT:
            connected = file.chatGPT?.signedIn == true
            account = connected ? file.chatGPT?.email : nil
        case .openRouter, .deepSeek:
            let key = p == .openRouter ? file.openRouterKey : file.deepSeekKey
            connected = !(key ?? "").isEmpty
            account = key.map(keyHint)
        }
        let cache = file.models[p.rawValue]
        var ids = connected ? (cache?.ids ?? []) : []
        for id in (connected ? cache?.picked ?? [] : []) where !ids.contains(id) { ids.append(id) }
        var st = CloudStatus(provider: p, connected: connected, account: account,
                             models: ids.map { modelInfo($0, p, vision: cache?.sees($0) ?? true) })
        if p == .chatGPT && !connected { st.remembered = file.chatGPT?.email }
        return st
    }

    public var models: [LLMModelInfo] {
        let file = CloudStore.read()
        return CloudProvider.allCases.flatMap { CloudAccounts.status($0, file).models }
    }

    public func displayName(_ m: LLMModelInfo) -> String {
        guard let p = CloudProvider(serverKind: m.server) else { return m.name }
        let cache = CloudStore.read().models[p.rawValue]
        if let n = cache?.names[m.name], !n.isEmpty { return n }
        if let n = cache?.catalog?.first(where: { $0.id == m.name })?.name, !n.isEmpty { return n }
        return CloudAccounts.prettyName(m.name)
    }

    static func modelInfo(_ id: String, _ p: CloudProvider, vision: Bool = true) -> LLMModelInfo {
        let base: String
        switch p {
        case .claude: base = ClaudeClient.base
        case .openRouter: base = ChatCompletionsCloudClient.openRouterBase
        case .deepSeek: base = ChatCompletionsCloudClient.deepSeekBase
        default: base = OpenAIResponsesClient.base
        }
        // Their thinking is kept apart from the reply by the API (thinking: false keeps the agent
        // from looking for it in the text). `vision`: it takes pictures, so it can click.
        return LLMModelInfo(server: p.serverKind, baseURL: base, name: id, vision: vision, tools: false, thinking: false)
    }

    /// The key field for a key provider.
    static func setKey(_ f: inout CloudAccountsFile, _ p: CloudProvider, _ key: String?) {
        switch p {
        case .claude: f.claudeKey = key
        case .openAI: f.openAIKey = key
        case .openRouter: f.openRouterKey = key
        case .deepSeek: f.deepSeekKey = key
        case .chatGPT: break
        }
    }

    static func key(_ f: CloudAccountsFile, _ p: CloudProvider) -> String? {
        switch p {
        case .claude: return f.claudeKey
        case .openAI: return f.openAIKey
        case .openRouter: return f.openRouterKey
        case .deepSeek: return f.deepSeekKey
        case .chatGPT: return nil
        }
    }

    /// A fresh list that keeps the models the person picked (still offered), with their names
    /// and whether they see.
    static func keepingPicks(_ listed: CloudModelCache, old: CloudModelCache?) -> CloudModelCache {
        var out = listed
        let offered = Set((listed.catalog ?? []).map { $0.id } + listed.ids)
        let picks = (old?.picked ?? []).filter { offered.contains($0) }
        out.picked = picks.isEmpty ? nil : picks
        for id in picks {
            if let item = listed.catalog?.first(where: { $0.id == id }) {
                out.names[id] = item.name
                if item.vision, var v = out.vision, !v.contains(id) { v.append(id); out.vision = v }
            } else if let n = old?.names[id] {
                out.names[id] = n
            }
        }
        return out
    }

    /// The catalog entry for a model (limits, reasoning), from the saved list.
    static func catalogItem(_ id: String, _ p: CloudProvider) -> CatalogItem? {
        return CloudStore.read().models[p.rawValue]?.catalog?.first { $0.id == id }
    }

    // MARK: - Catalog (OpenRouter's hundreds of models)

    public func catalog(_ p: CloudProvider) -> [CloudModelEntry] {
        guard let cache = CloudStore.read().models[p.rawValue] else { return [] }
        if let all = cache.catalog { return all.map { CloudModelEntry(id: $0.id, name: $0.name, vision: $0.vision) } }
        return cache.ids.map { CloudModelEntry(id: $0, name: cache.names[$0] ?? CloudAccounts.prettyName($0), vision: cache.sees($0)) }
    }

    public func addModel(_ id: String, for p: CloudProvider) -> LLMModelInfo? {
        let item: CloudModelEntry? = catalog(p).first { $0.id == id }
        guard let entry = item else { return nil }
        CloudStore.update { f in
            guard var cache = f.models[p.rawValue] else { return }
            var picked = cache.picked ?? []
            if !cache.ids.contains(id) && !picked.contains(id) { picked.append(id) }
            cache.picked = picked
            cache.names[id] = entry.name
            if var v = cache.vision, entry.vision, !v.contains(id) { v.append(id); cache.vision = v }
            f.models[p.rawValue] = cache
        }
        return CloudAccounts.modelInfo(id, p, vision: entry.vision)
    }

    /// "…a1B2": enough to tell keys apart, never the key.
    static func keyHint(_ key: String) -> String { "key …" + String(key.suffix(4)) }

    /// "claude-opus-5-5" -> "Claude Opus 5.5"; "gpt-6.2-sol" -> "GPT-6.2 Sol".
    static func prettyName(_ id: String) -> String {
        let parts = id.split(separator: "-").map(String.init)
        guard let first = parts.first else { return id }
        if first.lowercased() == "gpt", parts.count > 1 {
            let rest = parts.dropFirst(2).map { $0.prefix(1).uppercased() + $0.dropFirst() }
            return (["GPT-" + parts[1]] + rest).joined(separator: " ")
        }
        var words: [String] = []
        var numbers: [String] = []
        for p in parts {
            if p.allSatisfy({ $0.isNumber }) && p.count <= 2 { numbers.append(p); continue }
            if !numbers.isEmpty { words.append(numbers.joined(separator: ".")); numbers = [] }
            if p.count == 8, p.allSatisfy({ $0.isNumber }) { continue }   // a date
            words.append(p.prefix(1).uppercased() + p.dropFirst())
        }
        if !numbers.isEmpty { words.append(numbers.joined(separator: ".")) }
        return words.joined(separator: " ").replacingOccurrences(of: "Deepseek", with: "DeepSeek")
    }

    // MARK: - Connect

    public func addKey(_ key: String, for p: CloudProvider,
                       completion: @escaping (Result<CloudStatus, Error>) -> Void) -> Cancellable {
        let token = CancelToken()
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let done: (Result<CloudStatus, Error>) -> Void = { r in
            DispatchQueue.main.async { if !token.isCancelled { completion(r) } }
        }
        guard p != .chatGPT else { done(.failure(VeloDiveError("ChatGPT uses Sign in with ChatGPT, not a key."))); return token }
        guard !key.isEmpty, !key.contains(" ") else { done(.failure(VeloDiveError("That doesn't look like an API key."))); return token }
        DispatchQueue.global().async {
            do {
                let listed = try CloudAccounts.listModels(p, credential: key)
                // Checked under the file lock, so a cancelled check never saves its key.
                let saved: Bool = CloudStore.update { f in
                    guard !token.isCancelled else { return false }
                    CloudAccounts.setKey(&f, p, key)
                    f.models[p.rawValue] = CloudAccounts.keepingPicks(listed, old: f.models[p.rawValue])
                    return true
                }
                guard saved else { return }
                Log.info("cloud: \(p.title) key added, \(listed.ids.count) models", "brain")
                done(.success(self.status(p)))
            } catch {
                done(.failure(error))
            }
        }
        return token
    }

    public func signInChatGPT(differentAccount: Bool, open: @escaping (URL) -> Void,
                              completion: @escaping (Result<CloudStatus, Error>) -> Void) -> Cancellable {
        let call = CloudCall()
        call.run {
            ChatGPTSignIn.start(differentAccount: differentAccount, open: open) { result in
                switch result {
                case .failure(let e):
                    guard !call.isCancelled else { return }
                    completion(.failure(e))
                case .success:
                    // Signed in either way; a list that fails now is listed again on Use.
                    DispatchQueue.global().async {
                        do { try self.relist(.chatGPT) } catch {
                            Log.info("chatgpt: signed in, models not listed yet: \(error.localizedDescription)", "brain")
                        }
                        let st = self.status(.chatGPT)
                        DispatchQueue.main.async {
                            guard !call.isCancelled else { return }
                            completion(.success(st))
                        }
                    }
                }
            }
        }
        return call
    }

    public func disconnect(_ p: CloudProvider, waitForRevoke: Bool, completion: @escaping (Bool?) -> Void) {
        DispatchQueue.global().async {
            let revoke = self.forget(p)
            if !waitForRevoke || revoke == nil { DispatchQueue.main.async { completion(nil) } }
            guard let (token, client) = revoke else { return }
            let confirmed = CloudAccounts.revoke(token, clientID: client)
            if waitForRevoke { DispatchQueue.main.async { completion(confirmed) } }
        }
    }

    /// Clears the provider's credentials and models; returns the ChatGPT refresh token to revoke.
    private func forget(_ p: CloudProvider) -> (String, String)? {
        var revoke: (String, String)?
        CloudStore.update { f in
            switch p {
            case .claude, .openAI, .openRouter, .deepSeek: CloudAccounts.setKey(&f, p, nil)
            case .chatGPT:
                if let c = f.chatGPT, let r = c.refreshToken { revoke = (r, c.clientID) }
                // The account, its email, its issued app id and this Mac's host id stay (OpenAI:
                // keep the account/app mapping); the next sign-in reuses them.
                f.chatGPT?.accessToken = nil
                f.chatGPT?.refreshToken = nil
                f.chatGPT?.idToken = nil
                f.chatGPTPendingClientID = nil
                f.chatGPTNewAccount = nil
            }
            f.models[p.rawValue] = nil
        }
        Log.info("cloud: \(p.title) disconnected", "brain")
        return revoke
    }

    public func refreshModels(completion: @escaping ([CloudProvider: String]) -> Void) {
        DispatchQueue.global().async {
            var failed: [CloudProvider: String] = [:]
            for p in CloudProvider.allCases where self.status(p).connected {
                do { try self.relist(p) } catch {
                    failed[p] = error.localizedDescription
                    Log.info("cloud: \(p.title) models not listed: \(error.localizedDescription)", "brain")
                }
            }
            DispatchQueue.main.async { completion(failed) }
        }
    }

    /// Lists a connected provider's models again and saves them (blocking).
    private func relist(_ p: CloudProvider) throws {
        let credential: String
        switch p {
        case .claude, .openAI, .openRouter, .deepSeek: credential = CloudAccounts.key(CloudStore.read(), p) ?? ""
        case .chatGPT:
            let wait = DispatchSemaphore(value: 0)
            var token: Result<String, Error> = .failure(VeloDiveError("not signed in"))
            ChatGPTSignIn.accessToken { token = $0; wait.signal() }
            wait.wait()
            credential = try token.get()
        }
        let listed = try CloudAccounts.listModels(p, credential: credential)
        CloudStore.update { f in f.models[p.rawValue] = CloudAccounts.keepingPicks(listed, old: f.models[p.rawValue]) }
    }

    /// Sign-out at OpenAI too: the refresh token goes to the revocation endpoint from the OpenID
    /// configuration. Blocking, about 10 s at most (background queues only). Best effort: the
    /// tokens are already gone from this Mac.
    @discardableResult
    static func revoke(_ refreshToken: String, clientID: String) -> Bool {
        var req = URLRequest(url: URL(string: ChatGPTSignIn.configURL)!, timeoutInterval: 4)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        var endpoint: String?
        for _ in 0..<2 where endpoint == nil {
            let (data, code, _) = CloudHTTP.send(req)
            if code == 200, let d = data, let conf = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
                endpoint = conf["revocation_endpoint"] as? String
                break
            }
        }
        guard let url = endpoint else {
            Log.info("chatgpt: couldn't tell OpenAI about the sign-out (no revocation address)", "brain")
            return false
        }
        let body = ChatGPTSignIn.form(["token": refreshToken, "token_type_hint": "refresh_token", "client_id": clientID])
        var status = 0
        for _ in 0..<2 {
            status = (try? ChatGPTSignIn.postForm(url, body, timeout: 4))?.1 ?? 0
            if status != 0 && status < 500 { break }   // retry only a network error or a 5xx
        }
        Log.info("chatgpt: sign-out sent to OpenAI (HTTP \(status))", "brain")
        return status == 200
    }

    // MARK: - Model lists

    /// GET /v1/models for a provider (blocking). Throws in plain words when the credential fails.
    static func listModels(_ p: CloudProvider, credential: String) throws -> CloudModelCache {
        if p == .openRouter { return try listOpenRouter(credential) }
        if p == .deepSeek { return try listDeepSeek(credential) }
        let url = p == .claude ? ClaudeClient.base + "/v1/models?limit=100" : OpenAIResponsesClient.base + "/models"
        var req = URLRequest(url: URL(string: url)!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if p == .claude {
            req.setValue(credential, forHTTPHeaderField: "x-api-key")
            req.setValue(ClaudeClient.version, forHTTPHeaderField: "anthropic-version")
        } else {
            req.setValue("Bearer " + credential, forHTTPHeaderField: "Authorization")
        }
        let (data, code, error) = CloudHTTP.send(req)
        if let e = error { throw VeloDiveError("Couldn't reach \(p.title): \(e.localizedDescription)") }
        guard code == 200, let d = data, let json = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else {
            let parts: (message: String?, code: String?) = data.map(CloudHTTP.errorParts) ?? (nil, nil)
            if code == 401 || code == 403 {
                switch p {
                case .claude: throw VeloDiveError("Claude didn't accept that key. Copy it again from platform.claude.com › API Keys.")
                case .openAI: throw VeloDiveError("OpenAI didn't accept that key. Copy it again from platform.openai.com › API keys.")
                case .chatGPT, .openRouter, .deepSeek: throw VeloDiveError(CloudErrors.words(parts.message ?? "HTTP \(code)", code: parts.code, status: code, p, model: ""))
                }
            }
            throw VeloDiveError(CloudErrors.words(parts.message ?? "HTTP \(code)", code: parts.code, status: code, p, model: ""))
        }
        var entries: [(id: String, name: String?)] = []
        let items = (json["data"] as? [[String: Any]]) ?? (json["models"] as? [[String: Any]]) ?? []
        for item in items {
            if let vis = item["visibility"] as? String, vis != "list" { continue }
            guard let id = (item["slug"] as? String) ?? (item["id"] as? String) else { continue }
            let name = (item["display_name"] as? String) ?? (item["title"] as? String)
            entries.append((id, name))
        }
        let chosen: [(id: String, name: String?)]
        switch p {
        case .claude: chosen = claudeChoice(entries)
        case .openAI: chosen = openAIChoice(entries, plan: false)
        case .chatGPT: chosen = openAIChoice(entries, plan: true)
        case .openRouter, .deepSeek: chosen = entries   // listed by their own functions above
        }
        guard !chosen.isEmpty else {
            throw VeloDiveError("\(p.title) listed no models VeloDive can use for this account.")
        }
        var names: [String: String] = [:]
        for e in chosen { if let n = e.name { names[e.id] = n } }
        return CloudModelCache(ids: chosen.map { $0.id }, names: names)
    }

    /// GET with a key (blocking). nil body on a network error (thrown).
    private static func getJSON(_ url: String, key: String, openRouter: Bool = false) throws -> (Any?, Int, Data?) {
        var req = URLRequest(url: URL(string: url)!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        if openRouter { ChatCompletionsCloudClient.attribute(&req) }
        let (data, code, error) = CloudHTTP.send(req)
        if let e = error { throw VeloDiveError("Couldn't reach \(openRouter ? "OpenRouter" : "DeepSeek"): \(e.localizedDescription)") }
        return (data.flatMap { try? JSONSerialization.jsonObject(with: $0) }, code, data)
    }

    private static func keyRefused(_ p: CloudProvider, _ code: Int, _ data: Data?) -> VeloDiveError {
        if code == 401 || code == 403 {
            return VeloDiveError("\(p.title) didn't accept that key. Copy it again from \(p.keySite).")
        }
        let parts: (message: String?, code: String?) = data.map(CloudHTTP.errorParts) ?? (nil, nil)
        return VeloDiveError(CloudErrors.words(parts.message ?? "HTTP \(code)", code: parts.code, status: code, p, model: ""))
    }

    /// OpenRouter: the key is checked (GET /key, no model runs), then every model is listed for the
    /// picker; the menus get a few strong ones, a model that sees first (DeepSeek first when one sees).
    static func listOpenRouter(_ key: String) throws -> CloudModelCache {
        let (_, keyCode, keyData) = try getJSON(ChatCompletionsCloudClient.openRouterBase + "/key", key: key, openRouter: true)
        guard keyCode == 200 else { throw keyRefused(.openRouter, keyCode, keyData) }
        let (json, code, data) = try getJSON(ChatCompletionsCloudClient.openRouterBase + "/models", key: key, openRouter: true)
        guard code == 200, let items = (json as? [String: Any])?["data"] as? [[String: Any]] else { throw keyRefused(.openRouter, code, data) }
        var all: [(item: CatalogItem, created: Double)] = []
        for m in items {
            guard let id = m["id"] as? String else { continue }
            let arch = m["architecture"] as? [String: Any]
            let inputs = (arch?["input_modalities"] as? [String]) ?? []
            let outputs = (arch?["output_modalities"] as? [String]) ?? ["text"]
            // Text replies only (no image, audio or video makers); ":batch" variants answer later
            // in bulk, never as a live stream.
            guard outputs.contains("text"), !outputs.contains(where: { ["image", "audio", "video"].contains($0) }),
                  !id.hasSuffix(":batch") else { continue }
            let name = (m["name"] as? String) ?? id
            let top = m["top_provider"] as? [String: Any]
            let params = (m["supported_parameters"] as? [String]) ?? []
            let item = CatalogItem(id: id, name: name, vision: inputs.contains("image"),
                                   context: (m["context_length"] as? NSNumber)?.intValue,
                                   maxOutput: (top?["max_completion_tokens"] as? NSNumber)?.intValue,
                                   reasons: m["reasoning"] != nil || params.contains("reasoning") || params.contains("include_reasoning"))
            all.append((item, (m["created"] as? NSNumber)?.doubleValue ?? 0))
        }
        guard !all.isEmpty else { throw VeloDiveError("OpenRouter listed no models.") }
        // Newest first within each family; the families VeloDive offers in its menus.
        let byNew = all.sorted { $0.created > $1.created }.map { $0.item }
        func newest(_ needle: String, vision: Bool?) -> CatalogItem? {
            // The plain model, not a variant (":free", ":tee", …), for the menus.
            byNew.first { $0.id.lowercased().contains(needle) && !$0.id.contains(":") && (vision == nil || $0.vision == vision!) }
        }
        var picks: [CatalogItem] = []
        for (needle, vision) in [("deepseek", true), ("deepseek", false), ("anthropic/claude", true), ("openai/gpt", true),
                                 ("google/gemini", true), ("qwen", true)] as [(String, Bool?)] {
            if let m = newest(needle, vision: vision), !picks.contains(m) { picks.append(m) }
        }
        if picks.isEmpty { picks = Array(byNew.prefix(5)) }
        // The first one does both jobs, so it must see.
        if let i = picks.firstIndex(where: { $0.vision }), i > 0 { picks.insert(picks.remove(at: i), at: 0) }
        var names: [String: String] = [:]
        for m in picks { names[m.id] = m.name }
        return CloudModelCache(ids: picks.map { $0.id }, names: names, vision: all.filter { $0.item.vision }.map { $0.item.id },
                               catalog: byNew)
    }

    /// DeepSeek: GET /models with the key (checks it too). deepseek-flash sees and comes first.
    static func listDeepSeek(_ key: String) throws -> CloudModelCache {
        let (json, code, data) = try getJSON(ChatCompletionsCloudClient.deepSeekBase + "/models", key: key)
        guard code == 200, let items = (json as? [String: Any])?["data"] as? [[String: Any]] else { throw keyRefused(.deepSeek, code, data) }
        var list: [CatalogItem] = []
        for m in items {
            guard let id = m["id"] as? String else { continue }
            let inputs = (m["input_modalities"] as? [String]) ?? []
            // Known: deepseek-flash takes pictures; when the list doesn't say, go by that.
            let vision = inputs.isEmpty ? id.contains("flash") : inputs.contains("image")
            list.append(CatalogItem(id: id, name: (m["name"] as? String) ?? CloudAccounts.prettyName(id), vision: vision,
                                    context: (m["context_window"] as? NSNumber)?.intValue,
                                    maxOutput: (m["max_output_tokens"] as? NSNumber)?.intValue, reasons: true))
        }
        guard !list.isEmpty else { throw VeloDiveError("DeepSeek listed no models for this key.") }
        list.sort { ($0.vision ? 0 : 1, $0.id) < ($1.vision ? 0 : 1, $1.id) }
        var names: [String: String] = [:]
        for m in list { names[m.id] = m.name.lowercased().hasPrefix("deepseek") ? m.name : CloudAccounts.prettyName(m.id) }
        return CloudModelCache(ids: list.map { $0.id }, names: names, vision: list.filter { $0.vision }.map { $0.id }, catalog: list)
    }

    /// Claude: newest first as the API lists them, Claude Opus 5.5 first when offered, no dated
    /// snapshots of older generations.
    static func claudeChoice(_ entries: [(id: String, name: String?)]) -> [(id: String, name: String?)] {
        var list = entries.filter { $0.id.hasPrefix("claude-") }
        if let i = list.firstIndex(where: { $0.id == "claude-opus-5-5" }) { list.insert(list.remove(at: i), at: 0) }
        let undated = list.filter { e in !e.id.split(separator: "-").contains { $0.count == 8 && $0.allSatisfy { $0.isNumber } } }
        return Array((undated.isEmpty ? list : undated).prefix(listed))
    }

    /// OpenAI: chat models that can see, the newest full model first (mini/nano after).
    static func openAIChoice(_ entries: [(id: String, name: String?)], plan: Bool) -> [(id: String, name: String?)] {
        let notChat = ["audio", "realtime", "tts", "transcribe", "image", "embedding", "search", "moderation",
                       "dall", "whisper", "instruct", "babbage", "davinci"]
        let usable = entries.filter { e in
            let n = e.id.lowercased()
            if notChat.contains(where: { n.contains($0) }) { return false }
            return plan || n.hasPrefix("gpt-") || (n.first == "o" && n.dropFirst().first?.isNumber == true)
        }
        func score(_ id: String) -> Double {
            let n = id.lowercased()
            var s = 0.0
            if n.hasPrefix("gpt-") {
                let v = n.dropFirst(4).prefix { $0.isNumber || $0 == "." }
                s = (Double(v) ?? 0) * 100
            }
            if n.contains("mini") || n.contains("nano") { s -= 60 }
            if n.contains("codex") { s -= 30 }
            if n.range(of: "-20[0-9]{2}", options: .regularExpression) != nil { s -= 5 }
            return s
        }
        // Plan models keep the server's order when nothing tells them apart.
        let indexed = usable.enumerated().map { ($0.offset, $0.element) }
        let sorted = indexed.sorted { a, b in
            let sa = score(a.1.id), sb = score(b.1.id)
            return sa != sb ? sa > sb : a.0 < b.0
        }.map { $0.1 }
        return Array(sorted.prefix(listed))
    }
}
