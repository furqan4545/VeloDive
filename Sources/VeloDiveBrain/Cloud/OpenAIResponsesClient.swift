// OpenAI's Responses API (POST https://api.openai.com/v1/responses, streamed), two ways in:
//  - .chatGPT: the person's ChatGPT plan through Sign in with ChatGPT. OpenAI's rules for this:
//    store false and stream true on every request, the input as an array, system text as
//    `instructions`, and no max_output_tokens / temperature / top_p / user / metadata /
//    previous_response_id. A 401 renews the sign-in once and tries again.
//  - .openAI: an OpenAI API key (same request).
// Images go as input_image data URLs before the text. VeloDive's points are on a 0-1000 grid of
// the picture, so OpenAI resizing a screenshot doesn't move them.

import Foundation
import VeloDiveShared

final class OpenAIResponsesClient: LLMClient {
    let model: LLMModelInfo
    static let base = "https://api.openai.com/v1"
    var timeouts: StreamingRequest.Timeouts = {
        var t = StreamingRequest.Timeouts()
        t.connect = 15
        t.firstByte = 120
        t.idle = 60
        return t
    }()
    /// Off after a model refuses the reasoning setting (non-reasoning models) or reasoning
    /// summaries (unverified OpenAI organizations), for this client. Under `flagLock`.
    private var sendReasoning = true
    private var sendSummary = true
    private let flagLock = NSLock()

    init(model: LLMModelInfo) {
        self.model = model
    }

    private var provider: CloudProvider { model.server == .chatGPT ? .chatGPT : .openAI }

    func stream(messages: [ChatMessage], options: ChatOptions,
                onDelta: @escaping (String) -> Void,
                completion: @escaping (Result<LLMUsage, Error>) -> Void) -> Cancellable {
        let call = CloudCall()
        let once = OnceFlag()
        let finish: (Result<LLMUsage, Error>) -> Void = { r in
            call.finished()
            if once.claim() { completion(r) }
        }
        start(call, messages: messages, options: options, onDelta: onDelta, completion: finish,
              renewed: false, settingRetries: 0)
        return call
    }

    private func start(_ call: CloudCall, messages: [ChatMessage], options: ChatOptions,
                       onDelta: @escaping (String) -> Void,
                       completion: @escaping (Result<LLMUsage, Error>) -> Void,
                       renewed: Bool, settingRetries: Int) {
        // The client is held until the call ends (the caller may drop it after asking):
        // these closures are one-shot, so nothing is kept in a cycle.
        credential(forceRenew: renewed) { token in
            guard !call.isCancelled else { return }
            switch token {
            case .failure(let e):
                completion(.failure(e))
            case .success(let bearer):
                self.send(call, bearer: bearer, messages: messages, options: options, onDelta: onDelta,
                          completion: completion, renewed: renewed, settingRetries: settingRetries)
            }
        }
    }

    /// The bearer token: the API key, or a working ChatGPT access token. Background queue.
    private func credential(forceRenew: Bool, _ done: @escaping (Result<String, Error>) -> Void) {
        if provider == .openAI {
            let key = CloudStore.read().openAIKey
            DispatchQueue.global().async {
                if let k = key, !k.isEmpty { done(.success(k)) }
                else { done(.failure(VeloDiveError("Add an OpenAI API key in Settings › AI Model first."))) }
            }
        } else {
            ChatGPTSignIn.accessToken(force: forceRenew, completion: done)
        }
    }

