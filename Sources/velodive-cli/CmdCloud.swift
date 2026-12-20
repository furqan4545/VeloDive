// velodive-cli cloud: online models (Claude, OpenAI, ChatGPT plan) without the app.
//
//   cloud status                         Which are connected, as whom, and their models.
//   cloud key claude|openai|openrouter|deepseek
//                                        Paste an API key (asked for, not echoed); checks and saves it.
//   cloud signin [--new-account]         Sign in with ChatGPT in the browser (--new-account: not
//                                        the account VeloDive was last set up for).
//   cloud signout chatgpt|openai|claude  Forget the sign-in or key.
//   cloud models                         List every connected provider's models again.
//   cloud ask chatgpt|openai|claude|<model id> "<text>" [--image pic.jpg] [--think]
//                                        One streamed answer (no screen, nothing pressed).

import Foundation
import VeloDiveShared
import VeloDiveBrain

enum CloudCommand {
    static func run(_ raw: [String]) {
        let args = Args(raw, flags: ["--think", "--print-url", "--new-account"], values: ["--image", "--system"])
        let words = args.positional
        guard let sub = words.first else { CLI.usageError("cloud needs: status, key, signin, signout, models or ask") }
        let cloud = BrainModule.cloud
        switch sub {
        case "status":
            var list: [[String: Any]] = []
            for p in CloudProvider.allCases {
                let st = cloud.status(p)
                list.append(["provider": p.rawValue, "connected": st.connected, "account": st.account ?? "",
                             "models": st.models.map { $0.name }])
                if !CLI.json {
                    let who = st.account.map { " (\($0))" } ?? ""
                    CLI.out("\(p.title): \(st.connected ? "connected\(who)" : "not connected")")
                    for m in st.models { CLI.out("  \(m.id)  \(cloud.displayName(m))") }
                }
            }
            if CLI.json { CLI.emit(["providers": list]) }
            CLI.finish(0)

        case "key":
            guard words.count >= 2, let p = provider(words[1]), p != .chatGPT else {
                CLI.usageError("cloud key claude|openai|openrouter|deepseek")
            }
            var key: String
            if isatty(STDIN_FILENO) != 0 {
                // readpassphrase, not getpass: getpass cuts input at 128 characters, and OpenAI
                // project keys are longer.
                var buf = [CChar](repeating: 0, count: 4096)
                guard readpassphrase("Paste the \(p.title) API key (not shown): ", &buf, buf.count,
                                     RPP_ECHO_OFF | RPP_REQUIRE_TTY) != nil else { CLI.fail("No key.") }
                key = String(cString: buf)
                _ = memset_s(&buf, buf.count, 0, buf.count)
            } else {
                key = readLine() ?? ""
            }
            let check = cloud.addKey(key, for: p) { result in
                switch result {
                case .success(let st):
                    if CLI.json {
                        CLI.emit(["ok": true, "provider": p.rawValue, "account": st.account ?? "", "models": st.models.map { $0.name }])
                    } else {
                        CLI.out("\(p.title) key saved (\(st.account ?? "")). Models: \(st.models.map { $0.name }.joined(separator: ", "))")
                    }
                    CLI.finish(0)
                case .failure(let e):
                    CLI.fail(e.localizedDescription)
                }
            }
            key = ""
            CLI.keep.append(check)

        case "signin":
            let printOnly = args.has("--print-url")
            if !printOnly { CLI.note("Opening your browser for Sign in with ChatGPT…") }
            let call = cloud.signInChatGPT(differentAccount: args.has("--new-account"), open: { url in
                if printOnly {
                    // JSON mode keeps stdout for the one result document.
                    if CLI.json { CLI.note(url.absoluteString) } else { CLI.out(url.absoluteString) }
                    return
                }
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                p.arguments = [url.absoluteString]
                try? p.run()
            }, completion: { result in
                switch result {
                case .success(let st):
                    if CLI.json {
                        CLI.emit(["ok": true, "account": st.account ?? "", "models": st.models.map { $0.name }])
                    } else {
                        CLI.out("Signed in\(st.account.map { " as \($0)" } ?? ""). Models: \(st.models.map { $0.name }.joined(separator: ", "))")
                    }
                    CLI.finish(0)
                case .failure(let e):
                    CLI.fail(e.localizedDescription)
                }
            })
            CLI.keep.append(call)

        case "signout":
            guard words.count >= 2, let p = provider(words[1]) else { CLI.usageError("cloud signout chatgpt|openai|claude") }
            // Waits (about 10 s at most) until OpenAI was told, before this process exits.
            cloud.disconnect(p, waitForRevoke: true) { confirmed in
                if CLI.json {
                    var o: [String: Any] = ["ok": true, "provider": p.rawValue]
                    if let c = confirmed { o["revokeConfirmed"] = c }
                    CLI.emit(o)
                } else {
                    CLI.out("\(p.title) forgotten on this Mac.")
                }
                if confirmed == false {
                    CLI.note("OpenAI didn't confirm the sign-out. You can remove VeloDive in ChatGPT › Settings › Connected apps.")
                }
                CLI.finish(0)
            }

        case "models":
            cloud.refreshModels { failed in
                var list: [[String: Any]] = []
                for p in CloudProvider.allCases where cloud.status(p).connected {
                    if let why = failed[p] {
                        list.append(["provider": p.rawValue, "error": why])
                        CLI.out("\(p.title): not listed: \(why)")
                        continue
                    }
                    let names = cloud.status(p).models.map { $0.name }
                    list.append(["provider": p.rawValue, "models": names])
                    CLI.out("\(p.title): " + names.joined(separator: ", "))
                }
                if CLI.json { CLI.emit(["ok": failed.isEmpty, "providers": list]) }
                CLI.finish(failed.isEmpty ? 0 : 1)
            }

        case "ask":
            guard words.count >= 3 else { CLI.usageError("cloud ask <provider|model id> \"<text>\"") }
            let which = words[1]
            let text = words.dropFirst(2).joined(separator: " ")
            let model: LLMModelInfo
            if let p = provider(which) {
                guard let m = cloud.status(p).defaultModel else { CLI.fail("\(p.title) isn't connected (velodive-cli cloud status).", code: 2) }
                model = m
            } else if let m = cloud.models.first(where: { $0.name == which || $0.id == which }) {
                model = m
            } else if let m = cloud.addModel(which, for: .openRouter) ?? cloud.addModel(which, for: .deepSeek) {
                model = m   // any model in OpenRouter's or DeepSeek's list
            } else {
                CLI.fail("No connected model called \(which) (velodive-cli cloud status).", code: 2)
            }
            var images: [Data] = []
            if let path = args.value("--image") {
                guard let d = FileManager.default.contents(atPath: path) else { CLI.fail("Can't read \(path)", code: 2) }
                images.append(d)
            }
            var options = ChatOptions()
            options.maxTokens = 400
            options.think = args.has("--think")
            var messages: [ChatMessage] = []
            if let sys = args.value("--system") { messages.append(ChatMessage(role: .system, text: sys)) }
            messages.append(ChatMessage(role: .user, text: text, imagesJPEG: images))
            CLI.note("\(cloud.displayName(model)) (\(model.server.rawValue))…")
            let client = BrainModule.makeClient(for: model)
            var answer = ""
            let handle = client.stream(messages: messages, options: options, onDelta: { piece in
                answer += piece
                if !CLI.json { FileHandle.standardOutput.write(Data(piece.utf8)) }
            }, completion: { result in
                DispatchQueue.main.async {
                    switch result {
                    case .success(let u):
                        if CLI.json {
                            CLI.emit(["model": model.id, "answer": answer, "first_token_ms": Int(u.firstTokenMillis),
                                      "total_ms": Int(u.totalMillis), "prompt_tokens": u.promptTokens])
                        } else {
                            CLI.out("")
                            CLI.note("first text after \(Int(u.firstTokenMillis)) ms, done in \(Int(u.totalMillis)) ms, \(u.promptTokens) prompt tokens")
                        }
                        CLI.finish(0)
                    case .failure(let e):
                        CLI.fail(e.localizedDescription)
                    }
                }
            })
            CLI.keep.append(handle)
            CLI.keep.append(client)

        default:
            CLI.usageError("unknown cloud command \"\(sub)\"")
        }
    }

    static func provider(_ word: String) -> CloudProvider? {
        switch word.lowercased() {
        case "chatgpt", "chat-gpt", "plan": return .chatGPT
        case "openai", "gpt", "api": return .openAI
        case "claude", "anthropic": return .claude
        case "openrouter", "open-router", "or": return .openRouter
        case "deepseek", "deep-seek", "ds": return .deepSeek
        default: return nil
        }
    }
}
