// Claude through the Messages API (POST https://api.anthropic.com/v1/messages, streamed), with
// the person's API key from platform.claude.com. Raw HTTP: Swift has no official Anthropic SDK.
//
// - Thinking: Claude Opus 5.5 always thinks (adaptive); the depth is output_config.effort, which
//   VeloDive sets to "low" for its quick steps and higher only when a request asks to think. Thinking
//   counts toward max_tokens, so max_tokens has room for it on top of the reply VeloDive wants.
// - The thinking text is "omitted" unless the caller listens (onThinking): then "summarized".
// - The system prompt is cached (cache_control), so every step after the first reads it cheaply.
// - Server-side fallbacks ("default") re-run a request a safety classifier declines on the model
//   Anthropic recommends, on the same stream; a refusal that still comes back is reported.
// - No temperature (the 2026-10-21 API refuses sampling settings), no prefill (CloudTurns).

import Foundation
import VeloDiveShared

final class ClaudeClient: LLMClient {
    let model: LLMModelInfo
    static let base = "https://api.anthropic.com"
    static let version = "2026-10-21"
    static let fallbackBeta = "server-side-fallback-2026-07-01"
    var timeouts: StreamingRequest.Timeouts = {
        var t = StreamingRequest.Timeouts()
        t.connect = 15
        t.firstByte = 120
        t.idle = 60
        return t
    }()

    init(model: LLMModelInfo) {
        self.model = model
    }

    func stream(messages: [ChatMessage], options: ChatOptions,
                onDelta: @escaping (String) -> Void,
                completion: @escaping (Result<LLMUsage, Error>) -> Void) -> Cancellable {
        let call = CloudCall()
        guard let key = CloudStore.read().claudeKey, !key.isEmpty else {
            DispatchQueue.global().async { completion(.failure(VeloDiveError("Add a Claude API key in Settings › AI Model first."))) }
            return call
        }
        let turns = CloudTurns(messages)
        let body = ClaudeClient.body(model: model.name, turns: turns, options: options)
        var req = URLRequest(url: URL(string: ClaudeClient.base + "/v1/messages")!,
                             cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 600)
        req.httpMethod = "POST"
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.setValue(ClaudeClient.version, forHTTPHeaderField: "anthropic-version")
        if body["fallbacks"] != nil { req.setValue(ClaudeClient.fallbackBeta, forHTTPHeaderField: "anthropic-beta") }

        let t0 = nowMillis()
        var firstToken: Double = 0
        var promptTokens = 0
        var replyChars = 0
        var stopReason = ""
        var sawEnd = false
        var refusalWhy: String?
        let sse = SSELines()
        let echo = PrefillEcho(turns.prefill)
        let name = model.name
        let emit: (String) -> Void = { piece in
            guard !piece.isEmpty else { return }
            if firstToken == 0 { firstToken = nowMillis() - t0 }
            replyChars += piece.count
            onDelta(piece)
        }
        let request = StreamingRequest(
            request: req, timeouts: timeouts, label: "claude",
            onLine: { raw in
                guard let (type, obj) = sse.feed(raw) else { return .proceed }
                switch type {
                case "message_start":
                    let usage = (obj["message"] as? [String: Any])?["usage"] as? [String: Any] ?? [:]
                    promptTokens = ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"]
                        .reduce(0) { $0 + ((usage[$1] as? NSNumber)?.intValue ?? 0) }
                    if let served = (obj["message"] as? [String: Any])?["model"] as? String, served != name {
                        Log.info("claude: \(served) answered for \(name) (fallback)", "brain")
                    }
                case "content_block_start":
                    if let block = obj["content_block"] as? [String: Any], (block["type"] as? String) == "fallback" {
                        Log.info("claude: a safety check declined part way; the fallback model goes on", "brain")
                    }
                case "content_block_delta":
                    guard let delta = obj["delta"] as? [String: Any] else { break }
                    switch delta["type"] as? String {
                    case "text_delta":
                        echo.feed((delta["text"] as? String) ?? "", emit)
                    case "thinking_delta":
                        if let thought = delta["thinking"] as? String, !thought.isEmpty { options.onThinking?(thought) }
                    default: break
                    }
                case "message_delta":
                    if let d = obj["delta"] as? [String: Any] {
                        if let r = d["stop_reason"] as? String { stopReason = r }
                        if let details = d["stop_details"] as? [String: Any] {
                            refusalWhy = (details["explanation"] as? String) ?? (details["category"] as? String)
                        }
                    }
                case "message_stop":
                    sawEnd = true
                    return .finish
                case "error":
                    let e = obj["error"] as? [String: Any]
                    let text = (e?["message"] as? String) ?? "unknown error"
                    let code = (e?["type"] as? String) ?? ""
                    return .fail(.server(code.isEmpty ? text : code + ": " + text))
                default:
                    break
                }
                return .proceed
            },
            onComplete: { failure in
                call.finished()
                if let f = failure {
                    completion(.failure(VeloDiveError(f.message(server: .anthropic, baseURL: ClaudeClient.base, model: name))))
                    return
                }
                echo.finish(emit)
                if stopReason == "refusal" {
                    Log.info("claude: refused (\(refusalWhy ?? "no reason given"))", "brain")
                    completion(.failure(VeloDiveError("Claude declined this request. Try saying it another way, or use another model in Settings › AI Model.")))
                    return
                }
                // Only the reply's text counts (thinking isn't command lines); reaching the
                // limit is reported as the limit, as the local clients do.
                // A stream that ended before message_stop (a dropped connection) counts as cut.
                if !sawEnd { Log.info("claude: the stream ended before message_stop; the reply counts as cut", "brain") }
                let est = replyChars / 4 + 1
                let cut = stopReason == "max_tokens" || !sawEnd
                let out = cut ? max(est, options.maxTokens) : min(est, max(0, options.maxTokens - 1))
                completion(.success(LLMUsage(promptTokens: promptTokens, outputTokens: out,
                                             firstTokenMillis: firstToken, totalMillis: nowMillis() - t0)))
            })
        request.internet = true
        call.run { request.start(); return request }
        return call
    }

