// OpenRouter (any model, https://openrouter.ai/api/v1/chat/completions) and DeepSeek's own API
// (https://api.deepseek.com/chat/completions), both in OpenAI's chat-completions format, streamed,
// with the person's API key.
//
// - Images go as image_url data URLs before the text (only to models that take pictures).
// - Thinking: OpenRouter's unified `reasoning` ({effort}, hidden unless someone listens);
//   DeepSeek's `reasoning_effort` (its thinking streams as delta.reasoning_content). Quick steps
//   ask for "low". Thinking counts toward max_tokens on both, so max_tokens has room for it.
// - Mid-stream errors come as an `error` object on a 200 stream; ": OPENROUTER PROCESSING"
//   comment lines keep the connection open and are skipped.
// - OpenRouter is told the app (HTTP-Referer https://velodive.com, X-OpenRouter-Title VeloDive).

import Foundation
import VeloDiveShared

final class ChatCompletionsCloudClient: LLMClient {
    let model: LLMModelInfo
    static let openRouterBase = "https://openrouter.ai/api/v1"
    static let deepSeekBase = "https://api.deepseek.com"
    var timeouts: StreamingRequest.Timeouts = {
        var t = StreamingRequest.Timeouts()
        t.connect = 15
        t.firstByte = 150
        t.idle = 90
        return t
    }()

    init(model: LLMModelInfo) {
        self.model = model
    }

    private var provider: CloudProvider { model.server == .deepSeek ? .deepSeek : .openRouter }

