// OpenAI-style /v1/chat/completions streamed as server-sent events, for LM Studio,
// llama.cpp's llama-server, Jan and other local OpenAI-compatible servers.
// Images go as data URLs, before the text.

import Foundation
import VeloDiveShared

final class OpenAIClient: LLMClient {
    let model: LLMModelInfo
    /// Connect 2 s, first token 60 s (a cold model load), idle 20 s.
    var timeouts = StreamingRequest.Timeouts()
    private let warmLock = NSLock()
    private var lastWarm: Double = -1e12

    init(model: LLMModelInfo) {
        self.model = model
        // Muse Glimmer reads a 1280 px screenshot plus the prompt at ~230 tokens/s on the M5 Pro
        // (6-7 s for 1 500 tokens) before its first token, and a long prompt takes longer.
        if model.isMuseGlimmer {
            timeouts.firstByte = 240      // as long as Understand.deadline: slower Macs need it
            timeouts.idle = 45
        }
    }

    func stream(messages: [ChatMessage], options: ChatOptions,
                onDelta: @escaping (String) -> Void,
                completion: @escaping (Result<LLMUsage, Error>) -> Void) -> Cancellable {
        let t0 = nowMillis()
        var firstToken: Double = 0
        var promptTokens = 0
        var outputTokens = 0
        var reasoningTokens = 0
        var pieces = 0
        var reasoningPieces = 0
        var truncated = false
        let name = model.name
        let base = model.baseURL
        let kind = model.server
        let glimmer = model.isMuseGlimmer

        guard let url = Loopback.url(base, "/v1/chat/completions") else {
            let token = CancelToken()
            DispatchQueue.global().async { completion(.failure(VeloDiveError("Bad server address: \(base)"))) }
            return token
        }
        let body = OpenAIClient.chatBody(model: model, messages: messages, options: options, stream: true)
        let req = Loopback.request(url, method: "POST", json: body, timeout: 120)
        // Muse Glimmer's raw output, split by who each message is for (see GlimmerChannels). Runs on
        // the request's queue, like onLine and onComplete.
        let channels = glimmer ? GlimmerChannels(onThinking: { thought in
            reasoningPieces += 1
            options.onThinking?(thought)
        }, onReply: { piece in
            if firstToken == 0 { firstToken = nowMillis() - t0 }
            pieces += 1
            onDelta(piece)
        }) : nil

        let request = StreamingRequest(
            request: req, timeouts: timeouts, label: "openai",
            onLine: { raw in
                let line = raw.trimmingCharacters(in: .whitespaces)
                guard line.hasPrefix("data:") else { return .proceed }   // "event:", ": comment", blank
                let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" { return .finish }
                guard let obj = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] else {
                    return .proceed
                }
                if let e = obj["error"] {
                    let text = (e as? String) ?? ((e as? [String: Any])?["message"] as? String) ?? "unknown error"
                    return .fail(.server(text))
                }
                if let usage = obj["usage"] as? [String: Any] {
                    promptTokens = (usage["prompt_tokens"] as? NSNumber)?.intValue ?? promptTokens
                    outputTokens = (usage["completion_tokens"] as? NSNumber)?.intValue ?? outputTokens
                    let details = usage["completion_tokens_details"] as? [String: Any]
                    reasoningTokens = (details?["reasoning_tokens"] as? NSNumber)?.intValue ?? reasoningTokens
                }
                if let choices = obj["choices"] as? [[String: Any]], let c = choices.first {
                    let delta = c["delta"] as? [String: Any]
                    // The reasoning, split out by the server (llama-server: reasoning_content), never goes
                    // into the reply. Muse Glimmer's goes to onThinking (it always thinks); other servers'
                    // doesn't, so their understanding soft cap still starts with the reply, as before.
                    if let thought = (delta?["reasoning_content"] as? String) ?? (delta?["reasoning"] as? String),
                       !thought.isEmpty {
                        reasoningPieces += 1
                        if glimmer { options.onThinking?(thought) }
                    }
                    if let piece = delta?["content"] as? String, !piece.isEmpty {
                        if let ch = channels {
                            ch.feed(piece)
                        } else {
                            if firstToken == 0 { firstToken = nowMillis() - t0 }
                            pieces += 1
                            onDelta(piece)
                        }
                    }
                    if (c["finish_reason"] as? String) == "length" { truncated = true }
                }
                return .proceed
            },
            onComplete: { failure in
                if let f = failure {
                    completion(.failure(VeloDiveError(f.message(server: kind, baseURL: base, model: name))))
                    return
                }
                channels?.finish()
                // Only the reply's own text counts (reasoning tokens are not command lines).
                // outputTokens >= maxTokens tells the caller the last line was cut, so that
                // is reported only when the server said it stopped at the length limit.
                var out = outputTokens > 0 ? max(0, outputTokens - reasoningTokens) : pieces
                // llama-server doesn't say how many tokens were reasoning: count the reply's pieces.
                if reasoningTokens == 0 && reasoningPieces > 0 { out = pieces }
                out = truncated ? max(out, options.maxTokens) : min(out, max(0, options.maxTokens - 1))
                completion(.success(LLMUsage(promptTokens: promptTokens, outputTokens: out,
                                             firstTokenMillis: firstToken, totalMillis: nowMillis() - t0)))
            })
        request.start()
        return request
    }

    /// Asks for one token so the server loads the model (LM Studio loads on first use).
    func warmUp() {
        warmLock.lock()
        let now = nowMillis()
        let skip = now - lastWarm < 20_000
        if !skip { lastWarm = now }
        warmLock.unlock()
        guard !skip, let url = Loopback.url(model.baseURL, "/v1/chat/completions") else { return }
        var options = ChatOptions()
        options.maxTokens = 1
        let body = OpenAIClient.chatBody(model: model, messages: [ChatMessage(role: .system, text: PlannerPrompt.system),
                                                                  ChatMessage(role: .user, text: "Reply with: done")],
                                         options: options, stream: false)
        let session = Loopback.session(requestTimeout: 120)
        let name = model.name
        let t0 = nowMillis()
        let info = model
        session.dataTask(with: Loopback.request(url, method: "POST", json: body, timeout: 120)) { data, response, error in
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if error == nil && code == 200 {
                Log.info("warmed \(name) in \(Int(nowMillis() - t0)) ms", "brain")
            } else {
                Log.info("warm-up of \(name) failed (\(error?.localizedDescription ?? "HTTP \(code)"))", "brain")
                // Its server is gone or stuck: started again now, while the person is still talking.
                let gone = (error as NSError?)?.code == NSURLErrorCannotConnectToHost
                let why = gone ? "isn't running" : data.flatMap { Loopback.serverMessage($0) } ?? ""
                DispatchQueue.main.async { _ = BrainModule.modelFailed?(info, why) }
            }
            session.finishTasksAndInvalidate()
        }.resume()
    }

    /// The VeloDive default (brain.glimmerThinking) for Muse Glimmer's level when full thinking is
    /// asked for: low, medium, high or xhigh. Not set: low.
    static let glimmerThinkingKey = "brain.glimmerThinking"
    /// Room for Muse Glimmer's light thinking, which counts toward max_tokens, on a request that
    /// asked for none (a step's 160-token reply, the done check's 90). Measured: 60-200 tokens.
    static let glimmerThinkingRoom = 1024
    private static let glimmerLevels = ["low", "medium", "high", "xhigh"]

    /// Muse Glimmer's reasoning_effort for a request. It can't stop thinking ("low" is the least;
    /// llama-server turns "none"/"off" into its default, xhigh), so a request without thinking asks
    /// for low. Measured on the M5 Pro (20 Dec), understanding a spoken request with a screenshot:
    /// low 13 s, medium 24 s, high 30 s, all three right; so full thinking is low too unless
    /// brain.glimmerThinking says otherwise. A level the request names ("low") is kept.
    static func glimmerEffort(_ options: ChatOptions) -> String {
        guard options.think else { return "low" }
        if let level = options.thinkLevel, glimmerLevels.contains(level) { return level }
        if let full = UserDefaults.standard.string(forKey: glimmerThinkingKey), glimmerLevels.contains(full) { return full }
        return "low"
    }

    static func chatBody(model: LLMModelInfo, messages: [ChatMessage], options: ChatOptions,
                         stream: Bool) -> [String: Any] {
        // Muse Glimmer takes a thinking level instead of an on/off switch (glimmerEffort).
        let glimmer = model.isMuseGlimmer
        // Thinking off. Servers that know the field (llama-server, LM Studio, vLLM, newer
        // mlx_lm) pass it to the chat template; it is sent only for models that think (or
        // llama.cpp), so a strict server never sees it for a plain model. Qwen3 also has an
        // in-prompt switch, added at the end so the prompt's cached start is unchanged.
        let thinkingOff = !glimmer && !options.think && (model.thinking || model.server == .llamaCpp)
        // Glimmer's light thinking counts toward the limit: room for it ahead of the reply
        // (not for the 1-token warm-up).
        var maxTokens = options.maxTokens
        if glimmer && !options.think && maxTokens > 1 { maxTokens += glimmerThinkingRoom }
        var messages = messages
        if thinkingOff, model.thinking, model.name.lowercased().contains("qwen3"),
           let i = messages.lastIndex(where: { $0.role == .user }) {
            messages[i].text += "\n/no_think"
        }
        var body: [String: Any] = [
            "model": model.name,
            "stream": stream,
            "temperature": options.temperature,
            "max_tokens": maxTokens,
            "messages": messages.map { m -> [String: Any] in
                guard !m.imagesJPEG.isEmpty else { return ["role": m.role.rawValue, "content": m.lead + m.text] }
                var parts: [[String: Any]] = m.lead.isEmpty ? [] : [["type": "text", "text": m.lead]]
                parts += m.imagesJPEG.map {
                    ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + $0.base64EncodedString()]]
                }
                parts.append(["type": "text", "text": m.text])
                return ["role": m.role.rawValue, "content": parts]
            },
        ]
        if stream { body["stream_options"] = ["include_usage": true] }
        if !options.stop.isEmpty { body["stop"] = options.stop }
        if glimmer {
            body["reasoning_effort"] = glimmerEffort(options)
            // The raw messages, not llama-server's split: its parser puts Glimmer's side remark
            // ("to=commentary") and the answer ("to=user") into one content string with no line
            // break between them ("Opening Safari now.open Safari", live 20 Dec: three turns
            // refused, run stopped). GlimmerChannels splits them. For this request only.
            body["reasoning_format"] = "none"
        } else if thinkingOff {
            body["chat_template_kwargs"] = ["enable_thinking": false]
        }
        return body
    }
}

