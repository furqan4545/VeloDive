// Ollama's native /api/chat, streamed as NDJSON (never the /v1 endpoint: it can't set
// keep_alive or num_ctx). think:false, keep_alive, temperature/num_predict/num_ctx/stop.
// Images go as raw base64 (no data: prefix).

import Foundation
import VeloDiveShared

final class OllamaClient: LLMClient {
    let model: LLMModelInfo
    /// Connect 2 s, first token 60 s (a cold model load), idle 20 s.
    var timeouts = StreamingRequest.Timeouts()
    private let warmLock = NSLock()
    private var lastWarm: Double = -1e12
    private var warming = false

    init(model: LLMModelInfo) {
        self.model = model
    }

    func stream(messages: [ChatMessage], options: ChatOptions,
                onDelta: @escaping (String) -> Void,
                completion: @escaping (Result<LLMUsage, Error>) -> Void) -> Cancellable {
        let t0 = nowMillis()
        var firstToken: Double = 0
        var promptTokens = 0
        var outputTokens = 0
        var truncated = false
        let name = model.name
        let base = model.baseURL

        guard let url = Loopback.url(base, "/api/chat") else {
            let token = CancelToken()
            DispatchQueue.global().async { completion(.failure(VeloDiveError("Bad Ollama address: \(base)"))) }
            return token
        }
        let body = OllamaClient.chatBody(model: model, messages: messages, options: options, stream: true)
        let req = Loopback.request(url, method: "POST", json: body, timeout: 120)

        let request = StreamingRequest(
            request: req, timeouts: timeouts, label: "ollama",
            onLine: { line in
                guard !line.isEmpty,
                      let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else {
                    return .proceed
                }
                if let err = obj["error"] as? String { return .fail(.server(err)) }
                if let msg = obj["message"] as? [String: Any] {
                    // think: true streams the reasoning in its own field before the answer.
                    if let thought = msg["thinking"] as? String, !thought.isEmpty { options.onThinking?(thought) }
                    if let piece = msg["content"] as? String, !piece.isEmpty {
                        if firstToken == 0 { firstToken = nowMillis() - t0 }
                        onDelta(piece)
                    }
                }
                if (obj["done"] as? Bool) == true {
                    promptTokens = (obj["prompt_eval_count"] as? NSNumber)?.intValue ?? 0
                    outputTokens = (obj["eval_count"] as? NSNumber)?.intValue ?? 0
                    truncated = (obj["done_reason"] as? String) == "length"
                    if let load = obj["load_duration"] as? NSNumber, load.doubleValue > 50_000_000 {
                        Log.debug("ollama \(name): model load took \(Int(load.doubleValue / 1_000_000)) ms", "brain")
                    }
                    return .finish
                }
                return .proceed
            },
            onComplete: { failure in
                if let f = failure {
                    completion(.failure(VeloDiveError(f.message(server: .ollama, baseURL: base, model: name))))
                    return
                }
                // A reply cut at the token limit reports outputTokens >= maxTokens so the
                // caller can drop the half line (LLMUsage has no finish-reason field); one
                // that ended by itself never does, even when it used exactly the limit.
                let out = truncated ? max(outputTokens, options.maxTokens)
                                    : min(outputTokens, max(0, options.maxTokens - 1))
                completion(.success(LLMUsage(promptTokens: promptTokens, outputTokens: out,
                                             firstTokenMillis: firstToken, totalMillis: nowMillis() - t0)))
            })
        request.start()
        return request
    }

    /// Loads the model (with the same num_ctx the planner uses, so Ollama doesn't reload it
    /// later) and caches the planner's system prompt. Fire and forget; at most one at a time
    /// and not more often than every 20 s.
    func warmUp() {
        warmLock.lock()
        let now = nowMillis()
        let skip = warming || now - lastWarm < 20_000
        if !skip { warming = true; lastWarm = now }
        warmLock.unlock()
        guard !skip, let url = Loopback.url(model.baseURL, "/api/chat") else { return }
        var options = ChatOptions()
        options.maxTokens = 1
        // The system prompt this model is asked with (GUI-Owl's own, VeloDive's, none for UI-TARS),
        // so the server caches the right prefix.
        var messages = [ChatMessage(role: .user, text: "Reply with: done")]
        if let system = ModelDialects.warmUpSystem(forModel: model.name) {
            messages.insert(ChatMessage(role: .system, text: system), at: 0)
        }
        let body = OllamaClient.chatBody(model: model, messages: messages, options: options, stream: false)
        let req = Loopback.request(url, method: "POST", json: body, timeout: 120)
        let session = Loopback.session(requestTimeout: 120)
        let t0 = nowMillis()
        let name = model.name
        session.dataTask(with: req) { [weak self] data, response, error in
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if let e = error {
                Log.info("warm-up of \(name) failed: \(e.localizedDescription)", "brain")
            } else if code != 200 {
                Log.info("warm-up of \(name) failed: \(data.flatMap(Loopback.serverMessage) ?? "HTTP \(code)")", "brain")
            } else {
                Log.info("warmed \(name) in \(Int(nowMillis() - t0)) ms", "brain")
            }
            session.finishTasksAndInvalidate()
            guard let self = self else { return }
            self.warmLock.lock(); self.warming = false; self.warmLock.unlock()
        }.resume()
    }

    /// The /api/chat request body.
    static func chatBody(model: LLMModelInfo, messages: [ChatMessage], options: ChatOptions,
                         stream: Bool) -> [String: Any] {
        var opts: [String: Any] = [
            "temperature": options.temperature,
            "num_predict": options.maxTokens,
            "num_ctx": options.numCtx,
        ]
        if !options.stop.isEmpty { opts["stop"] = options.stop }
        var body: [String: Any] = [
            "model": model.name,
            "stream": stream,
            "keep_alive": options.keepAlive,
            "options": opts,
            "messages": messages.map { m -> [String: Any] in
                var d: [String: Any] = ["role": m.role.rawValue, "content": m.text]
                if !m.imagesJPEG.isEmpty { d["images"] = m.imagesJPEG.map { $0.base64EncodedString() } }
                return d
            },
        ]
        // Only thinking models accept the field; older Ollama rejects it for other models.
        if model.thinking {
            if options.think, let level = options.thinkLevel { body["think"] = level } else { body["think"] = options.think }
        }
        return body
    }
}
