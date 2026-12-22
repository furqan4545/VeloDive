// Sign in with ChatGPT, OpenAI's official flow for open-source apps to use a person's own
// ChatGPT plan (https://developers.openai.com/siwc/token-sharing-open-source/sign-in):
//
//   1. A listener on http://127.0.0.1:<port>/auth/callback (1455 first; never "localhost").
//   2. The browser opens https://auth.openai.com/api/accounts/authorize with PKCE (S256), a fresh
//      state and nonce, client_id "dynamic_agent_client" the first time (the callback then brings
//      the issued "oaiapp_…" id, kept for every later sign-in and refresh), agent_name_hint,
//      ext_agent_host_id (urn:uuid, one per Mac), the plan scopes and resource
//      https://api.openai.com/v1. No client secret.
//   3. The code is swapped for tokens at /api/accounts/oauth/token; the ID token's signature
//      (OpenAI's JWKS), issuer, audience (the issued client id), expiry and nonce are checked, and
//      the granted scopes must include chatgpt.tokens.use.direct.
//   4. Refreshes (grant_type=refresh_token) replace the access token, expiry, scopes and the
//      rotating refresh token together, one at a time across processes (CloudStore.locked).

import Foundation
import Network
import CryptoKit
import Security
import VeloDiveShared

enum ChatGPTSignIn {
    static let issuer = "https://auth.openai.com"
    static let authorizeURL = "https://auth.openai.com/api/accounts/authorize"
    static let tokenURL = "https://auth.openai.com/api/accounts/oauth/token"
    static let configURL = "https://auth.openai.com/.well-known/openid-configuration"
    static let resource = "https://api.openai.com/v1"
    static let planScope = "chatgpt.tokens.use.direct"
    static let scope = "openid profile email offline_access resource.invoke " + planScope
    /// The app's name as the person sees it on OpenAI's approval page; the same on every Mac.
    static let appName = "VeloDive"
    static let firstClientID = "dynamic_agent_client"
    static let callbackPath = "/auth/callback"
    static let ports: [UInt16] = [1455, 1456, 1457, 1458, 1459, 1460]
    /// How long the browser approval may take.
    static let waitSeconds: TimeInterval = 300

    // MARK: - Sign in

    /// Opens the browser through `open` once the listener is ready; completion once (main queue).
    /// differentAccount: register VeloDive for another ChatGPT account (forgets a retained id and
    /// doesn't offer the last account).
    static func start(differentAccount: Bool = false, open: @escaping (URL) -> Void,
                      completion: @escaping (Result<ChatGPTCredentials, Error>) -> Void) -> Cancellable {
        if differentAccount {
            CloudStore.update { f in
                f.chatGPTNewAccount = true
                f.chatGPTPendingClientID = nil
            }
        }
        let attempt = SignInAttempt(open: open, completion: completion)
        attempt.begin()
        return attempt
    }

    // MARK: - Tokens

    private static let refreshQueue = DispatchQueue(label: "velodive.chatgpt.refresh")

    /// A working access token: the saved one, or a refreshed one when it expires within a
    /// minute (or `force`, after a 401). Completion on a background queue.
    static func accessToken(force: Bool = false, completion: @escaping (Result<String, Error>) -> Void) {
        refreshQueue.async {
            completion(Result { try freshToken(force: force) })
        }
    }

