// HTTP for online models: the system's proxy settings, no cookies or cache, and plain-words
// errors for what Claude and OpenAI answer.

import Foundation
import VeloDiveShared

enum CloudHTTP {
    static func session(requestTimeout: TimeInterval, delegate: URLSessionDelegate? = nil,
                        queue: OperationQueue? = nil) -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = requestTimeout
        c.timeoutIntervalForResource = 3600
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.waitsForConnectivity = false
        return URLSession(configuration: c, delegate: delegate, delegateQueue: queue)
    }

    private static let shared = session(requestTimeout: 30)

    /// One request, waited for (background queues only).
    static func send(_ req: URLRequest) -> (Data?, Int, Error?) {
        let done = DispatchSemaphore(value: 0)
        var result: (Data?, Int, Error?) = (nil, 0, nil)
        shared.dataTask(with: req) { data, response, error in
            result = (data, (response as? HTTPURLResponse)?.statusCode ?? 0, error)
            done.signal()
        }.resume()
        done.wait()
        return result
    }

    /// The error text in a JSON body: {"error": {"message", "code"|"type"}} or {"error": "…"}.
    static func errorParts(_ body: Data) -> (message: String?, code: String?) {
        guard let o = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            let t = String(decoding: body.prefix(300), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return (t.isEmpty ? nil : t, nil)
        }
        if let e = o["error"] as? [String: Any] {
            var message = e["message"] as? String
            // OpenRouter: "Provider returned error", the real reason in metadata.raw (maybe JSON).
            if let meta = e["metadata"] as? [String: Any], let raw = meta["raw"] as? String, !raw.isEmpty {
                var detail = raw
                if let inner = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any],
                   let ie = inner["error"] as? [String: Any], let im = ie["message"] as? String { detail = im }
                let who = (meta["provider_name"] as? String).map { " (\($0))" } ?? ""
                message = (message.map { $0 + ": " } ?? "") + detail + who
            }
            return (message, (e["code"] as? String) ?? (e["type"] as? String))
        }
        if let e = o["error"] as? String { return ((o["error_description"] as? String) ?? e, e) }
        return ((o["message"] as? String) ?? (o["detail"] as? String), o["code"] as? String)
    }
}

enum CloudErrors {
    /// What went wrong with an online model, in words that say what to do.
    static func message(_ f: StreamFailure, _ p: CloudProvider, model: String) -> String {
        let name = p.title
        switch f {
        case .cannotConnect, .connectTimeout:
            return "Couldn't reach \(name). Check the internet connection, then try again."
        case .firstByteTimeout(let t):
            return "\(name) took more than \(Int(t)) seconds to start answering. Try again in a moment."
        case .idleTimeout(let t):
            return "\(name) stopped answering for \(Int(t)) seconds. Try again."
        case .transport(let text):
            return "Couldn't talk to \(name): \(text)"
        case .server(let text):
            // "<code>: message" (the clients put the API's error code first).
            if let colon = text.range(of: ": "), text[..<colon.lowerBound].range(of: "^[a-z0-9_]+$", options: .regularExpression) != nil {
                return words(String(text[colon.upperBound...]), code: String(text[..<colon.lowerBound]), status: 0, p, model: model)
            }
            return words(text, code: nil, status: 0, p, model: model)
        case .http(let status, let body):
            let parts = CloudHTTP.errorParts(body)
            return words(parts.message ?? "HTTP \(status)", code: parts.code, status: status, p, model: model)
        }
    }

    static func words(_ text: String, code: String?, status: Int, _ p: CloudProvider, model: String) -> String {
        var c = (code ?? "").lowercased()
        var status = status
        // A mid-stream error that carries an HTTP-style number ("http_402").
        if c.hasPrefix("http_"), let n = Int(c.dropFirst(5)) { status = n; c = "" }
        let low = text.lowercased()
        switch p {
        case .chatGPT:
            if c == "subscription_sharing_usage_limit_exceeded" {
                return "You've reached your ChatGPT plan's limit for other apps for now. See ChatGPT › Settings › Usage, or switch to a local model in Settings › AI Model."
            }
            if c == "subscription_sharing_user_not_eligible" {
                return "Your ChatGPT plan can't be used in other apps. Use an OpenAI API key or a local model in Settings › AI Model."
            }
            if c == "subscription_sharing_usage_unavailable" {
                return "ChatGPT couldn't check your plan's usage just now. Try again in a minute."
            }
            if status == 401 { return "Your ChatGPT sign-in ended. Sign in with ChatGPT again in Settings › AI Model." }
        case .openAI:
            if status == 401 { return "OpenAI didn't accept the API key. Add a new one in Settings › AI Model." }
            if c == "insufficient_quota" { return "Your OpenAI account is out of credit. Add credit at platform.openai.com, or switch models in Settings › AI Model." }
        case .claude:
            if status == 401 || c == "authentication_error" { return "Claude didn't accept the API key. Add a new one in Settings › AI Model." }
            if low.contains("credit balance") { return "Your Claude Console account has no credit left. Add credit at platform.claude.com (Max, Ultra and Team plans include monthly API credits you can claim on claude.ai)." }
            if status == 529 || c == "overloaded_error" { return "Claude is busy right now. Try again in a moment." }
        case .openRouter:
            if status == 404 && low.contains("data policy") {
                return "OpenRouter's privacy settings block \(model). Allow its providers at openrouter.ai/settings/privacy, or pick another model."
            }
            if status == 404 && low.contains("no endpoints") {
                return "No OpenRouter provider can run \(model) for this request (\(PlannerPrompt.clip(text, 120))). Pick another model in Settings › AI Model."
            }
            if status == 401 { return "OpenRouter didn't accept the API key. Add a new one in Settings › AI Model." }
            if status == 402 { return "Your OpenRouter account is out of credits. Add credits at openrouter.ai/credits, or pick a free model." }
            if status == 403 { return "OpenRouter blocked this request (a moderation check or your key's limit). Try another model, or check your key at openrouter.ai/keys." }
            if status == 502 || status == 503 { return "OpenRouter couldn't reach \(model) right now. Try again, or pick another model in Settings › AI Model." }
            if status == 408 { return "\(model) took too long on OpenRouter. Try again." }
        case .deepSeek:
            if status == 401 { return "DeepSeek didn't accept the API key. Add a new one in Settings › AI Model." }
            if status == 402 { return "Your DeepSeek balance is empty. Top up at platform.deepseek.com." }
            if status == 422 || status == 400 { return "DeepSeek refused the request: \(PlannerPrompt.clip(text, 160))" }
            if status == 503 { return "DeepSeek is overloaded right now. Try again in a moment." }
        }
        if status == 429 || c.contains("rate_limit") { return "\(p.title) says too many requests right now. Wait a moment, then try again." }
        if status == 404 || (low.contains("model") && (low.contains("not found") || low.contains("does not exist"))) {
            return "\(p.title) doesn't offer \(model) to this account. Pick another model in Settings › AI Model."
        }
        if status >= 500 { return "\(p.title) had a problem (HTTP \(status)). Try again in a moment." }
        return "\(p.title) answered with an error: \(PlannerPrompt.clip(text, 200))"
    }
}