/// Muse Glimmer's raw stream (reasoning_format "none"), split by who each message is for. The
/// model writes messages like `<|start|>assistant to=<who><|message|>text<|eom|>`, the first one
/// without its `<|start|>assistant` (the prompt ends with it):
///   ` to=self<|message|>…thinking…<|eom|><|start|>assistant to=user<|message|>open Safari<|eot|>`
/// "self" is its thinking (onThinking), "user" the answer (onReply); anything else ("commentary",
/// a side remark such as "Opening Safari now.", or a tool name) is held back and used as the
/// answer only when the model wrote no "user" message at all. Text that never names anyone (an
/// older template) is the answer. Not thread-safe: one request's queue only.
final class GlimmerChannels {
    private static let ends = ["<|eom|>", "<|eot|>", "<|end|>", "<|start|>"]
    private let onThinking: (String) -> Void
    private let onReply: (String) -> Void
    private var buffer = ""
    /// Who the current message is for; nil = between messages, reading a header.
    private var channel: String?
    private var sawHeader = false
    private var replied = false
    private var heldBack = ""

    init(onThinking: @escaping (String) -> Void, onReply: @escaping (String) -> Void) {
        self.onThinking = onThinking
        self.onReply = onReply
    }

    func feed(_ text: String) {
        buffer += text
        drain(final: false)
    }