    func stream(messages: [ChatMessage], options: ChatOptions,
                onDelta: @escaping (String) -> Void,
                completion: @escaping (Result<LLMUsage, Error>) -> Void) -> Cancellable {
        let call = CloudCall()
        let provider = self.provider
        let file = CloudStore.read()
        guard let key = (provider == .deepSeek ? file.deepSeekKey : file.openRouterKey), !key.isEmpty else {
            DispatchQueue.global().async {
                completion(.failure(VeloDiveError("Add a \(provider.title) API key in Settings › AI Model first.")))
            }
            return call
        }
        let turns = CloudTurns(messages)
        let body = ChatCompletionsCloudClient.body(provider: provider, model: model, turns: turns, options: options)
        let base = provider == .deepSeek ? ChatCompletionsCloudClient.deepSeekBase : ChatCompletionsCloudClient.openRouterBase
        var req = URLRequest(url: URL(string: base + "/chat/completions")!,
                             cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 600)
        req.httpMethod = "POST"
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        if provider == .openRouter { ChatCompletionsCloudClient.attribute(&req) }

        let t0 = nowMillis()
        var firstToken: Double = 0
        var promptTokens = 0
        var replyChars = 0
        var truncated = false
        var sawEnd = false
        let echo = PrefillEcho(turns.prefill)
        let name = model.name
        let emit: (String) -> Void = { piece in
            guard !piece.isEmpty else { return }
            if firstToken == 0 { firstToken = nowMillis() - t0 }
            replyChars += piece.count
            onDelta(piece)
        }
        let request = StreamingRequest(
            request: req, timeouts: timeouts, label: "chat-\(provider.rawValue)",
            onLine: { raw in
                let line = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
                guard line.hasPrefix("data:") else { return .proceed }   // ": OPENROUTER PROCESSING", event:, blanks
                let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" { sawEnd = true; return .finish }
                guard let obj = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] else {
                    return .proceed
                }
                if let e = obj["error"] as? [String: Any] {
                    let code = (e["code"] as? NSNumber).map { "http_\($0.intValue)" } ?? ((e["code"] as? String) ?? "")
                    let text = (e["message"] as? String) ?? "unknown error"
                    return .fail(.server(code.isEmpty ? text : code + ": " + text))
                }
                if let usage = obj["usage"] as? [String: Any] {
                    promptTokens = (usage["prompt_tokens"] as? NSNumber)?.intValue ?? promptTokens
                }
                if let c = (obj["choices"] as? [[String: Any]])?.first {
                    let delta = c["delta"] as? [String: Any] ?? [:]
                    // Thinking, kept apart from the reply: DeepSeek's reasoning_content, OpenRouter's
                    // reasoning (a string) or reasoning_details (typed parts).
                    if let thought = (delta["reasoning_content"] as? String) ?? (delta["reasoning"] as? String), !thought.isEmpty {
                        options.onThinking?(thought)
                    } else if let parts = delta["reasoning_details"] as? [[String: Any]] {
                        for p in parts { if let t = (p["text"] as? String) ?? (p["summary"] as? String), !t.isEmpty { options.onThinking?(t) } }
                    }
                    if let piece = delta["content"] as? String, !piece.isEmpty { echo.feed(piece, emit) }
                    if let finish = c["finish_reason"] as? String {
                        switch finish {
                        case "stop", "tool_calls": break
                        case "length": truncated = true
                        case "content_filter": return .fail(.server("content_filter: the provider's safety filter stopped this reply. Try saying it another way."))
                        case "insufficient_system_resource", "aborted":
                            return .fail(.server("http_503: \(provider.title) ran out of capacity part way through the reply."))
                        case "error": return .fail(.server("the model stopped with an error"))
                        default: truncated = true   // an end VeloDive doesn't know: don't trust the last line
                        }
                        sawEnd = true   // the usage chunk and [DONE] may still follow
                    }
                }
                return .proceed
            },
            onComplete: { failure in
                call.finished()
                if let f = failure {
                    completion(.failure(VeloDiveError(f.message(server: provider.serverKind, baseURL: base, model: name))))
                    return
                }
                echo.finish(emit)
                if !sawEnd { Log.info("\(provider.rawValue): the stream ended before its last event; the reply counts as cut", "brain") }
                let est = replyChars / 4 + 1
                let cut = truncated || !sawEnd
                let out = cut ? max(est, options.maxTokens) : min(est, max(0, options.maxTokens - 1))
                completion(.success(LLMUsage(promptTokens: promptTokens, outputTokens: out,
                                             firstTokenMillis: firstToken, totalMillis: nowMillis() - t0)))
            })
        request.internet = true
        call.run { request.start(); return request }
        return call
    }

    /// Nothing to load online, and a warm-up would cost money.
    func warmUp() {}

    /// OpenRouter's app attribution headers.
    static func attribute(_ req: inout URLRequest) {
        req.setValue("https://velodive.com", forHTTPHeaderField: "HTTP-Referer")
        req.setValue("VeloDive", forHTTPHeaderField: "X-OpenRouter-Title")
        req.setValue("VeloDive", forHTTPHeaderField: "X-Title")
    }

    /// Quick steps think a little; a request that asks to think gets its level, or medium (DeepSeek
    /// knows low, high and max: medium becomes high there).
    /// DeepSeek: quick steps don't think ("none"); a request to think gets "low" unless it names
    /// a higher level (its "high" default is too slow for the understanding step's soft cap).
    /// OpenRouter: quick steps "low", thinking "medium" or the level asked for.
    static func effort(_ options: ChatOptions, deepSeek: Bool) -> String {
        let levels = ["low", "medium", "high", "xhigh", "max"]
        let asked = options.thinkLevel?.lowercased()
        if deepSeek {
            guard options.think else { return "none" }
            guard let a = asked, levels.contains(a) else { return "low" }
            return a == "low" ? "low" : (a == "max" ? "max" : "high")
        }
        guard options.think else { return "low" }
        if let a = asked, levels.contains(a) { return a }
        return "medium"
    }

    /// max_tokens within the model's limits: the reply VeloDive wants, plus room for thinking when
    /// the model reasons, never past its longest reply or its context (less a prompt estimate).
    static func maxTokens(_ options: ChatOptions, item: CatalogItem?, promptChars: Int) -> Int {
        let reasons = item?.reasons ?? true
        var n = max(16, options.maxTokens) + (reasons ? 12_000 : 0)
        n = min(n, 64_000)
        if let cap = item?.maxOutput, cap > 0 { n = min(n, cap) }
        if let ctx = item?.context, ctx > 0 {
            let promptEstimate = promptChars / 3 + 1_500   // a screenshot is ~1,000-1,500 tokens
            n = min(n, max(256, ctx - promptEstimate))
        }
        return max(16, n)
    }

    static func body(provider: CloudProvider, model: LLMModelInfo, turns: CloudTurns, options: ChatOptions) -> [String: Any] {
        var messages: [[String: Any]] = []
        if !turns.system.isEmpty { messages.append(["role": "system", "content": turns.system]) }
        for t in turns.turns {
            if !t.user { messages.append(["role": "assistant", "content": t.text]); continue }
            // Pictures only to a model that takes them (a text-only model refuses the request).
            let images = model.vision ? t.images : []
            if images.isEmpty {
                messages.append(["role": "user", "content": t.text.isEmpty ? "(empty)" : t.text])
            } else {
                var parts: [[String: Any]] = images.map {
                    ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + $0.base64EncodedString(), "detail": "high"]]
                }
                parts.append(["type": "text", "text": t.text.isEmpty ? "(empty)" : t.text])
                messages.append(["role": "user", "content": parts])
            }
        }
        var body: [String: Any] = [
            "model": model.name,
            "messages": messages,
            "stream": true,
            "stream_options": ["include_usage": true],
            "max_tokens": maxTokens(options, item: CloudAccounts.catalogItem(model.name, provider),
                                    promptChars: turns.system.count + turns.turns.reduce(0) { $0 + $1.text.count }),
            "temperature": options.temperature,
        ]
        let stops = options.stop.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if !stops.isEmpty { body["stop"] = Array(stops.prefix(4)) }
        if provider == .deepSeek {
            body["reasoning_effort"] = effort(options, deepSeek: true)
        } else {
            // OpenRouter: models that don't reason ignore it; the thinking stays hidden unless
            // someone listens (it is billed either way).
            body["reasoning"] = ["effort": effort(options, deepSeek: false), "exclude": options.onThinking == nil]
        }
        return body
    }
}