    /// Nothing to load: the model is always ready online (and a warm-up would cost money).
    func warmUp() {}

    // MARK: - Request body

    /// Models that take output_config.effort (Claude 4.6 and later).
    static func takesEffort(_ name: String) -> Bool {
        let n = name.lowercased()
        return ["opus-5", "sonnet-5", "haiku-5", "fable", "mythos", "opus-4-6", "opus-4-7", "opus-4-8", "sonnet-4-6"]
            .contains { n.contains($0) }
    }

    /// Models that take server-side fallbacks: "default".
    static func takesFallbacks(_ name: String) -> Bool {
        let n = name.lowercased()
        return n.contains("opus-5") || n.contains("fable-5") || n.contains("sonnet-5-5")
    }

    /// The effort for a request: quick steps "low"; a request that asks to think gets its level
    /// ("low", "medium", "high", "xhigh", "max") or "medium".
    static func effort(_ options: ChatOptions) -> String {
        guard options.think else { return "low" }
        let levels = ["low", "medium", "high", "xhigh", "max"]
        if let l = options.thinkLevel?.lowercased(), levels.contains(l) { return l }
        return "medium"
    }

    static func body(model: String, turns: CloudTurns, options: ChatOptions) -> [String: Any] {
        let messages: [[String: Any]] = turns.turns.map { t in
            var content: [[String: Any]] = t.images.map { jpeg in
                ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg",
                                             "data": jpeg.base64EncodedString()]]
            }
            content.append(["type": "text", "text": t.text.isEmpty ? "(empty)" : t.text])
            return ["role": t.user ? "user" : "assistant", "content": content]
        }
        // Room for thinking on top of the reply VeloDive wants (thinking counts toward max_tokens).
        let maxTokens = min(64_000, max(1, options.maxTokens) + 12_000)
        var body: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens,
            "stream": true,
            "messages": messages,
        ]
        if !turns.system.isEmpty {
            body["system"] = [["type": "text", "text": turns.system, "cache_control": ["type": "ephemeral"]]]
        }
        if !options.stop.isEmpty {
            body["stop_sequences"] = options.stop.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
        if takesEffort(model) {
            body["output_config"] = ["effort": effort(options)]
            body["thinking"] = ["type": "adaptive", "display": options.onThinking == nil ? "omitted" : "summarized"]
        }
        if takesFallbacks(model) { body["fallbacks"] = "default" }
        return body
    }
}
