// HTTP setup for the model servers on this Mac: ephemeral sessions, never a proxy,
// short timeouts, JSON helpers and plain-words error messages.

import Foundation
import VeloDiveShared

enum Loopback {
    /// An ephemeral session that never goes through a proxy (loopback must not).
    static func session(requestTimeout: TimeInterval, delegate: URLSessionDelegate? = nil,
                        queue: OperationQueue? = nil) -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.connectionProxyDictionary = [:]
        c.timeoutIntervalForRequest = requestTimeout
        c.timeoutIntervalForResource = 24 * 3600
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        c.httpCookieStorage = nil
        c.waitsForConnectivity = false
        c.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: c, delegate: delegate, delegateQueue: queue)
    }

    static func url(_ base: String, _ path: String) -> URL? {
        var b = base
        while b.hasSuffix("/") { b.removeLast() }
        return URL(string: b + path)
    }

    static func request(_ url: URL, method: String = "GET", json: Any? = nil, timeout: TimeInterval) -> URLRequest {
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        r.httpMethod = method
        if let body = json {
            r.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [])
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        return r
    }

    /// GET/POST returning parsed JSON (or nil) — for quick probes.
    static func fetchJSON(_ session: URLSession, _ req: URLRequest,
                          completion: @escaping (Any?, Int) -> Void) {
        session.dataTask(with: req) { data, response, _ in
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let obj = data.flatMap { try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) }
            completion(obj, code)
        }.resume()
    }

    /// The server's own error text from a JSON body ({"error": "..."} or {"error": {"message": "..."}}).
    static func serverMessage(_ body: Data) -> String? {
        guard !body.isEmpty else { return nil }
        if let o = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            if let e = o["error"] as? String { return e }
            if let e = o["error"] as? [String: Any], let m = e["message"] as? String { return m }
            if let m = o["message"] as? String { return m }
            if let d = o["detail"] as? String { return d }
        }
        let text = String(decoding: body.prefix(400), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    static func serverName(_ kind: LLMServerKind) -> String {
        switch kind {
        case .ollama: return "Ollama"
        case .lmStudio: return "LM Studio"
        case .llamaCpp: return "llama.cpp"
        case .jan: return "Jan"
        case .mlx: return "the MLX server"
        case .openAICompatible: return "the model server"
        case .anthropic: return "Claude"
        case .openAI: return "OpenAI"
        case .chatGPT: return "ChatGPT"
        case .openRouter: return "OpenRouter"
        case .deepSeek: return "DeepSeek"
        }
    }
}

/// Why a streaming request ended badly, before it is put into plain words.
enum StreamFailure: Error {
    case cannotConnect             // nothing is listening (server not running)
    case connectTimeout            // no connection within the connect timeout
    case firstByteTimeout(TimeInterval)
    case idleTimeout(TimeInterval)
    case http(Int, Data)           // non-200 answer with its body
    case server(String)            // an error object inside the stream
    case transport(String)
}

extension StreamFailure {
    /// Plain-words message for the HUD and logs.
    func message(server: LLMServerKind, baseURL: String, model: String) -> String {
        if let provider = CloudProvider(serverKind: server) { return CloudErrors.message(self, provider, model: model) }
        let s = Loopback.serverName(server)
        switch self {
        case .cannotConnect:
            return server == .ollama
                ? "Ollama isn't running. Open the Ollama app, then try again."
                : "\(s) isn't running at \(baseURL). Start it, then try again."
        case .connectTimeout:
            return "\(s) didn't answer at \(baseURL) within 2 seconds."
        case .firstByteTimeout(let t):
            return "\(model) took more than \(Int(t)) seconds to start answering. It may still be loading; try again in a moment."
        case .idleTimeout(let t):
            return "\(model) stopped answering for \(Int(t)) seconds."
        case .http(let code, let body):
            let text = Loopback.serverMessage(body) ?? "HTTP \(code)"
            return plain(text, code: code, server: server, model: model)
        case .server(let text):
            return plain(text, code: 0, server: server, model: model)
        case .transport(let text):
            return "Couldn't talk to \(s): \(text)"
        }
    }

    private func plain(_ text: String, code: Int, server: LLMServerKind, model: String) -> String {
        let low = text.lowercased()
        let s = Loopback.serverName(server)
        if (low.contains("not found") && low.contains("model")) || (code == 404 && server == .ollama) {
            return "The model \(model) isn't installed in \(s). Pick another model in Settings › AI Model, or download it."
        }
        if low.contains("memory") || low.contains("out of memory") || low.contains("oom") {
            return "There isn't enough free memory to run \(model). Quit some apps or pick a smaller model."
        }
        if low.contains("does not support") || low.contains("not support") {
            return "\(model) can't do this: \(text)"
        }
        if code == 401 || code == 403 {
            return "\(s) wants an API key. Turn off its key requirement, or pick another server."
        }
        return "\(s) answered with an error: \(PlannerPrompt.clip(text, 200))"
    }
}
