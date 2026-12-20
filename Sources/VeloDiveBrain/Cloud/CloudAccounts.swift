// Online models, connected by the person: a Claude API key, an OpenAI API key, or Sign in with
// ChatGPT (their ChatGPT plan). Each connected provider lists its models; they join every LLM
// scan (LLMScanner) and show in Settings › Brain like the models on this Mac. The credentials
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
        }
        let ids = connected ? (file.models[p.rawValue]?.ids ?? []) : []
        var st = CloudStatus(provider: p, connected: connected, account: account,
                             models: ids.map { modelInfo($0, p) })
        if p == .chatGPT && !connected { st.remembered = file.chatGPT?.email }
        return st
    }

    public var models: [LLMModelInfo] {
        let file = CloudStore.read()
        return CloudProvider.allCases.flatMap { CloudAccounts.status($0, file).models }
    }

    public func displayName(_ m: LLMModelInfo) -> String {
        guard let p = CloudProvider(serverKind: m.server) else { return m.name }
        if let n = CloudStore.read().models[p.rawValue]?.names[m.name], !n.isEmpty { return n }
        return CloudAccounts.prettyName(m.name)
    }

    static func modelInfo(_ id: String, _ p: CloudProvider) -> LLMModelInfo {
        let base = p == .claude ? ClaudeClient.base : OpenAIResponsesClient.base
        // Online models see; their thinking is kept apart from the reply by the API.
        return LLMModelInfo(server: p.serverKind, baseURL: base, name: id, vision: true, tools: false, thinking: false)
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
        return words.joined(separator: " ")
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
                    if p == .claude { f.claudeKey = key } else { f.openAIKey = key }
                    f.models[p.rawValue] = listed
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
            case .claude: f.claudeKey = nil
            case .openAI: f.openAIKey = nil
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
        case .claude: credential = CloudStore.read().claudeKey ?? ""
        case .openAI: credential = CloudStore.read().openAIKey ?? ""
        case .chatGPT:
            let wait = DispatchSemaphore(value: 0)
            var token: Result<String, Error> = .failure(VeloDiveError("not signed in"))
            ChatGPTSignIn.accessToken { token = $0; wait.signal() }
            wait.wait()
            credential = try token.get()
        }
        let listed = try CloudAccounts.listModels(p, credential: credential)
        CloudStore.update { $0.models[p.rawValue] = listed }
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
                case .chatGPT: throw VeloDiveError(CloudErrors.words(parts.message ?? "HTTP \(code)", code: parts.code, status: code, p, model: ""))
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
        }
        guard !chosen.isEmpty else {
            throw VeloDiveError("\(p.title) listed no models VeloDive can use for this account.")
        }
        var names: [String: String] = [:]
        for e in chosen { if let n = e.name { names[e.id] = n } }
        return CloudModelCache(ids: chosen.map { $0.id }, names: names)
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