    /// Runs on refreshQueue (one refresh at a time in this process; the file lock covers the others).
    private static func freshToken(force: Bool) throws -> String {
        return try CloudStore.locked {
            let file = CloudStore.read()
            guard let creds = file.chatGPT, creds.signedIn, let access = creds.accessToken,
                  let refresh = creds.refreshToken else {
                throw VeloDiveError("Sign in with ChatGPT in Settings › AI Model first.")
            }
            let expires = creds.expiresAt ?? 0
            if !force && expires - Date().timeIntervalSince1970 > 60 { return access }
            let body = form([
                "grant_type": "refresh_token",
                "client_id": creds.clientID,
                "refresh_token": refresh,
                "resource": resource,
            ])
            let (json, code) = try postForm(tokenURL, body)
            if code != 200 {
                let error = (json["error"] as? String) ?? ""
                if error == "invalid_grant" || code == 400 || code == 401 {
                    // The sign-in ended (signed out on chatgpt.com, revoked, too old): sign in again.
                    CloudStore.update { f in
                        f.chatGPT?.accessToken = nil
                        f.chatGPT?.refreshToken = nil
                        f.chatGPT?.idToken = nil
                    }
                    Log.info("chatgpt: refresh refused (\(error.isEmpty ? "HTTP \(code)" : error)), signed out", "brain")
                    throw VeloDiveError("Your ChatGPT sign-in ended. Sign in with ChatGPT again in Settings › AI Model.")
                }
                throw VeloDiveError("ChatGPT sign-in couldn't be renewed (HTTP \(code)). Try again in a moment.")
            }
            guard let newAccess = json["access_token"] as? String else {
                throw VeloDiveError("ChatGPT sign-in couldn't be renewed: the answer had no token.")
            }
            CloudStore.update { f in
                guard var c = f.chatGPT else { return }
                c.accessToken = newAccess
                if let r = json["refresh_token"] as? String { c.refreshToken = r }
                if let id = json["id_token"] as? String { c.idToken = id }
                if let s = expiresIn(json) { c.expiresAt = Date().timeIntervalSince1970 + s }
                if let scopes = scopeList(json["scope"]) { c.scopes = scopes }
                f.chatGPT = c
            }
            Log.info("chatgpt: access renewed", "brain")
            return newAccess
        }
    }

    // MARK: - Helpers

    static func form(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let pairs = fields.keys.sorted().map { k -> String in
            let v = fields[k] ?? ""
            return k.addingPercentEncoding(withAllowedCharacters: allowed)! + "="
                + v.addingPercentEncoding(withAllowedCharacters: allowed)!
        }
        return Data(pairs.joined(separator: "&").utf8)
    }

    /// A blocking form POST (only ever on a background queue). Returns the JSON object and status.
    static func postForm(_ url: String, _ body: Data, timeout: TimeInterval = 30) throws -> ([String: Any], Int) {
        var req = URLRequest(url: URL(string: url)!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, code, error) = CloudHTTP.send(req)
        if let e = error { throw VeloDiveError("Couldn't reach OpenAI: \(e.localizedDescription)") }
        let json = (data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
        return (json, code)
    }

    static func expiresIn(_ json: [String: Any]) -> Double? {
        if let n = json["expires_in"] as? NSNumber { return n.doubleValue }
        if let s = json["expires_in"] as? String { return Double(s) }
        return nil
    }

    /// "a b c" or ["a", "b"] -> ["a", "b", "c"].
    static func scopeList(_ value: Any?) -> [String]? {
        if let s = value as? String { return s.split(separator: " ").map(String.init) }
        if let a = value as? [String] { return a }
        return nil
    }

    static func randomURLSafe(_ bytes: Int) -> String {
        var data = Data(count: bytes)
        let ok = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, bytes, $0.baseAddress!) }
        if ok != errSecSuccess { data = Data((0..<bytes).map { _ in UInt8.random(in: 0...255) }) }
        return base64URL(data)
    }

    static func base64URL(_ data: Data) -> String {
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func base64URLDecode(_ s: String) -> Data? {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        return Data(base64Encoded: t)
    }

    static func challenge(_ verifier: String) -> String {
        return base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }
}

// MARK: - One sign-in attempt

/// One browser sign-in. OpenAI issues one app id ("oaiapp_…") per ChatGPT account: the first
/// sign-in registers with dynamic_agent_client; later ones reuse the account's id (with its email
/// as login_hint); picking another account in the browser sets up a new id on the next try. An
/// issued id that came back is kept even when the rest fails ("retained for this attempt").
private final class SignInAttempt: Cancellable {
    private let open: (URL) -> Void
    private var completion: ((Result<ChatGPTCredentials, Error>) -> Void)?
    private let queue = DispatchQueue(label: "velodive.chatgpt.signin")
    private var listener: NWListener?
    private var portIndex = 0
    private var port: UInt16 = 0
    private var timer: DispatchSourceTimer?
    private let state = ChatGPTSignIn.randomURLSafe(32)
    private let nonce = ChatGPTSignIn.randomURLSafe(32)
    private let verifier = ChatGPTSignIn.randomURLSafe(64)
    private var gotCallback = false
    /// The client id this attempt sent, and the account it belongs to (nil for a new registration).
    private var sentClientID = ChatGPTSignIn.firstClientID
    private var sentPending = false
    private var expectedSubject: String?
    /// Set at once by cancel() (any thread); the queue checks it before saving or answering.
    private let cancelLock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { cancelLock.lock(); defer { cancelLock.unlock() }; return cancelled }