    private func send(_ call: CloudCall, bearer: String, messages: [ChatMessage], options: ChatOptions,
                      onDelta: @escaping (String) -> Void,
                      completion: @escaping (Result<LLMUsage, Error>) -> Void,
                      renewed: Bool, settingRetries: Int) {
        let turns = CloudTurns(messages)
        flagLock.lock()
        let withReasoning = sendReasoning
        let withSummary = sendSummary && options.onThinking != nil
        flagLock.unlock()
        let body = OpenAIResponsesClient.body(model: model.name, turns: turns, options: options,
                                              reasoning: withReasoning, summary: withSummary,
                                              apiKey: provider == .openAI)
        var req = URLRequest(url: URL(string: OpenAIResponsesClient.base + "/responses")!,
                             cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 600)
        req.httpMethod = "POST"
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")

        let t0 = nowMillis()
        var firstToken: Double = 0
        var promptTokens = 0
        var replyChars = 0
        var truncated = false
        var sawEnd = false
        var stopAt: String?
        let sse = SSELines()
        let echo = PrefillEcho(turns.prefill)
        let stops = options.stop.filter { !$0.isEmpty }
        var said = ""
        let name = model.name
        let kind = model.server
        let provider = self.provider
        // The Responses API has no stop sequences: VeloDive's are applied here.
        let emit: (String) -> Void = { piece in
            guard !piece.isEmpty, stopAt == nil else { return }
            var piece = piece
            if !stops.isEmpty {
                let joined = said + piece
                if let hit = stops.compactMap({ s in joined.range(of: s).map { (s, $0) } }).min(by: { $0.1.lowerBound < $1.1.lowerBound }) {
                    stopAt = hit.0
                    let keep = joined[..<hit.1.lowerBound]
                    piece = keep.count > said.count ? String(keep.dropFirst(said.count)) : ""
                }
                said = joined
            }
            guard !piece.isEmpty else { return }
            if firstToken == 0 { firstToken = nowMillis() - t0 }
            replyChars += piece.count
            onDelta(piece)
        }
        let request = StreamingRequest(
            request: req, timeouts: timeouts, label: "openai-responses",
            onLine: { raw in
                guard let (type, obj) = sse.feed(raw) else { return .proceed }
                switch type {
                case "response.output_text.delta":
                    echo.feed((obj["delta"] as? String) ?? "", emit)
                    if stopAt != nil { sawEnd = true; return .finish }
                case "response.reasoning_summary_text.delta", "response.reasoning_text.delta":
                    if let t = obj["delta"] as? String, !t.isEmpty { options.onThinking?(t) }
                case "response.completed", "response.incomplete":
                    sawEnd = true
                    let r = obj["response"] as? [String: Any] ?? [:]
                    if let u = r["usage"] as? [String: Any] { promptTokens = (u["input_tokens"] as? NSNumber)?.intValue ?? 0 }
                    if type == "response.incomplete" {
                        let why = (r["incomplete_details"] as? [String: Any])?["reason"] as? String ?? ""
                        truncated = why.contains("max_output_tokens")
                        if !truncated && why.contains("content_filter") {
                            return .fail(.server("content_filter: OpenAI stopped this answer."))
                        }
                    }
                    return .finish
                case "response.failed":
                    let e = (obj["response"] as? [String: Any])?["error"] as? [String: Any]
                    return .fail(.server(OpenAIResponsesClient.errorLine(e)))
                case "error":
                    let e = (obj["error"] as? [String: Any]) ?? obj
                    return .fail(.server(OpenAIResponsesClient.errorLine(e)))
                default:
                    break
                }
                return .proceed
            },
            onComplete: { failure in
                if let f = failure {
                    if case .http(let status, let data) = f {
                        let parts = CloudHTTP.errorParts(data)
                        // An expired ChatGPT token: renew once, then the same request again.
                        if status == 401 && provider == .chatGPT && !renewed, firstToken == 0 {
                            Log.info("chatgpt: 401, renewing the sign-in", "brain")
                            self.start(call, messages: messages, options: options, onDelta: onDelta,
                                       completion: completion, renewed: true, settingRetries: settingRetries)
                            return
                        }
                        // A refused setting: reasoning summaries (unverified organizations) or
                        // reasoning itself (models that don't reason). Once more without it; the
                        // retry doesn't renew the sign-in again (forceRenew only on a 401).
                        // One retry per refused setting (at most two), each without what was refused.
                        let low = (parts.message ?? "").lowercased()
                        if status == 400, settingRetries < 2, withSummary || withReasoning,
                           low.contains("summar") || low.contains("reasoning") {
                            self.flagLock.lock()
                            let modelWontReason = low.contains("not supported with this model") || low.contains("unsupported parameter")
                            if withReasoning && (modelWontReason || !(low.contains("summar") || low.contains("verif"))) {
                                self.sendReasoning = false   // no reasoning, so no summary either
                            } else if withSummary {
                                self.sendSummary = false     // "reasoning summaries …" (unverified organizations)
                            } else {
                                self.sendReasoning = false
                            }
                            self.flagLock.unlock()
                            self.start(call, messages: messages, options: options, onDelta: onDelta,
                                       completion: completion, renewed: false, settingRetries: settingRetries + 1)
                            return
                        }
                        let words = CloudErrors.words(parts.message ?? "HTTP \(status)", code: parts.code,
                                                      status: status, provider, model: name)
                        completion(.failure(VeloDiveError(words)))
                        return
                    }
                    completion(.failure(VeloDiveError(f.message(server: kind, baseURL: OpenAIResponsesClient.base, model: name))))
                    return
                }
                echo.finish(emit)
                if !sawEnd { Log.info("openai: the stream ended before its last event; the reply counts as cut", "brain") }
                let est = replyChars / 4 + 1
                let cut = truncated || !sawEnd
                let out = cut ? max(est, options.maxTokens) : min(est, max(0, options.maxTokens - 1))
                completion(.success(LLMUsage(promptTokens: promptTokens, outputTokens: out,
                                             firstTokenMillis: firstToken, totalMillis: nowMillis() - t0)))
            })
        request.internet = true
        call.run { request.start(); return request }
    }