    /// The stream ended: the rest goes out, and a model that only remarked gets that as its answer.
    func finish() {
        drain(final: true)
        if !replied {
            let rest = heldBack.trimmingCharacters(in: .whitespacesAndNewlines)
            if !rest.isEmpty { emit(rest, to: "user") }
        }
    }

    private func drain(final: Bool) {
        while true {
            if channel == nil {
                guard let m = buffer.range(of: "<|message|>") else {
                    if final {
                        // Never named anyone: plain text is the answer (markers dropped).
                        let plain = GlimmerChannels.strip(buffer)
                        if !sawHeader, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { emit(plain, to: "user") }
                        buffer = ""
                    }
                    return
                }
                let header = buffer[..<m.lowerBound]
                if let to = header.range(of: "to=", options: .backwards) {
                    channel = header[to.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                } else {
                    channel = "user"
                }
                sawHeader = true
                buffer = String(buffer[m.upperBound...])
                continue
            }
            // The message's text runs to the first end marker.
            var endRange: Range<String.Index>?
            for marker in GlimmerChannels.ends {
                if let r = buffer.range(of: marker), endRange == nil || r.lowerBound < endRange!.lowerBound { endRange = r }
            }
            if let e = endRange {
                emit(String(buffer[..<e.lowerBound]), to: channel!)
                // A "<|start|>" begins the next header: keep it for the header search.
                let isStart = buffer[e] == "<|start|>"
                buffer = String(buffer[(isStart ? e.lowerBound : e.upperBound)...])
                channel = nil
                continue
            }
            // No end yet: send what can't be the beginning of a marker.
            if final {
                emit(buffer, to: channel!)
                buffer = ""
                return
            }
            var cut = buffer.endIndex
            if let lt = buffer.range(of: "<", options: .backwards), !buffer[lt.lowerBound...].contains(">"),
               buffer.distance(from: lt.lowerBound, to: buffer.endIndex) < 12 {
                cut = lt.lowerBound
            }
            emit(String(buffer[..<cut]), to: channel!)
            buffer = String(buffer[cut...])
            return
        }
    }

    private func emit(_ text: String, to who: String) {
        guard !text.isEmpty else { return }
        switch who {
        case "self":
            onThinking(text)
        case "user":
            if !replied {
                // The answer's first piece: no leading blank line.
                let t = text.drop(while: { $0 == "\n" || $0 == " " })
                guard !t.isEmpty else { return }
                replied = true
                onReply(String(t))
            } else {
                onReply(text)
            }
        default:
            heldBack += text
        }
    }

    private static func strip(_ s: String) -> String {
        var out = s
        for m in ends + ["<|message|>"] { out = out.replacingOccurrences(of: m, with: "\n") }
        return out
    }
}