    init(open: @escaping (URL) -> Void, completion: @escaping (Result<ChatGPTCredentials, Error>) -> Void) {
        self.open = open
        self.completion = completion
    }

    deinit {
        listener?.cancel()
        timer?.cancel()
    }

    func begin() {
        queue.async { self.listen() }
    }

    func cancel() {
        cancelLock.lock()
        let already = cancelled
        cancelled = true
        cancelLock.unlock()
        guard !already else { return }
        queue.async { self.finish(.failure(VeloDiveError("Sign-in stopped.")), deliver: false) }
    }

    private var redirectURI: String { "http://127.0.0.1:\(port)\(ChatGPTSignIn.callbackPath)" }

    /// Binds the next free port of ChatGPTSignIn.ports on 127.0.0.1 only.
    private func listen() {
        guard !isCancelled else { return }
        guard portIndex < ChatGPTSignIn.ports.count else {
            finish(.failure(VeloDiveError("Couldn't start the sign-in: ports 1455-1460 on this Mac are all in use.")))
            return
        }
        let p = ChatGPTSignIn.ports[portIndex]
        portIndex += 1
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: p)!)
        guard let l = try? NWListener(using: params) else { listen(); return }
        listener = l
        port = p
        l.stateUpdateHandler = { [weak self] st in
            guard let self = self else { return }
            switch st {
            case .ready: self.ready()
            case .failed:
                l.cancel()
                if self.listener === l && !self.gotCallback && !self.isCancelled { self.listener = nil; self.listen() }
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        l.start(queue: queue)
    }

    private func ready() {
        guard !isCancelled, completion != nil else { return }
        let saved = CloudStore.read()
        // Which app id to send: a retained one from an unfinished first sign-in, else the last
        // account's (unless the person picked another account last time), else a new registration.
        var items: [(String, String)] = []
        if let pending = saved.chatGPTPendingClientID {
            sentClientID = pending
            sentPending = true
        } else if let c = saved.chatGPT, saved.chatGPTNewAccount != true {
            sentClientID = c.clientID
            expectedSubject = c.subject
            if let hint = c.idToken { items.append(("id_token_hint", hint)) }       // skips the account picker
            else if let email = c.email { items.append(("login_hint", email)) }
        } else {
            sentClientID = ChatGPTSignIn.firstClientID
            items.append(("agent_name_hint", ChatGPTSignIn.appName))
        }
        items = [
            ("client_id", sentClientID),
            ("ext_agent_host_id", CloudStore.hostID()),
            ("response_type", "code"),
            ("redirect_uri", redirectURI),
            ("scope", ChatGPTSignIn.scope),
            ("resource", ChatGPTSignIn.resource),
            ("state", state),
            ("nonce", nonce),
            ("code_challenge", ChatGPTSignIn.challenge(verifier)),
            ("code_challenge_method", "S256"),
        ] + items
        var c = URLComponents(string: ChatGPTSignIn.authorizeURL)!
        c.queryItems = items.map { URLQueryItem(name: $0.0, value: $0.1) }
        // URLComponents leaves "+" as it is; the server would read it as a space.
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = c.url else {
            finish(.failure(VeloDiveError("Couldn't build the sign-in address.")))
            return
        }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + ChatGPTSignIn.waitSeconds)
        t.setEventHandler { [weak self] in
            guard let self = self else { return }
            // A retained id that got no answer at all may be what's stuck: the next try starts fresh.
            if !self.gotCallback { self.dropRetainedID() }
            self.finish(.failure(VeloDiveError("Sign-in timed out. Click Sign in with ChatGPT to try again.")))
        }
        t.resume()
        timer = t
        Log.info("chatgpt: waiting for approval in the browser (port \(port))", "brain")
        DispatchQueue.main.async { self.open(url) }
    }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            guard let self = self else { conn.cancel(); return }
            let text = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
            let firstLine = text.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
            let parts = firstLine.split(separator: " ")
            guard parts.count >= 2, parts[0] == "GET",
                  let comps = URLComponents(string: "http://127.0.0.1" + parts[1]),
                  comps.path == ChatGPTSignIn.callbackPath, !self.gotCallback, !self.isCancelled else {
                self.reply(conn, status: "404 Not Found", body: "Not found.")
                return
            }
            var q: [String: String] = [:]
            for item in comps.queryItems ?? [] { q[item.name] = item.value ?? "" }
            guard q["state"] == self.state else {
                // Not this attempt's answer (an old tab): ignore it, keep waiting.
                self.reply(conn, status: "400 Bad Request", body: "This sign-in link is old. Go back to VeloDive and try again.")
                return
            }
            self.gotCallback = true
            self.listener?.cancel()
            self.listener = nil
            if let error = q["error"] {
                let words = error == "access_denied" ? "You didn't allow VeloDive to use ChatGPT." : "ChatGPT sign-in failed (\(error))."
                if error != "access_denied" { self.dropRetainedID() }
                self.reply(conn, status: "200 OK", body: words + " You can close this tab.")
                self.finish(.failure(VeloDiveError(words)))
                return
            }
            guard let code = q["code"], !code.isEmpty else {
                self.reply(conn, status: "200 OK", body: "Sign-in failed: no code came back. You can close this tab.")
                self.finish(.failure(VeloDiveError("ChatGPT sign-in failed: no code came back.")))
                return
            }
            // A new registration brings its issued id: keep it now, so a failed exchange doesn't
            // register VeloDive a second time. A returning account keeps the id it sent.
            var clientID = self.sentClientID
            if self.sentClientID == ChatGPTSignIn.firstClientID {
                guard let issued = q["client_id"], !issued.isEmpty, issued != ChatGPTSignIn.firstClientID else {
                    self.reply(conn, status: "200 OK", body: "Sign-in failed: OpenAI didn't give VeloDive an app id. You can close this tab.")
                    self.finish(.failure(VeloDiveError("ChatGPT sign-in failed: OpenAI didn't give VeloDive an app id.")))
                    return
                }
                clientID = issued
                CloudStore.update { $0.chatGPTPendingClientID = issued }
            } else if let other = q["client_id"], !other.isEmpty, other != clientID {
                // Another account was picked than the one this app id belongs to (OpenAI: reject
                // the result). The next try registers VeloDive for the account picked.
                CloudStore.update { f in
                    f.chatGPTNewAccount = true
                    f.chatGPTPendingClientID = nil
                }
                let words = "You picked a different ChatGPT account. Click Sign in with ChatGPT again to set VeloDive up for that one."
                self.reply(conn, status: "200 OK", body: words + " You can close this tab.")
                self.finish(.failure(VeloDiveError(words)))
                return
            }
            // The tab says how it really ended (it stays open while the code is swapped).
            let result = self.exchange(code: code, clientID: clientID, callbackScope: q["scope"])
            switch result {
            case .success:
                self.reply(conn, status: "200 OK", body: "VeloDive is connected to ChatGPT. You can close this tab and go back to VeloDive.")
            case .failure(let e):
                self.reply(conn, status: "200 OK", body: e.localizedDescription + " You can close this tab.")
            }
            self.finish(result)
        }
    }

    private func reply(_ conn: NWConnection, status: String, body: String) {
        let escaped = body.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        let html = "<!doctype html><meta charset=utf-8><title>VeloDive</title>"
            + "<body style=\"font:16px -apple-system,sans-serif;margin:15vh auto;max-width:28em;text-align:center\">"
            + "<p>\(escaped)</p></body>"
        let bytes = Data(html.utf8)
        let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(bytes.count)\r\n"
            + "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(head.utf8) + bytes, completion: .contentProcessed { _ in conn.cancel() })
    }

    /// Code -> tokens, then the scope and ID token checks; saves on success (runs on `queue`,
    /// blocking calls are fine here).
    private func exchange(code: String, clientID: String, callbackScope: String?) -> Result<ChatGPTCredentials, Error> {
        var returnedRefresh: String?
        do {
            let body = ChatGPTSignIn.form([
                "grant_type": "authorization_code",
                "client_id": clientID,
                "code": code,
                "code_verifier": verifier,
                "redirect_uri": redirectURI,
                "resource": ChatGPTSignIn.resource,
            ])
            let (json, status) = try ChatGPTSignIn.postForm(ChatGPTSignIn.tokenURL, body)
            guard status == 200, let access = json["access_token"] as? String,
                  let refresh = json["refresh_token"] as? String, let idToken = json["id_token"] as? String else {
                let parts = (try? JSONSerialization.data(withJSONObject: json)).map(CloudHTTP.errorParts)
                let code = (parts?.code ?? "").lowercased()
                // The app id itself was refused: don't send it again (an expired code, invalid_grant,
                // or a network problem keeps it, as OpenAI asks).
                if code == "invalid_client" || code == "unauthorized_client" {
                    if sentPending { dropRetainedID() } else { CloudStore.update { $0.chatGPTNewAccount = true } }
                }
                let why = parts?.message ?? parts?.code ?? "HTTP \(status)"
                throw VeloDiveError("ChatGPT sign-in failed: \(why). Try again.")
            }
            returnedRefresh = refresh
            let scopes = ChatGPTSignIn.scopeList(json["scope"]) ?? ChatGPTSignIn.scopeList(callbackScope) ?? []
            guard scopes.contains(ChatGPTSignIn.planScope) else {
                dropRetainedID()   // so another account can be picked next time
                throw VeloDiveError("Signed in, but this ChatGPT account didn't allow its plan to be used in other apps.")
            }
            let claims = try IDToken.verify(idToken, clientID: clientID, nonce: nonce)
            let subject = claims["sub"] as? String
            if let expected = expectedSubject, let got = subject, expected != got {
                // This app id belongs to another account: set up the one picked on the next try.
                CloudStore.update { $0.chatGPTNewAccount = true }
                throw VeloDiveError("You picked a different ChatGPT account. Click Sign in with ChatGPT again to set VeloDive up for that one.")
            }
            let creds = ChatGPTCredentials(
                clientID: clientID, subject: subject, email: claims["email"] as? String,
                idToken: idToken, accessToken: access, refreshToken: refresh,
                expiresAt: ChatGPTSignIn.expiresIn(json).map { Date().timeIntervalSince1970 + $0 },
                scopes: scopes)
            let saved: Bool = CloudStore.update { f in
                guard !self.isCancelled else { return false }
                f.chatGPT = creds
                f.chatGPTPendingClientID = nil
                f.chatGPTNewAccount = nil
                return true
            }
            guard saved else { throw VeloDiveError("Sign-in stopped.") }
            Log.info("chatgpt: signed in", "brain")
            return .success(creds)
        } catch {
            // Tokens that came back but won't be kept are handed back to OpenAI.
            if let r = returnedRefresh { CloudAccounts.revoke(r, clientID: clientID) }
            return .failure(error)
        }
    }

    /// Forgets the id kept from an unfinished first sign-in, when this attempt sent it.
    private func dropRetainedID() {
        guard sentPending else { return }
        CloudStore.update { f in
            if f.chatGPTPendingClientID == self.sentClientID { f.chatGPTPendingClientID = nil }
        }
    }

    private func finish(_ result: Result<ChatGPTCredentials, Error>, deliver: Bool = true) {
        timer?.cancel()
        timer = nil
        listener?.cancel()
        listener = nil
        guard let done = completion else { return }
        completion = nil
        guard deliver, !isCancelled else { return }
        DispatchQueue.main.async { done(result) }
    }
}