    /// Nothing to load online, and a warm-up would use the plan or cost money.
    func warmUp() {}

    /// "code: message" from an error object (the code first, so the plan errors can be told apart).
    static func errorLine(_ e: [String: Any]?) -> String {
        let message = (e?["message"] as? String) ?? "unknown error"
        if let code = (e?["code"] as? String) ?? (e?["type"] as? String), !code.isEmpty { return code + ": " + message }
        return message
    }

    /// The effort for a request: quick steps "low"; a request that asks to think gets its level
    /// or "medium".
    static func effort(_ options: ChatOptions) -> String {
        guard options.think else { return "low" }
        let levels = ["low", "medium", "high", "xhigh"]
        if let l = options.thinkLevel?.lowercased(), levels.contains(l) { return l }
        return "medium"
    }

    static func body(model: String, turns: CloudTurns, options: ChatOptions, reasoning: Bool,
                     summary: Bool = false, apiKey: Bool) -> [String: Any] {
        let input: [[String: Any]] = turns.turns.map { t in
            if !t.user {
                return ["type": "message", "role": "assistant",
                        "content": [["type": "output_text", "text": t.text]]]
            }
            var content: [[String: Any]] = t.images.map { jpeg in
                ["type": "input_image", "image_url": "data:image/jpeg;base64," + jpeg.base64EncodedString(), "detail": "high"]
            }
            content.append(["type": "input_text", "text": t.text.isEmpty ? "(empty)" : t.text])
            return ["type": "message", "role": "user", "content": content]
        }
        var body: [String: Any] = [
            "model": model,
            "input": input,
            "stream": true,
            "store": false,
        ]
        if !turns.system.isEmpty { body["instructions"] = turns.system }
        if reasoning {
            // A summary of the thinking only when someone listens (onThinking).
            body["reasoning"] = summary ? ["effort": effort(options), "summary": "auto"] : ["effort": effort(options)]
        }
        // With a key the reply can be capped (thinking counts toward it, so it has room);
        // the ChatGPT plan takes no cap.
        if apiKey { body["max_output_tokens"] = min(64_000, max(16, options.maxTokens) + 12_000) }
        return body
    }
}
