// Where online-model credentials live: ~/Library/Application Support/VeloDive/cloud-accounts.json,
// mode 0600 (this user only), written atomically. The app and velodive-cli share it, so every read
// goes to the file and every change happens under an flock on cloud-accounts.lock (a ChatGPT
// refresh token rotates: two processes must never refresh at once). Never logged.

import Foundation
import VeloDiveShared

/// The ChatGPT sign-in (OpenAI's "Sign in with ChatGPT" for apps).
struct ChatGPTCredentials: Codable, Equatable {
    /// Issued at the first sign-in ("oaiapp_…"), reused for every later sign-in and refresh.
    var clientID: String
    /// The verified account ("sub" in the ID token) and its email.
    var subject: String?
    var email: String?
    var idToken: String?
    var accessToken: String?
    var refreshToken: String?
    /// Seconds since 1970 when the access token stops working.
    var expiresAt: Double?
    var scopes: [String]

    /// Signed in with plan usage allowed (tokens present, the plan scope granted).
    var signedIn: Bool {
        accessToken != nil && refreshToken != nil && scopes.contains(ChatGPTSignIn.planScope)
    }
}

struct CloudModelCache: Codable, Equatable {
    /// The few models shown in the menus, best first.
    var ids: [String]
    /// id -> readable name, when the server gave one.
    var names: [String: String]
    /// The ids that take pictures (nil: every model here does).
    var vision: [String]?
    /// Every model the provider offers (OpenRouter: hundreds), for the searchable picker.
    var catalog: [CatalogItem]?
    /// Models the person added from the catalog: shown in the menus too.
    var picked: [String]?

    init(ids: [String], names: [String: String], vision: [String]? = nil, catalog: [CatalogItem]? = nil, picked: [String]? = nil) {
        self.ids = ids; self.names = names; self.vision = vision; self.catalog = catalog; self.picked = picked
    }

    func sees(_ id: String) -> Bool {
        if let v = vision { return v.contains(id) }
        return true
    }
}

struct CatalogItem: Codable, Equatable {
    var id: String
    var name: String
    var vision: Bool
    /// The model's context window and longest reply, when the provider says (OpenRouter).
    var context: Int?
    var maxOutput: Int?
    /// It reasons (its thinking counts toward max_tokens).
    var reasons: Bool?
}

struct CloudAccountsFile: Codable, Equatable {
    var claudeKey: String?
    var openAIKey: String?
    var openRouterKey: String?
    var deepSeekKey: String?
    /// The ChatGPT account: its app id, who it is, and (while signed in) its tokens. Sign-out
    /// keeps the id, account and email (OpenAI: keep the account/app mapping).
    var chatGPT: ChatGPTCredentials?
    /// An app id OpenAI issued for a first sign-in that didn't finish: the next try reuses it.
    var chatGPTPendingClientID: String?
    /// The person picked another account last time: the next sign-in registers a new app id.
    var chatGPTNewAccount: Bool?
    /// "urn:uuid:…", made once per Mac and kept after sign-out (OpenAI's ext_agent_host_id).
    var hostID: String?
    /// The models each provider listed last, by CloudProvider.rawValue.
    var models: [String: CloudModelCache]

    init() { models = [:] }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        claudeKey = try c.decodeIfPresent(String.self, forKey: .claudeKey)
        openAIKey = try c.decodeIfPresent(String.self, forKey: .openAIKey)
        openRouterKey = try c.decodeIfPresent(String.self, forKey: .openRouterKey)
        deepSeekKey = try c.decodeIfPresent(String.self, forKey: .deepSeekKey)
        chatGPT = try c.decodeIfPresent(ChatGPTCredentials.self, forKey: .chatGPT)
        chatGPTPendingClientID = try c.decodeIfPresent(String.self, forKey: .chatGPTPendingClientID)
        chatGPTNewAccount = try c.decodeIfPresent(Bool.self, forKey: .chatGPTNewAccount)
        hostID = try c.decodeIfPresent(String.self, forKey: .hostID)
        models = (try? c.decodeIfPresent([String: CloudModelCache].self, forKey: .models)) ?? [:]
    }
}

enum CloudStore {
    static var fileURL: URL { Paths.appSupport.appendingPathComponent("cloud-accounts.json") }
    private static var lockURL: URL { Paths.appSupport.appendingPathComponent("cloud-accounts.lock") }
    private static let inProcess = NSRecursiveLock()

    /// The file as it is now (an empty one when missing or unreadable).
    static func read() -> CloudAccountsFile {
        return readStrict() ?? CloudAccountsFile()
    }

    /// nil when the file is there but can't be read (never overwritten silently: see update).
    private static func readStrict() -> CloudAccountsFile? {
        guard let data = try? Data(contentsOf: fileURL) else { return CloudAccountsFile() }
        return try? JSONDecoder().decode(CloudAccountsFile.self, from: data)
    }

    /// Reads, changes and writes the file under both locks (this process and the others). A file
    /// that can't be read is moved aside to cloud-accounts.json.bad first, never written over.
    @discardableResult
    static func update<T>(_ change: (inout CloudAccountsFile) throws -> T) rethrows -> T {
        return try locked {
            if readStrict() == nil {
                let bad = fileURL.appendingPathExtension("bad")
                try? FileManager.default.removeItem(at: bad)
                try? FileManager.default.moveItem(at: fileURL, to: bad)
                Log.error("cloud: the accounts file couldn't be read; kept as cloud-accounts.json.bad", "brain")
            }
            var file = read()
            let result = try change(&file)
            write(file)
            return result
        }
    }

    /// How deep this process is inside `locked` (under inProcess): the flock is taken once, at
    /// the outside. A second open() + flock in the same process would wait on itself forever.
    private static var depth = 0
    private static var lockFD: Int32 = -1

    /// Runs `body` holding the cross-process lock (an flock, released when the descriptor closes).
    /// Re-entrant within this process.
    static func locked<T>(_ body: () throws -> T) rethrows -> T {
        inProcess.lock()
        defer { inProcess.unlock() }
        if depth == 0 {
            lockFD = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
            if lockFD >= 0 { flock(lockFD, LOCK_EX) }
        }
        depth += 1
        defer {
            depth -= 1
            if depth == 0, lockFD >= 0 { flock(lockFD, LOCK_UN); close(lockFD); lockFD = -1 }
        }
        return try body()
    }

    private static func write(_ file: CloudAccountsFile) {
        guard let data = try? JSONEncoder().encode(file) else { return }
        let tmp = fileURL.deletingLastPathComponent()
            .appendingPathComponent(".cloud-accounts-\(UUID().uuidString).tmp")
        // Created 0600 before any secret is written into it.
        guard FileManager.default.createFile(atPath: tmp.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]) else {
            Log.error("cloud: couldn't save the accounts file", "brain")
            return
        }
        do {
            try data.write(to: tmp)   // in place: keeps the 0600 the file was made with
            if rename(tmp.path, fileURL.path) != 0 {
                try? FileManager.default.removeItem(at: tmp)
                Log.error("cloud: couldn't save the accounts file", "brain")
            }
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            Log.error("cloud: couldn't save the accounts file", "brain")
        }
    }

    /// The Mac's OpenAI host id, made on first use.
    static func hostID() -> String {
        return update { file -> String in
            if let id = file.hostID { return id }
            let id = "urn:uuid:" + UUID().uuidString.lowercased()
            file.hostID = id
            return id
        }
    }
}