// MARK: - ID token checks

enum IDToken {
    /// Checks an RS256 ID token against OpenAI's published keys, then its issuer, audience,
    /// expiry and nonce. Returns its claims. Blocking (background queues only).
    static func verify(_ token: String, clientID: String, nonce: String) throws -> [String: Any] {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3,
              let headerData = ChatGPTSignIn.base64URLDecode(parts[0]),
              let payloadData = ChatGPTSignIn.base64URLDecode(parts[1]),
              let signature = ChatGPTSignIn.base64URLDecode(parts[2]),
              let header = (try? JSONSerialization.jsonObject(with: headerData)) as? [String: Any],
              let claims = (try? JSONSerialization.jsonObject(with: payloadData)) as? [String: Any] else {
            throw VeloDiveError("ChatGPT sign-in failed: the ID token couldn't be read.")
        }
        guard (header["alg"] as? String) == "RS256" else {
            throw VeloDiveError("ChatGPT sign-in failed: unexpected ID token signature type.")
        }
        let key = try publicKey(kid: header["kid"] as? String)
        let signed = Data((parts[0] + "." + parts[1]).utf8)
        var error: Unmanaged<CFError>?
        guard SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, signed as CFData,
                                    signature as CFData, &error) else {
            throw VeloDiveError("ChatGPT sign-in failed: the ID token's signature didn't check out.")
        }
        guard (claims["iss"] as? String) == ChatGPTSignIn.issuer else {
            throw VeloDiveError("ChatGPT sign-in failed: the ID token is from the wrong issuer.")
        }
        let audience: [String] = (claims["aud"] as? [String]) ?? ((claims["aud"] as? String).map { [$0] } ?? [])
        guard audience.contains(clientID) else {
            throw VeloDiveError("ChatGPT sign-in failed: the ID token is for another app.")
        }
        let exp = (claims["exp"] as? NSNumber)?.doubleValue ?? 0
        guard exp > Date().timeIntervalSince1970 - 60 else {
            throw VeloDiveError("ChatGPT sign-in failed: the ID token had expired.")
        }
        guard (claims["nonce"] as? String) == nonce else {
            throw VeloDiveError("ChatGPT sign-in failed: the ID token doesn't match this sign-in.")
        }
        guard claims["sub"] is String else {
            throw VeloDiveError("ChatGPT sign-in failed: the ID token names no account.")
        }
        return claims
    }

    /// The RSA key `kid` from OpenAI's JWKS (its address from the OpenID configuration).
    private static func publicKey(kid: String?) throws -> SecKey {
        func getJSON(_ url: String) -> [String: Any]? {
            guard let u = URL(string: url) else { return nil }
            var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, code, _) = CloudHTTP.send(req)
            guard code == 200, let d = data else { return nil }
            return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
        }
        let jwksURL = (getJSON(ChatGPTSignIn.configURL)?["jwks_uri"] as? String)
            ?? ChatGPTSignIn.issuer + "/.well-known/jwks.json"
        guard let keys = getJSON(jwksURL)?["keys"] as? [[String: Any]] else {
            throw VeloDiveError("ChatGPT sign-in failed: couldn't get OpenAI's signing keys.")
        }
        let rsa = keys.filter { ($0["kty"] as? String) == "RSA" }
        guard let jwk = rsa.first(where: { kid != nil && ($0["kid"] as? String) == kid }) ?? (rsa.count == 1 ? rsa.first : nil),
              let n = (jwk["n"] as? String).flatMap(ChatGPTSignIn.base64URLDecode),
              let e = (jwk["e"] as? String).flatMap(ChatGPTSignIn.base64URLDecode) else {
            throw VeloDiveError("ChatGPT sign-in failed: OpenAI's signing key wasn't found.")
        }
        let der = DER.sequence(DER.integer(n) + DER.integer(e))   // PKCS#1 RSAPublicKey
        let attrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
                                    kSecAttrKeyClass as String: kSecAttrKeyClassPublic]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(der as CFData, attrs as CFDictionary, &error) else {
            throw VeloDiveError("ChatGPT sign-in failed: OpenAI's signing key couldn't be read.")
        }
        return key
    }
}

/// Just enough DER for an RSA public key.
private enum DER {
    static func length(_ n: Int) -> Data {
        if n < 0x80 { return Data([UInt8(n)]) }
        var bytes: [UInt8] = []
        var v = n
        while v > 0 { bytes.insert(UInt8(v & 0xff), at: 0); v >>= 8 }
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }
    static func integer(_ raw: Data) -> Data {
        var v = [UInt8](raw)
        while v.count > 1 && v[0] == 0 { v.removeFirst() }
        if let first = v.first, first & 0x80 != 0 { v.insert(0, at: 0) }   // stays positive
        return Data([0x02]) + length(v.count) + Data(v)
    }
    static func sequence(_ body: Data) -> Data {
        return Data([0x30]) + length(body.count) + body
    }
}