/// A call that may be made of more than one request (renew the ChatGPT sign-in, then retry).
final class CloudCall: Cancellable {
    private let lock = NSLock()
    private var current: Cancellable?
    private var cancelled = false

    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    /// Runs `start` unless cancelled; the request it returns is cancelled with the call.
    func run(_ start: () -> Cancellable) {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { return }
        current = start()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let c = current
        current = nil
        lock.unlock()
        c?.cancel()
    }

    /// The call ended on its own: let go of the last request.
    func finished() {
        lock.lock()
        current = nil
        lock.unlock()
    }
}

/// The messages in the shape both online APIs want: one system text, then turns that alternate,
/// starting with the person. A last assistant turn (a prefill, which neither API takes) becomes
/// an instruction to start the reply with that text; the echo is removed from the stream.
struct CloudTurns {
    struct Turn { var user: Bool; var text: String; var images: [Data] }
    var system: String
    var turns: [Turn]
    var prefill: String?

    init(_ messages: [ChatMessage]) {
        var system: [String] = []
        var turns: [Turn] = []
        for m in messages {
            switch m.role {
            case .system:
                system.append(m.text)
            case .user, .assistant:
                let user = m.role == .user
                if var last = turns.last, last.user == user {
                    last.text += last.text.isEmpty ? m.text : "\n\n" + m.text
                    last.images += m.imagesJPEG
                    turns[turns.count - 1] = last
                } else {
                    turns.append(Turn(user: user, text: m.text, images: m.imagesJPEG))
                }
            }
        }
        var prefill: String?
        if let last = turns.last, !last.user, turns.count > 1 {
            prefill = last.text
            turns.removeLast()
            turns[turns.count - 1].text += "\n\nStart your reply with exactly: \(last.text)"
        }
        if let first = turns.first, !first.user { turns.insert(Turn(user: true, text: "(start)", images: []), at: 0) }
        if turns.isEmpty { turns = [Turn(user: true, text: "(start)", images: [])] }
        self.system = system.joined(separator: "\n\n")
        self.turns = turns
        self.prefill = prefill
    }
}

/// Removes a prefill the model repeats at the start of its reply, so the caller (which already
/// counts the prefill as said) gets only what follows. Not thread-safe: one stream's queue.
final class PrefillEcho {
    private let prefill: String
    private var held = ""
    private var decided = false
    init(_ prefill: String?) {
        self.prefill = prefill ?? ""
        decided = self.prefill.isEmpty
    }
    func feed(_ piece: String, _ out: (String) -> Void) {
        guard !decided else { out(piece); return }
        held += piece
        if held.count >= prefill.count {
            decided = true
            out(held.hasPrefix(prefill) ? String(held.dropFirst(prefill.count)) : held)
            held = ""
        } else if !prefill.hasPrefix(held) {
            decided = true
            out(held)
            held = ""
        }
    }
    func finish(_ out: (String) -> Void) {
        if !decided && !held.isEmpty && !prefill.hasPrefix(held) { out(held) }
        decided = true
        held = ""
    }
}

/// Server-sent events as (event, data) pairs from single lines ("event: x" then "data: {…}").
final class SSELines {
    private(set) var event = ""
    /// The JSON object of a data line, with the last event name; nil for other lines.
    func feed(_ raw: String) -> (String, [String: Any])? {
        let line = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
        if line.hasPrefix("event:") {
            event = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            return nil
        }
        guard line.hasPrefix("data:") else { return nil }
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        guard payload != "[DONE]",
              let obj = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] else { return nil }
        return ((obj["type"] as? String) ?? event, obj)
    }
}
