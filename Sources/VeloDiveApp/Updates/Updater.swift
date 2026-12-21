import AppKit
import CryptoKit
import IOKit.pwr_mgt
import Security
import UserNotifications
import VeloDiveShared

// The built-in updater, ported from YummyOrange's. No third-party code: the feed is a small JSON file attached to the
// latest GitHub release (appcast.json, written by scripts/release.sh, at VDUpdateFeedURL), the download is a ZIP of the
// signed and notarized app attached to the same release, and every step is checked before anything on disk changes:
//
//   check     the feed and its detached Ed25519 signature (appcast.json.sig) over HTTPS with an ephemeral session
//             (no cookies, no cache, short timeouts, up to 5 redirects, HTTPS only: GitHub sends release files from
//             its own download host); the feed is read only once its signature checks out, and its addresses must be
//             on the feed's own site (github.com)
//   offer     a newer build only: a menu item, and once per build a notice: a notification when macOS allows one
//             (asked for the first time an update is found), else the update alert itself, at a moment the person
//             isn't busy and VeloDive isn't working on a request. The notification opens the update alert
//   download  the ZIP, capped at the length the feed gives, with progress (and Cancel) in a small window
//   verify    length, SHA-256 and an Ed25519 signature made with the release key (public half in VDUpdatePublicKey)
//   unpack    with ditto, into a temporary folder on the same volume as the installed app (the person's own temporary
//             folder on a disk that ignores ownership); nothing in it may be writable by others
//   check     the new app's Info.plist (same bundle identifier, the promised version, a higher build) and its code
//             signature: strict, same team and bundle identifier as the running app, the hardened runtime, and, when
//             the running app is signed with Developer ID, Developer ID, a stapled notarization ticket and Gatekeeper
//   ask       before the restart, when something a restart would stop is running (a model download, say)
//   replace   the installed bundle in one step (FileManager.replaceItemAt), checked again where it now is and put
//             back if that fails; if its folder can't be changed, the new app goes to Downloads (or ~/Applications,
//             or a temporary folder) and Finder shows it, with instructions
//   relaunch  a tiny /bin/sh helper waits for this process to exit and opens the new app; VeloDive quits once it isn't
//             listening, transcribing or acting on a request
//
// Settings › General › Check for Updates Automatically (on by default) turns the automatic checks off; Check for
// Updates… in the menus always works. The release check is `VeloDive --check-update-release <folder>` (debug builds,
// UpdateReleaseCheck.swift), which scripts/release.sh runs on every release it makes.

// MARK: - Versions

/// Version and build strings: one to three whole numbers joined by dots ("1.0.1", "7"), as build.sh writes them.
enum UpdateVersion {
    /// The numbers in a version string, or nil when it isn't one.
    static func components(_ text: String) -> [Int]? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard (1...9).contains(part.count), part.allSatisfy({ ("0"..."9").contains($0) }), let n = Int(part) else { return nil }
            numbers.append(n)
        }
        return numbers
    }

    /// Orders two version strings, or nil when either isn't one. Missing parts count as zero, so "1.0" equals "1.0.0".
    static func compare(_ a: String, _ b: String) -> ComparisonResult? {
        guard let x = components(a), let y = components(b) else { return nil }
        for i in 0..<3 {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l < r ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    /// True only when both are versions and `a` is the higher one.
    static func isNewer(_ a: String, than b: String) -> Bool { compare(a, b) == .orderedDescending }

    static func same(_ a: String, _ b: String) -> Bool { compare(a, b) == .orderedSame }

    /// "13.6.0" for an operating-system version.
    static func string(_ v: OperatingSystemVersion) -> String { "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)" }
}

// MARK: - Errors

enum UpdateError: LocalizedError, Equatable {
    /// Updates can't work in this copy of VeloDive (no app bundle, no key, not signed by its developer).
    case notAvailable(String)
    case badFeed(String)
    /// The feed's detached signature is missing, malformed or not made with the release key.
    case badFeedSignature
    case insecureURL(String)
    case network(String)
    /// The site couldn't be reached: its name wasn't found, nothing answered, or the connection dropped or timed out.
    /// Unlike an answer from it, this may pass: on a VPN, say, or another network.
    case unreachable(String)
    case server(Int)
    case tooLarge
    case wrongLength(expected: Int, actual: Int)
    case wrongChecksum
    case badSignature
    case badArchive(String)
    case badApp(String)
    case notNewer(String)
    case badCodeSignature(String)
    case cannotInstall(String)
    /// The new version was swapped in, failed its check there, and the old one couldn't be put back.
    case damagedInstall(String)
    /// The person chose Cancel.
    case canceled

    var errorDescription: String? {
        switch self {
        case .notAvailable(let why): return why
        case .badFeed(let what): return "VeloDive’s update information is damaged: \(what)."
        case .badFeedSignature: return "VeloDive’s update information isn’t signed with VeloDive’s update key."
        case .insecureURL(let url): return "VeloDive downloads updates only over a secure connection (HTTPS), and \(url) isn’t one."
        case .network(let message), .unreachable(let message): return message
        case .server(let code): return "The update server answered with an error (HTTP \(code))."
        case .tooLarge: return "The download is larger than the update information says."
        case .wrongLength(let expected, let actual):
            return "The download is \(actual) bytes, not the \(expected) bytes the update information says."
        case .wrongChecksum: return "The download’s checksum doesn’t match the update information."
        case .badSignature: return "The download isn’t signed with VeloDive’s update key."
        case .badArchive(let what): return "The download doesn’t hold a usable copy of VeloDive: \(what)."
        case .badApp(let what), .notNewer(let what), .badCodeSignature(let what), .cannotInstall(let what): return what
        case .damagedInstall(let what):
            return "\(what) The copy of VeloDive in its folder may be damaged: download VeloDive again from its releases page on GitHub."
        case .canceled: return "The download was canceled."
        }
    }
}

// MARK: - Feed

/// One release, as the feed describes it.
struct UpdateItem: Equatable {
    var version: String
    var build: String
    var minimumSystemVersion: String?
    /// The ZIP of the signed, notarized and stapled app (absolute, or relative to the feed).
    var url: URL
    var length: Int
    /// Lowercase hex.
    var sha256: String
    /// Ed25519 signature of the ZIP's bytes (64 bytes).
    var signature: Data
    var releaseNotesURL: URL?
    var releaseNotes: String?
    var published: Date?
}

enum UpdateCheckResult: Equatable {
    /// A higher build that runs on this Mac.
    case available(UpdateItem)
    /// The feed's build is this one or a lower one.
    case upToDate(UpdateItem)
    /// A higher build that needs a newer macOS than this Mac has.
    case needsNewerSystem(UpdateItem)
}

enum UpdateFeed {
    static let maxFeedBytes = 64 * 1024
    static let maxSignatureBytes = 1024
    static let maxArchiveBytes = 512 * 1024 * 1024
    static let maxNotesCharacters = 4000

    /// The feed's detached signature: the feed's address with “.sig” added (appcast.json.sig next to appcast.json).
    static func signatureURL(for feedURL: URL) -> URL { feedURL.appendingPathExtension("sig") }

    /// Checks the detached signature (base64 of an Ed25519 signature of the feed's exact bytes, made with the release
    /// key) before anything in the feed is read. Signed this way, the feed's release notes, links and the download's
    /// address can't be changed by whoever can change the release page but doesn't hold the key.
    static func checkSignature(of feed: Data, signatureFile: Data, keys: [Curve25519.Signing.PublicKey]) throws {
        guard signatureFile.count <= maxSignatureBytes,
              let text = String(data: signatureFile, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let signature = Data(base64Encoded: text), signature.count == 64,
              keys.contains(where: { $0.isValidSignature(signature, for: feed) }) else { throw UpdateError.badFeedSignature }
    }

    /// The same scheme, host and port: the feed's addresses must stay on the feed's own site.
    static func isSameSite(_ url: URL, as feedURL: URL) -> Bool {
        func port(_ u: URL) -> Int? { u.port ?? (u.scheme?.lowercased() == "https" ? 443 : u.scheme?.lowercased() == "http" ? 80 : nil) }
        return url.scheme?.lowercased() == feedURL.scheme?.lowercased() && url.host?.lowercased() == feedURL.host?.lowercased()
            && port(url) != nil && port(url) == port(feedURL)
    }

    /// Reads the feed. Required: version, build, url, length, sha256 and signature; optional: minimumSystemVersion,
    /// releaseNotesURL, releaseNotes and published. Unknown keys are ignored, so later feeds can add some.
    /// URLs may be relative to the feed; they must be HTTPS (plain HTTP only on this Mac, for a feed that is too) and on
    /// the feed's own site.
    static func parse(_ data: Data, feedURL: URL) throws -> UpdateItem {
        guard data.count <= maxFeedBytes else { throw UpdateError.badFeed("it is larger than 64 KB") }
        guard let object = try? JSONSerialization.jsonObject(with: data), let json = object as? [String: Any] else {
            throw UpdateError.badFeed("it isn’t a JSON object")
        }
        let loopback = UpdateTransport.isLoopback(feedURL)

        func text(_ key: String, required: Bool = true) throws -> String? {
            guard let value = json[key], !(value is NSNull) else {
                if required { throw UpdateError.badFeed("“\(key)” is missing") }
                return nil
            }
            guard let string = value as? String, !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw UpdateError.badFeed("“\(key)” isn’t text")
            }
            return string.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        /// A whole JSON number (never true or false, which JSONSerialization also hands over as NSNumber).
        func wholeNumber(_ value: Any) -> Int64? {
            guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
            let d = n.doubleValue
            guard d.isFinite, d == d.rounded(), abs(d) < 9e15 else { return nil }
            return n.int64Value
        }
        func version(_ key: String, required: Bool = true) throws -> String? {
            var value: String?
            if let number = json[key].flatMap(wholeNumber) {
                value = String(number)   // a build number written as a JSON number
            } else {
                value = try text(key, required: required)
            }
            guard let found = value else { return nil }
            guard UpdateVersion.components(found) != nil else {
                throw UpdateError.badFeed("“\(key)” isn’t a version (up to three numbers joined by dots)")
            }
            return found
        }
        func link(_ key: String, required: Bool = true) throws -> URL? {
            guard let raw = try text(key, required: required) else { return nil }
            guard let url = URL(string: raw, relativeTo: feedURL)?.absoluteURL,
                  UpdateTransport.isAllowed(url, loopbackHTTP: loopback) else {
                throw UpdateError.badFeed("“\(key)” isn’t an HTTPS address")
            }
            guard isSameSite(url, as: feedURL) else {
                throw UpdateError.badFeed("“\(key)” points away from the update site")
            }
            return url
        }

        let versionString = try version("version")!
        let build = try version("build")!
        let minimum = try version("minimumSystemVersion", required: false)
        let url = try link("url")!

        guard let lengthValue = json["length"] else { throw UpdateError.badFeed("“length” is missing") }
        guard let length = wholeNumber(lengthValue), length > 0, length <= Int64(maxArchiveBytes) else {
            throw UpdateError.badFeed("“length” isn’t a size between 1 byte and 512 MB")
        }

        let sha = try text("sha256")!.lowercased()
        guard sha.count == 64, sha.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) else {
            throw UpdateError.badFeed("“sha256” isn’t 64 hexadecimal digits")
        }

        let signatureText = try text("signature")!
        guard let signature = Data(base64Encoded: signatureText), signature.count == 64 else {
            throw UpdateError.badFeed("“signature” isn’t a base64 Ed25519 signature")
        }

        let notesURL = try link("releaseNotesURL", required: false)
        let notes = try text("releaseNotes", required: false).map { String($0.prefix(maxNotesCharacters)) }
        var published: Date?
        if let stamp = try text("published", required: false) {
            let formatter = ISO8601DateFormatter()
            guard let date = formatter.date(from: stamp) else { throw UpdateError.badFeed("“published” isn’t a date") }
            published = date
        }
        return UpdateItem(version: versionString, build: build, minimumSystemVersion: minimum, url: url, length: Int(length),
                          sha256: sha, signature: signature, releaseNotesURL: notesURL, releaseNotes: notes, published: published)
    }

    /// Whether the feed's release is one to offer. Only a higher build counts, so a lower or equal one is never offered.
    static func evaluate(_ item: UpdateItem, currentBuild: String, system: OperatingSystemVersion) -> UpdateCheckResult {
        guard UpdateVersion.isNewer(item.build, than: currentBuild) else { return .upToDate(item) }
        if let minimum = item.minimumSystemVersion, UpdateVersion.isNewer(minimum, than: UpdateVersion.string(system)) {
            return .needsNewerSystem(item)
        }
        return .available(item)
    }
}

// MARK: - Transport

/// HTTPS requests for the updater, one transfer per instance. The session is ephemeral (no cookies, cache or stored
/// credentials), timeouts are short, redirects must stay on HTTPS, and a body larger than its cap is cancelled as
/// soon as it passes the cap. Calls block the calling thread, so they run on the updater's queue (or the release check).
final class UpdateTransport: NSObject, URLSessionDataDelegate {
    static func isLoopback(_ url: URL) -> Bool {
        ["localhost", "127.0.0.1", "::1"].contains(url.host?.lowercased() ?? "")
    }

    /// HTTPS, or plain HTTP to this Mac itself when `loopbackHTTP` (a feed on localhost, for tests). Never an address
    /// with a user name or password in it.
    static func isAllowed(_ url: URL, loopbackHTTP: Bool) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else { return false }
        if scheme == "https" { return true }
        return scheme == "http" && loopbackHTTP && isLoopback(url)
    }

    /// The headers every request carries besides the User-Agent: the same for every copy, so they say nothing about
    /// this Mac (URLSession would otherwise send the person's preferred languages).
    static let fixedHeaders = ["Accept-Language": "en", "Accept": "*/*"]

    /// The wait before the second try.
    static var retryDelay: TimeInterval = 3

    /// The connection errors that say the site wasn't reached, as opposed to an answer from it.
    static let unreachableCodes: Set<URLError.Code> = [
        .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .notConnectedToInternet, .networkConnectionLost,
        .timedOut, .secureConnectionFailed, .internationalRoamingOff, .dataNotAllowed, .callIsActive]

    /// Tries `url`, and once more a moment later (a VPN reconnecting, a network changing) when it wasn't reached. Only
    /// `.unreachable` tries again: an answer from the server is the answer. When the first try took long (timeouts),
    /// there's no second.
    static func reaching<T>(_ url: URL, cancellation: TransferCancellation?, _ attempt: (URL) throws -> T) throws -> T {
        let started = Date()
        var first: UpdateError?
        for round in 0..<2 {
            if cancellation?.isCancelled == true { throw UpdateError.canceled }
            if round == 1 {
                guard Date().timeIntervalSince(started) < 10 else { break }
                Thread.sleep(forTimeInterval: retryDelay)
                if cancellation?.isCancelled == true { throw UpdateError.canceled }
            }
            do { return try attempt(url) } catch let error as UpdateError {
                guard case .unreachable = error else { throw error }
                if first == nil { first = error }
            }
        }
        throw first ?? UpdateError.network("The transfer didn’t start.")
    }

    /// The feed (or its signature), at most `maxBytes`.
    static func fetch(_ url: URL, maxBytes: Int = UpdateFeed.maxFeedBytes, userAgent: String) throws -> Data {
        try reaching(url, cancellation: nil) { address in
            let transport = UpdateTransport(loopbackHTTP: isLoopback(address), userAgent: userAgent, limit: maxBytes, file: nil)
            do {
                try transport.run(address, requestTimeout: 15, resourceTimeout: 30)
            } catch UpdateError.tooLarge {
                throw UpdateError.badFeed("it is larger than \(maxBytes / 1024) KB")
            }
            return transport.buffer
        }
    }

    /// Writes the body to `destination` (created here), which must come to exactly `length` bytes. `progress` gets
    /// the fraction done, on the transfer's own queue, about once per percent. `resourceTimeout` bounds the whole
    /// transfer (a connection that stops sending fails after 30 s either way); `cancellation` can stop it.
    static func download(_ url: URL, to destination: URL, length: Int, loopbackHTTP: Bool, userAgent: String,
                         resourceTimeout: TimeInterval = 15 * 60, cancellation: TransferCancellation? = nil,
                         progress: @escaping (Double) -> Void) throws {
        guard isAllowed(url, loopbackHTTP: loopbackHTTP) else { throw UpdateError.insecureURL(url.absoluteString) }
        guard FileManager.default.createFile(atPath: destination.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: destination) else {
            throw UpdateError.cannotInstall("VeloDive couldn’t save the download in a temporary folder.")
        }
        defer { try? handle.close() }
        try reaching(url, cancellation: cancellation) { address in
            try? handle.truncate(atOffset: 0)   // what a try that didn't get through wrote
            let transport = UpdateTransport(loopbackHTTP: loopbackHTTP, userAgent: userAgent, limit: length, file: handle)
            transport.onProgress = progress
            do {
                try transport.run(address, requestTimeout: 30, resourceTimeout: resourceTimeout, cancellation: cancellation)
            } catch {
                if cancellation?.isCancelled == true { throw UpdateError.canceled }
                throw error
            }
            if cancellation?.isCancelled == true { throw UpdateError.canceled }
            guard transport.received == length else { throw UpdateError.wrongLength(expected: length, actual: transport.received) }
        }
    }

    private let loopbackHTTP: Bool
    private let userAgent: String
    private let limit: Int
    private let file: FileHandle?
    private var onProgress: ((Double) -> Void)?
    private(set) var buffer = Data()
    private(set) var received = 0
    private var reported = -1
    private var redirects = 0
    private var failure: UpdateError?
    private var transportError: Error?
    private let done = DispatchSemaphore(value: 0)

    private init(loopbackHTTP: Bool, userAgent: String, limit: Int, file: FileHandle?) {
        self.loopbackHTTP = loopbackHTTP
        self.userAgent = userAgent
        self.limit = limit
        self.file = file
    }

    private func run(_ url: URL, requestTimeout: TimeInterval, resourceTimeout: TimeInterval,
                     cancellation: TransferCancellation? = nil) throws {
        guard Self.isAllowed(url, loopbackHTTP: loopbackHTTP) else { throw UpdateError.insecureURL(url.absoluteString) }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        config.waitsForConnectivity = false
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        // Only the app's name and version, and headers that are the same for every copy.
        var headers = Self.fixedHeaders
        headers["User-Agent"] = userAgent
        config.httpAdditionalHeaders = headers
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "velodive.updates.transfer"
        let session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
        var request = URLRequest(url: url)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let task = session.dataTask(with: request)
        if let cancellation = cancellation, !cancellation.attach(task) { task.cancel() }
        task.resume()
        if done.wait(timeout: .now() + resourceTimeout + 10) == .timedOut {
            task.cancel()
            _ = done.wait(timeout: .now() + 5)
        }
        session.finishTasksAndInvalidate()
        if let failure = failure { throw failure }
        if let transportError = transportError {
            let message = (transportError as NSError).localizedDescription
            if let code = (transportError as? URLError)?.code, Self.unreachableCodes.contains(code) {
                throw UpdateError.unreachable(message)
            }
            throw UpdateError.network(message)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        redirects += 1
        guard redirects <= 5, let next = request.url, Self.isAllowed(next, loopbackHTTP: loopbackHTTP) else {
            failure = .insecureURL(request.url?.absoluteString ?? "a redirect")
            completionHandler(nil)
            task.cancel()
            return
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard failure == nil, let http = response as? HTTPURLResponse else {
            if failure == nil { failure = .network("The update server sent an unexpected answer.") }
            completionHandler(.cancel)
            return
        }
        guard http.statusCode == 200 else {
            failure = .server(http.statusCode)
            completionHandler(.cancel)
            return
        }
        if response.expectedContentLength > Int64(limit) {
            failure = .tooLarge
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        received += data.count
        guard received <= limit else {
            failure = .tooLarge
            dataTask.cancel()
            return
        }
        if let file = file {
            if #available(macOS 10.15.4, *) {
                do { try file.write(contentsOf: data) } catch {
                    failure = .cannotInstall("VeloDive couldn’t save the download: \(error.localizedDescription)")
                    dataTask.cancel()
                    return
                }
            } else {
                file.write(data)
            }
        } else {
            buffer.append(data)
        }
        if let onProgress = onProgress, limit > 0 {
            let percent = Int(Double(received) / Double(limit) * 100)
            if percent > reported {
                reported = percent
                onProgress(Double(received) / Double(limit))
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error, failure == nil { transportError = error }
        done.signal()
    }
}

// MARK: - The download's own checks

/// Length, SHA-256 and the Ed25519 signature of the downloaded ZIP. Each check stands alone: the length and checksum
/// tie the file to the feed, the signature ties it to VeloDive's release key.
enum UpdateArchiveCheck {
    /// Most keys VDUpdatePublicKey may list: the one releases are signed with and a backup or two kept offline, so the
    /// key can be changed later without stranding the copies already installed.
    static let maxKeys = 4

    /// The public key from base64 (32 raw bytes), or nil.
    static func publicKey(base64: String?) -> Curve25519.Signing.PublicKey? {
        guard let text = base64?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              let raw = Data(base64Encoded: text), raw.count == 32 else { return nil }
        return try? Curve25519.Signing.PublicKey(rawRepresentation: raw)
    }

    /// The keys VDUpdatePublicKey lists, separated by spaces or commas. Empty when there are none, more than `maxKeys`,
    /// or any of them isn't a key, so a damaged list is never half trusted.
    static func publicKeys(base64 list: String?) -> [Curve25519.Signing.PublicKey] {
        let parts = (list ?? "").split(whereSeparator: { $0 == " " || $0 == "," || $0.isNewline || $0 == "\t" })
        guard (1...maxKeys).contains(parts.count) else { return [] }
        let keys = parts.compactMap { publicKey(base64: String($0)) }
        return keys.count == parts.count ? keys : []
    }

    static func checkLength(of file: URL, expected: Int) throws {
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue ?? -1
        guard size == expected else { throw UpdateError.wrongLength(expected: expected, actual: max(size, 0)) }
    }

    static func sha256(of file: URL) throws -> String {
        guard let handle = try? FileHandle(forReadingFrom: file) else {
            throw UpdateError.cannotInstall("VeloDive couldn’t read the download.")
        }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = handle.readData(ofLength: 1 << 20)
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func checkChecksum(of file: URL, expected: String) throws {
        guard try sha256(of: file) == expected.lowercased() else { throw UpdateError.wrongChecksum }
    }

    /// Passes when any of `keys` made the signature.
    static func checkSignature(of file: URL, signature: Data, keys: [Curve25519.Signing.PublicKey]) throws {
        guard let data = try? Data(contentsOf: file, options: .alwaysMapped),
              keys.contains(where: { $0.isValidSignature(signature, for: data) }) else { throw UpdateError.badSignature }
    }

    static func verify(_ file: URL, item: UpdateItem, keys: [Curve25519.Signing.PublicKey]) throws {
        try checkLength(of: file, expected: item.length)
        try checkChecksum(of: file, expected: item.sha256)
        try checkSignature(of: file, signature: item.signature, keys: keys)
    }
}

// MARK: - Code signatures

/// Who signed a piece of code, as its signature says (not yet validated).
struct CodeSigner: Equatable {
    var identifier: String?
    var teamID: String?
    var isAdHoc: Bool
    /// Signed with a Developer ID Application certificate (its leaf carries Apple's Developer ID marker), as every
    /// released copy is. An Apple Development copy is a developer's own build.
    var isDeveloperID = false

    static let unsigned = CodeSigner(identifier: nil, teamID: nil, isAdHoc: false)
    var isSigned: Bool { identifier != nil }

    /// This process.
    static func running() -> CodeSigner {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let own = code else { return .unsigned }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(own, [], &staticCode) == errSecSuccess, let onDisk = staticCode else { return .unsigned }
        return info(onDisk)
    }

    /// A bundle or binary on disk.
    static func of(_ url: URL) -> CodeSigner {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let onDisk = code else { return .unsigned }
        return info(onDisk)
    }

    private static func info(_ code: SecStaticCode) -> CodeSigner {
        var dictionary: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &dictionary) == errSecSuccess,
              let info = dictionary as? [String: Any] else { return .unsigned }
        let flags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        let leaf = (info[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first
        return CodeSigner(identifier: info[kSecCodeInfoIdentifier as String] as? String,
                          teamID: info[kSecCodeInfoTeamIdentifier as String] as? String,
                          isAdHoc: flags & SecCodeSignatureFlags.adhoc.rawValue != 0,
                          isDeveloperID: leaf.map { CodeSignatureCheck.has($0, extension: CodeSignatureCheck.developerIDLeaf) } ?? false)
    }
}

enum CodeSignatureCheck {
    /// Apple's marker on a Developer ID Application certificate, and on the Developer ID intermediate that issues it.
    static let developerIDLeaf = "1.2.840.113635.100.6.1.13"
    static let developerIDIntermediate = "1.2.840.113635.100.6.2.6"
    /// kSecCodeInfoStapledNotarizationTicket, by its value: the symbol is newer than macOS 10.15.0.
    static let stapledTicketKey = "stapled-ticket"

    /// What the new version's signature must satisfy, decided by how the running app is signed.
    struct Policy {
        /// The code requirement: Apple's anchor, the bundle identifier and the team (and Developer ID when asked).
        var requirement: String
        var team: String?
        var developerID: Bool
        /// The new version must be signed with the hardened runtime, as notarization requires.
        var hardenedRuntime: Bool
        /// It must carry a stapled notarization ticket, so it is known to be notarized without asking Apple.
        var stapledTicket: Bool
        /// Gatekeeper's verdict on running it, the one macOS gives a downloaded app: nil when it would run, else why
        /// not. Nil here means Gatekeeper isn't asked.
        var gatekeeper: ((URL) -> String?)?
        /// kSecCSStrictValidate. Off only for the second look at an app already checked strictly, which a synced folder
        /// (iCloud Desktop) may have stamped with Finder information in the meantime.
        var strict = true
    }

    /// The policy for updating `running`: an Apple-issued certificate of its team and its bundle identifier, with the
    /// hardened runtime. A Developer ID copy (every released copy) also asks for a Developer ID certificate, a stapled
    /// notarization ticket and Gatekeeper's approval, so a build signed with any other certificate of the team (an
    /// Apple Development one, say, which lives in a developer's keychain) is refused. A running app without a team (ad
    /// hoc or unsigned) can't tell a genuine update from another, so it updates only in the local test mode, which
    /// asks for a valid signature with the same identifier.
    static func policy(bundleID: String, running: CodeSigner, localTestMode: Bool) throws -> Policy {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")
        guard !bundleID.isEmpty, bundleID.unicodeScalars.allSatisfy(allowed.contains) else {
            throw UpdateError.badCodeSignature("VeloDive’s bundle identifier can’t be checked.")
        }
        if let team = running.teamID {
            guard team.count == 10, team.unicodeScalars.allSatisfy(CharacterSet.alphanumerics.contains) else {
                throw UpdateError.badCodeSignature("VeloDive’s own signature has an unexpected team identifier.")
            }
            let base = "anchor apple generic and identifier \"\(bundleID)\""
            let teamClause = "certificate leaf[subject.OU] = \"\(team)\""
            if running.isDeveloperID {
                return Policy(requirement: "\(base) and certificate 1[field.\(developerIDIntermediate)] exists and certificate leaf[field.\(developerIDLeaf)] exists and \(teamClause)",
                              team: team, developerID: true, hardenedRuntime: true, stapledTicket: true, gatekeeper: Gatekeeper.assess)
            }
            return Policy(requirement: "\(base) and \(teamClause)", team: team, developerID: false, hardenedRuntime: true,
                          stapledTicket: false, gatekeeper: nil)
        }
        if localTestMode {
            return Policy(requirement: "identifier \"\(bundleID)\"", team: nil, developerID: false, hardenedRuntime: false,
                          stapledTicket: false, gatekeeper: nil)
        }
        throw UpdateError.badCodeSignature("This copy of VeloDive isn’t signed by its developer, so it can’t tell a genuine update from another app. Download new versions from VeloDive’s releases page on GitHub.")
    }

    /// Every architecture, nested code, symbolic links only within the bundle, app-like bundles only, and (unless the
    /// policy says otherwise) strict. `network`: false keeps the revocation check off the network (release checks).
    static func flags(strict: Bool, network: Bool) -> SecCSFlags {
        var raw = UInt32(kSecCSCheckAllArchitectures) | UInt32(kSecCSCheckNestedCode) | UInt32(kSecCSRestrictSymlinks)
            | UInt32(kSecCSRestrictToAppLike)
        if strict { raw |= UInt32(kSecCSStrictValidate) }
        var flags = SecCSFlags(rawValue: raw)
        if !network { flags.insert(.noNetworkAccess) }
        return flags
    }

    /// Validates the new app against the policy for the running app (see `policy`).
    static func verify(app: URL, bundleID: String, running: CodeSigner, localTestMode: Bool, network: Bool = true) throws {
        try verify(app: app, policy: try policy(bundleID: bundleID, running: running, localTestMode: localTestMode), network: network)
    }

    /// Validates the new app: its whole signature against the policy's requirement, then the hardened runtime, the
    /// stapled ticket and Gatekeeper, as the policy asks.
    static func verify(app: URL, policy: Policy, network: Bool = true) throws {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(policy.requirement as CFString, [], &requirement) == errSecSuccess,
              let required = requirement else {
            throw UpdateError.badCodeSignature("VeloDive couldn’t prepare the signature check.")
        }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let onDisk = code else {
            throw UpdateError.badCodeSignature("The new version’s code signature can’t be read.")
        }
        var error: Unmanaged<CFError>?
        let status = SecStaticCodeCheckValidityWithErrors(onDisk, flags(strict: policy.strict, network: network), required, &error)
        error?.release()
        guard status == errSecSuccess else {
            if status == errSecCSUnsigned { throw UpdateError.badCodeSignature("The new version isn’t signed.") }
            if status == errSecCSReqFailed {
                let signer = CodeSigner.of(app)
                var by = signer.teamID.map { "team \($0)" } ?? (signer.isAdHoc ? "no developer (ad hoc)" : "an unknown developer")
                if signer.teamID != nil { by += signer.isDeveloperID ? " with Developer ID" : " with a certificate that isn’t Developer ID" }
                let expected = policy.team.map { policy.developerID ? "VeloDive’s developer with Developer ID (team \($0))" : "VeloDive’s developer (team \($0))" }
                    ?? "VeloDive"
                throw UpdateError.badCodeSignature("The new version is signed by \(by) as “\(signer.identifier ?? "?")”, not by \(expected).")
            }
            throw UpdateError.badCodeSignature("The new version’s code signature isn’t valid (error \(status)).")
        }
        if policy.hardenedRuntime || policy.stapledTicket {
            guard let found = details(of: onDisk) else {
                throw UpdateError.badCodeSignature("The new version’s code signature can’t be read.")
            }
            if policy.hardenedRuntime && !found.hardenedRuntime {
                throw UpdateError.badCodeSignature("The new version isn’t signed with the hardened runtime, as every VeloDive release is.")
            }
            if policy.stapledTicket && !found.stapledTicket {
                throw UpdateError.badCodeSignature("The new version isn’t notarized by Apple: it carries no notarization ticket.")
            }
        }
        if let gatekeeper = policy.gatekeeper, let why = gatekeeper(app) {
            throw UpdateError.badCodeSignature("macOS wouldn’t open the new version (\(why)).")
        }
    }

    /// Whether code on disk is signed with the hardened runtime and carries a stapled notarization ticket, as its
    /// signature says (read, not validated), or nil when it can't be read.
    static func details(of app: URL) -> (hardenedRuntime: Bool, stapledTicket: Bool)? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let onDisk = code else { return nil }
        return details(of: onDisk)
    }

    private static func details(of code: SecStaticCode) -> (hardenedRuntime: Bool, stapledTicket: Bool)? {
        var dictionary: CFDictionary?
        let what = SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSContentInformation)
        guard SecCodeCopySigningInformation(code, what, &dictionary) == errSecSuccess, let info = dictionary as? [String: Any] else { return nil }
        let flags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        return (flags & SecCodeSignatureFlags.runtime.rawValue != 0, info[stapledTicketKey] != nil)
    }

    /// Whether a certificate carries an extension (by its OID).
    static func has(_ certificate: SecCertificate, extension oid: String) -> Bool {
        (SecCertificateCopyValues(certificate, [oid] as CFArray, nil) as? [String: Any])?[oid] != nil
    }
}

/// Gatekeeper's verdict on running an app: SecAssessment with the execute operation, what `spctl --assess --type
/// execute` asks. SecAssessment.h isn't in the command-line SDK, so its functions and keys are looked up in
/// Security.framework when needed.
enum Gatekeeper {
    private typealias Create = @convention(c) (CFURL, UInt64, CFDictionary?, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFTypeRef>?
    private typealias CopyResult = @convention(c) (CFTypeRef, UInt64) -> Unmanaged<CFDictionary>?

    /// Nil when Gatekeeper would let `app` run, else why not.
    static func assess(_ app: URL) -> String? {
        guard let security = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW),
              let createSymbol = dlsym(security, "SecAssessmentCreate"), let copySymbol = dlsym(security, "SecAssessmentCopyResult"),
              let operationKey = constant(security, "kSecAssessmentContextKeyOperation"),
              let execute = constant(security, "kSecAssessmentOperationTypeExecute"),
              let verdictKey = constant(security, "kSecAssessmentAssessmentVerdict") else {
            return "Gatekeeper can’t be asked on this Mac"
        }
        let create = unsafeBitCast(createSymbol, to: Create.self)
        let copyResult = unsafeBitCast(copySymbol, to: CopyResult.self)
        var error: Unmanaged<CFError>?
        let context = [operationKey as String: execute as String] as CFDictionary
        guard let assessment = create(app as CFURL, 0, context, &error)?.takeRetainedValue() else {
            return error.map { CFErrorCopyDescription($0.takeRetainedValue()) as String } ?? "Gatekeeper rejected it"
        }
        let result = copyResult(assessment, 0)?.takeRetainedValue() as? [String: Any]
        return result?[verdictKey as String] as? Bool == true ? nil : "Gatekeeper rejected it"
    }

    private static func constant(_ handle: UnsafeMutableRawPointer, _ name: String) -> CFString? {
        dlsym(handle, name).map { $0.assumingMemoryBound(to: Unmanaged<CFString>.self).pointee.takeUnretainedValue() }
    }
}

// MARK: - Installing

enum UpdateInstaller {
    enum Outcome: Equatable {
        /// The installed bundle was replaced; this is the new one.
        case replaced(URL)
        /// It couldn't be: the new app is here instead, and `reason` says why.
        case manual(URL, reason: String)
    }

    /// Unpacks the ZIP into `folder` with ditto and returns the one app at its top.
    static func expand(_ zip: URL, into folder: URL) throws -> URL {
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let result: ProcessResult
        do {
            result = try ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/ditto"), ["-x", "-k", zip.path, folder.path])
        } catch {
            throw UpdateError.badArchive("ditto couldn’t run (\(error.localizedDescription))")
        }
        guard result.status == 0 else {
            throw UpdateError.badArchive("it couldn’t be unpacked (\(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)))")
        }
        let items = ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent != "__MACOSX" }
        guard items.count == 1, let app = items.first, app.pathExtension == "app" else {
            throw UpdateError.badArchive("it should hold one app and nothing else")
        }
        let values = try? app.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values?.isDirectory == true, values?.isSymbolicLink != true else {
            throw UpdateError.badArchive("its app isn’t a folder")
        }
        try securePermissions(of: app)
        return app
    }

    /// Code signatures don't cover file modes, so a ZIP made under a loose umask could install an app that other people
    /// using this Mac can change (its speech engine libraries, say, which VeloDive loads). Everything unpacked must
    /// belong to this user; group and other write permission and the set-user-ID, set-group-ID and sticky bits are
    /// taken off.
    static func securePermissions(of app: URL) throws {
        let fm = FileManager.default
        var paths = [app.path]
        if let walker = fm.enumerator(atPath: app.path) {
            while let relative = walker.nextObject() as? String { paths.append(app.path + "/" + relative) }
        }
        let me = getuid()
        for path in paths {
            var info = stat()
            guard lstat(path, &info) == 0 else { throw UpdateError.badArchive("part of it can’t be read") }
            guard info.st_uid == me else { throw UpdateError.badArchive("part of it belongs to another user") }
            if info.st_mode & S_IFMT == S_IFLNK { continue }   // a link's own mode means nothing; its target is checked
            let mode = info.st_mode & 0o7777
            let safe = mode & ~mode_t(0o7022)
            if safe != mode && chmod(path, safe) != 0 {
                throw UpdateError.badArchive("its permissions can’t be made safe (\(String(cString: strerror(errno))))")
            }
        }
    }

    /// Whether the volume holding `url` ignores file ownership (exFAT and other disks mounted that way): there,
    /// anything on it, a temporary folder included, can be changed by everyone using this Mac.
    static func ignoresOwnership(_ url: URL) -> Bool {
        var info = statfs()
        guard statfs(url.path, &info) == 0 else { return false }
        return info.f_flags & UInt32(MNT_IGNORE_OWNERSHIP) != 0
    }

    /// Where the download is unpacked and checked: a new temporary folder on the installed app's volume, so the swap is
    /// a rename. On a volume that ignores ownership (or when there is none), the person's own temporary folder instead,
    /// which only they can open.
    static func stagingFolder(for app: URL, ignoresOwnership: Bool) -> URL {
        let fm = FileManager.default
        let own = fm.temporaryDirectory.appendingPathComponent("VeloDive update \(UUID().uuidString)", isDirectory: true)
        guard !ignoresOwnership else { return own }
        return (try? fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)) ?? own
    }

    /// The new app's Info.plist: VeloDive's bundle identifier, the version and build the feed promised, a build higher
    /// than the installed one, and a minimum macOS this Mac meets.
    static func checkInfo(of app: URL, item: UpdateItem, bundleID: String, installedBuild: String,
                          system: OperatingSystemVersion) throws {
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any] else {
            throw UpdateError.badArchive("its app has no Info.plist")
        }
        let identifier = info["CFBundleIdentifier"] as? String ?? "?"
        guard identifier == bundleID else {
            throw UpdateError.badApp("The download is another app (\(identifier)), not VeloDive.")
        }
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        guard UpdateVersion.same(version, item.version), UpdateVersion.same(build, item.build) else {
            throw UpdateError.badApp("The download is VeloDive \(version) (build \(build)), not \(item.version) (build \(item.build)) as the update information says.")
        }
        guard UpdateVersion.isNewer(build, than: installedBuild) else {
            throw UpdateError.notNewer("The download (build \(build)) isn’t newer than the VeloDive you have (build \(installedBuild)).")
        }
        if let minimum = info["LSMinimumSystemVersion"] as? String, UpdateVersion.isNewer(minimum, than: UpdateVersion.string(system)) {
            throw UpdateError.badApp("VeloDive \(version) needs macOS \(minimum) or later.")
        }
    }

    /// Why the installed app can't be replaced where it is, or nil when it can. `ignoresOwnership` stands in for the
    /// volume's own answer (tests).
    static func blocker(for app: URL, ignoresOwnership: Bool? = nil) -> String? {
        if app.path.contains("/AppTranslocation/") {
            return "macOS is running VeloDive from a temporary, read-only copy because it hasn’t been moved to the Applications folder."
        }
        if (try? app.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true {
            return "VeloDive is running from a read-only disk, such as its disk image."
        }
        if ignoresOwnership ?? Self.ignoresOwnership(app) {
            return "VeloDive is on a disk that ignores file ownership, where anyone using this Mac could change it."
        }
        let fm = FileManager.default
        let folder = app.deletingLastPathComponent()
        guard fm.isWritableFile(atPath: folder.path), fm.isWritableFile(atPath: app.path),
              fm.isWritableFile(atPath: app.appendingPathComponent("Contents").path) else {
            return "You don’t have permission to change the folder “\(fm.displayName(atPath: folder.path))” that VeloDive is in."
        }
        return nil
    }

    /// Swaps the new bundle into the installed one's place in one step. The old one is kept beside it, hidden, as
    /// `backup` until `check` has passed on the swapped-in copy, then removed; when the check fails it is put back and
    /// the check's error thrown (`damagedInstall` if it can't be put back). The new bundle's own metadata is kept, so
    /// nothing of the old one's (a Finder flag, say) sticks to it.
    static func replace(_ installed: URL, with new: URL, check: (URL) throws -> Void = { _ in }) throws -> URL {
        let fm = FileManager.default
        let backupName = ".VeloDive update backup \(UUID().uuidString.prefix(8)).app"
        let backup = installed.deletingLastPathComponent().appendingPathComponent(backupName)
        let placed: URL
        do {
            placed = try fm.replaceItemAt(installed, withItemAt: new, backupItemName: backupName,
                                          options: [.usingNewMetadataOnly, .withoutDeletingBackupItem]) ?? installed
        } catch {
            throw SwapFailure(underlying: UpdateError.cannotInstall("VeloDive couldn’t replace itself: \(error.localizedDescription)"))
        }
        do {
            try check(placed)
        } catch {
            guard fm.fileExists(atPath: backup.path),
                  (try? fm.replaceItemAt(placed, withItemAt: backup, backupItemName: nil, options: .usingNewMetadataOnly)) != nil else {
                throw UpdateError.damagedInstall("The new version failed its check once installed (\(error.localizedDescription)), and the old one couldn’t be put back.")
            }
            throw error
        }
        try? fm.removeItem(at: backup)
        return placed
    }

    /// The swap itself failed, which leaves the installed app as it was (replaceItemAt then changes nothing).
    struct SwapFailure: Error { let underlying: UpdateError }

    /// Moves the new app into the first of `folders` that takes it, as “VeloDive 1.0.1.app” (or “VeloDive 1.0.1
    /// 2.app”, and so on). Downloads comes first; when macOS doesn't let VeloDive in there, ~/Applications or a
    /// temporary folder does, so the checked update is never thrown away for want of a place.
    static func park(_ app: URL, version: String, in folders: [URL]) throws -> URL {
        var failure: Error = UpdateError.cannotInstall("VeloDive has no folder to put the new version in.")
        for folder in folders {
            do { return try park(app, version: version, in: folder) } catch { failure = error }
        }
        throw failure
    }

    static func park(_ app: URL, version: String, in folder: URL) throws -> URL {
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var destination = folder.appendingPathComponent("VeloDive \(version).app")
        var n = 2
        while fm.fileExists(atPath: destination.path) {
            destination = folder.appendingPathComponent("VeloDive \(version) \(n).app")
            n += 1
        }
        do { try fm.moveItem(at: app, to: destination) } catch {
            throw UpdateError.cannotInstall("VeloDive couldn’t move the new version to \(fm.displayName(atPath: folder.path)): \(error.localizedDescription)")
        }
        return destination
    }
}

// MARK: - Relaunch

/// The helper that opens the new app once this process has gone: /bin/sh, detached. It waits for as long as the process
/// runs (VeloDive first lets a request it is working on finish), so a slow quit never ends with the new version unopened.
enum Relauncher {
    /// $1 is the process to wait for; then it runs $2 with $3 (/usr/bin/open and the app).
    static let script = "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; exec \"$2\" \"$3\""

    static func arguments(waitingFor pid: Int32, run tool: String, _ argument: String) -> [String] {
        ["-c", script, "velodive-relaunch", String(pid), tool, argument]
    }

    @discardableResult
    static func start(waitingFor pid: Int32, run tool: String = "/usr/bin/open", _ argument: String) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = arguments(waitingFor: pid, run: tool, argument)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }
}

// MARK: - What the person chose

/// Skip This Version, Remind Me Later, and what the automatic checks remember, in VeloDive's own defaults.
enum UpdatePreferences {
    private enum Key {
        static let skipped = "updateSkippedBuild"
        static let snoozedBuild = "updateSnoozedBuild"
        static let snoozedUntil = "updateSnoozedUntil"
        static let notified = "updateNotifiedBuild"
        static let asked = "updateAskedForAlerts"
        static let lastCheck = "updateLastCheck"
        static let lastAttempt = "updateLastAttempt"
    }
    private static var defaults: UserDefaults { Settings.shared.defaults }

    static var skippedBuild: String? {
        get { defaults.string(forKey: Key.skipped) }
        set { defaults.set(newValue, forKey: Key.skipped) }
    }
    static var snoozedBuild: String? {
        get { defaults.string(forKey: Key.snoozedBuild) }
        set { defaults.set(newValue, forKey: Key.snoozedBuild) }
    }
    static var snoozedUntil: Date? {
        get { (defaults.object(forKey: Key.snoozedUntil) as? Double).map(Date.init(timeIntervalSince1970:)) }
        set { defaults.set(newValue?.timeIntervalSince1970, forKey: Key.snoozedUntil) }
    }
    /// The build the last notice (a notification or the update alert) was about, so the same update is announced
    /// once (again after a snooze). Set when the notice is delivered, not when it is queued.
    static var notifiedBuild: String? {
        get { defaults.string(forKey: Key.notified) }
        set { defaults.set(newValue, forKey: Key.notified) }
    }
    /// Permission for notifications has been asked for (the first time an update was found).
    static var askedForAlerts: Bool {
        get { defaults.object(forKey: Key.asked) as? Bool ?? false }
        set { defaults.set(newValue, forKey: Key.asked) }
    }
    /// The last check that got an answer from the update server (an update or none).
    static var lastCheck: Date? {
        get { (defaults.object(forKey: Key.lastCheck) as? Double).map(Date.init(timeIntervalSince1970:)) }
        set { defaults.set(newValue?.timeIntervalSince1970, forKey: Key.lastCheck) }
    }
    /// The last check started, answered or not (offline, say), so a failed one is tried again soon, not in an hour.
    static var lastAttempt: Date? {
        get { (defaults.object(forKey: Key.lastAttempt) as? Double).map(Date.init(timeIntervalSince1970:)) }
        set { defaults.set(newValue?.timeIntervalSince1970, forKey: Key.lastAttempt) }
    }
}

enum UpdatePolicy {
    static let launchDelay: TimeInterval = 10
    static let interval: TimeInterval = 3600
    /// How often the timer looks whether a check is due (an hourly timer would drift while the Mac sleeps).
    static let tick: TimeInterval = 15 * 60
    /// After a check that failed (no network, say), the next one is tried this much later.
    static let retry: TimeInterval = 15 * 60
    /// On wake, a check waits for the network a little, and only if the last one is an hour old or more.
    static let wakeDelay: TimeInterval = 30
    static let wakeGap: TimeInterval = 3600
    static let snooze: TimeInterval = 24 * 3600

    /// True when there was no answered check yet, the last one is `every` old, or the clock was set back past it, and
    /// no check was started in the last `retry` (15 minutes).
    static func isDue(lastCheck: Date?, lastAttempt: Date? = nil, now: Date, every: TimeInterval) -> Bool {
        if let attempt = lastAttempt, attempt <= now, now.timeIntervalSince(attempt) < retry { return false }
        guard let checked = lastCheck else { return true }
        return now.timeIntervalSince(checked) >= every || checked > now
    }

    /// Notification permission for update notices: the notice itself, nothing more (no sound, no badge). Not
    /// provisional: a provisional notice goes quietly to Notification Center, where an update could go unseen for weeks.
    static let notificationOptions: UNAuthorizationOptions = [.alert]
    /// The permission prompt gets this long for an answer before the update alert says it instead.
    static let permissionWait: TimeInterval = 60
    /// A notice waiting for a moment the person isn't busy looks again this much later.
    static let noticeRetry: TimeInterval = 30
    /// Nothing appears by itself this soon after VeloDive starts (HIG Alerts: not when an app starts).
    static let noticeLaunchGrace: TimeInterval = 120
    /// …nor within this long of the last key press, click or pointer move.
    static let noticeIdle: TimeInterval = 2
    /// A waiting update alert also holds back while something is being watched or shown (a video, a presentation, a
    /// call or a full-screen app), but for no longer than this: someone who keeps the display awake all day, or
    /// works in full screen, still hears about the update.
    static let noticePatience: TimeInterval = 4 * 3600

    /// How an update an automatic check found reaches the person: a notification when macOS lets VeloDive post one
    /// (with a banner, or quietly in Notification Center when the person chose the alert style None); the first time,
    /// the question whether it may; otherwise (notifications off, or no answer to the question) the update alert.
    static func notice(for permission: UpdateNotificationPermission, askedForAlerts: Bool) -> UpdateNoticeKind {
        switch permission {
        case .banners, .quiet: return .notification
        case .notAsked, .provisional: return askedForAlerts ? .inApp : .ask
        case .off: return .inApp
        }
    }

    static func isSkipped(_ item: UpdateItem) -> Bool {
        UpdatePreferences.skippedBuild.map { UpdateVersion.same($0, item.build) } ?? false
    }

    static func isSnoozed(_ item: UpdateItem, now: Date) -> Bool {
        guard let build = UpdatePreferences.snoozedBuild, UpdateVersion.same(build, item.build),
              let until = UpdatePreferences.snoozedUntil else { return false }
        return now < until
    }

    /// An automatic check announces an update once: not a skipped one, not while it is snoozed, not twice.
    /// (`notifiedBuild` is cleared by Remind Me Later, so a snoozed update is announced again once the snooze ends.)
    static func shouldNotify(_ item: UpdateItem, now: Date) -> Bool {
        !isSkipped(item) && !isSnoozed(item, now: now)
            && !(UpdatePreferences.notifiedBuild.map { UpdateVersion.same($0, item.build) } ?? false)
    }

    /// The menu offers every known update except a skipped one.
    static func showsMenuItem(_ item: UpdateItem) -> Bool { !isSkipped(item) }
}

// MARK: - Notifications

/// What macOS lets update notifications do, read from the notification settings each time.
enum UpdateNotificationPermission: Equatable {
    /// Never asked.
    case notAsked
    /// A provisional grant: quiet, in Notification Center, without the person having chosen it.
    case provisional
    /// Allowed, with the alert style None chosen in System Settings: delivered quietly, as the person asked.
    case quiet
    /// Banners (or alerts).
    case banners
    /// Turned off in System Settings, or declined.
    case off
}

/// How an update found by an automatic check reaches the person (UpdatePolicy.notice).
enum UpdateNoticeKind: Equatable {
    /// A notification: a banner, or quietly in Notification Center when that is what the person chose.
    case notification
    /// Ask for permission first, then decide again with the answer.
    case ask
    /// The update alert, at a moment the person isn't busy.
    case inApp
}

/// Whether the update alert would interrupt something if it appeared by itself now.
enum UpdateMoment {
    /// A mouse button is down (a drag), a modal window or a sheet is up (another alert, a confirmation), or the person
    /// typed, clicked or moved the pointer in the last 2 seconds.
    static func isBusy() -> Bool {
        if NSEvent.pressedMouseButtons != 0 { return true }
        if NSApp.modalWindow != nil || NSApp.windows.contains(where: { $0.isVisible && $0.attachedSheet != nil }) { return true }
        // kCGAnyInputEventType: keys, clicks and pointer moves, in this login session.
        let anyInput = CGEventType(rawValue: ~0)!
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput) < UpdatePolicy.noticeIdle
    }

    /// Something is being watched or shown, with no input for a while: an app keeps the display awake (video players,
    /// Keynote presenting and calls do), or the app in front fills a screen (a full-screen video or app). An alert
    /// then would cover it and take the keyboard (a presenter's clicker, say). Asked only once `isBusy` says no:
    /// it asks powerd and the window server, a millisecond or two, every 30 s while an alert waits.
    static func isPresenting() -> Bool {
        if keepsDisplayAwake(assertionStatus()) { return true }
        guard let front = NSWorkspace.shared.frontmostApplication, front != NSRunningApplication.current,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return false }
        return fillsScreen(windows, pid: front.processIdentifier, screens: screenFrames())
    }

    /// The system's power assertions, by type, with how many processes hold each (as `pmset -g assertions` lists them).
    static func assertionStatus() -> [String: Any] {
        var status: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsStatus(&status) == kIOReturnSuccess, let dictionary = status?.takeRetainedValue() else { return [:] }
        return dictionary as? [String: Any] ?? [:]
    }

    /// Some process keeps the display from sleeping (kIOPMAssertionTypePreventUserIdleDisplaySleep, or its old name).
    static func keepsDisplayAwake(_ status: [String: Any]) -> Bool {
        ["PreventUserIdleDisplaySleep", "NoDisplaySleepAssertion"].contains { (status[$0] as? NSNumber)?.intValue ?? 0 > 0 }
    }

    /// The screens' frames in the window server's coordinates (top-left origin on the main screen), like window bounds.
    static func screenFrames() -> [CGRect] {
        guard let main = NSScreen.screens.first?.frame else { return [] }
        return NSScreen.screens.map { CGRect(x: $0.frame.minX, y: main.maxY - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height) }
    }

    /// One of `pid`'s ordinary (layer 0) windows on screen covers a whole screen, to within a point.
    static func fillsScreen(_ windows: [[String: Any]], pid: pid_t, screens: [CGRect]) -> Bool {
        windows.contains { window in
            guard (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let raw = window[kCGWindowBounds as String], CFGetTypeID(raw as CFTypeRef) == CFDictionaryGetTypeID(),
                  let bounds = CGRect(dictionaryRepresentation: raw as! CFDictionary) else { return false }
            return screens.contains { screen in
                abs(bounds.minX - screen.minX) <= 1 && abs(bounds.minY - screen.minY) <= 1
                    && abs(bounds.width - screen.width) <= 1 && abs(bounds.height - screen.height) <= 1
            }
        }
    }
}

enum UpdateNotificationAction: String {
    /// A click on the notification: the update alert, with the release notes (never an install without it).
    case show
    case skip = "com.velodive.mac.update.skip"
    case later = "com.velodive.mac.update.later"
}

/// The notification center as the updater uses it. Completions may come on any thread.
protocol UpdateNotifying: AnyObject {
    func requestPermission(_ options: UNAuthorizationOptions, _ done: @escaping (Bool) -> Void)
    func permission(_ done: @escaping (UpdateNotificationPermission) -> Void)
    func post(_ item: UpdateItem)
    func withdraw()
}

/// UNUserNotificationCenter. Only in the app (the center needs a bundle).
final class SystemUpdateNotifier: NSObject, UpdateNotifying, UNUserNotificationCenterDelegate {
    static let category = "com.velodive.mac.update"
    static let identifier = "com.velodive.mac.update.available"
    weak var updater: Updater?

    private var center: UNUserNotificationCenter { .current() }

    func install() {
        center.delegate = self
        let later: UNNotificationAction
        let skip: UNNotificationAction
        if #available(macOS 12.0, *) {
            later = UNNotificationAction(identifier: UpdateNotificationAction.later.rawValue, title: "Remind Me Later", options: [],
                                         icon: UNNotificationActionIcon(systemImageName: "clock"))
            skip = UNNotificationAction(identifier: UpdateNotificationAction.skip.rawValue, title: "Skip This Version", options: [],
                                        icon: UNNotificationActionIcon(systemImageName: "forward.end"))
        } else {
            later = UNNotificationAction(identifier: UpdateNotificationAction.later.rawValue, title: "Remind Me Later", options: [])
            skip = UNNotificationAction(identifier: UpdateNotificationAction.skip.rawValue, title: "Skip This Version", options: [])
        }
        center.setNotificationCategories([UNNotificationCategory(identifier: Self.category, actions: [later, skip],
                                                                 intentIdentifiers: [], hiddenPreviewsBodyPlaceholder: "Update available",
                                                                 options: [])])
    }

    func requestPermission(_ options: UNAuthorizationOptions, _ done: @escaping (Bool) -> Void) {
        center.requestAuthorization(options: options) { granted, _ in done(granted) }
    }

    func permission(_ done: @escaping (UpdateNotificationPermission) -> Void) {
        center.getNotificationSettings { done(Self.permission(status: $0.authorizationStatus, alertStyle: $0.alertStyle)) }
    }

    static func permission(status: UNAuthorizationStatus, alertStyle: UNAlertStyle) -> UpdateNotificationPermission {
        switch status {
        case .notDetermined: return .notAsked
        case .denied: return .off
        case .authorized: return alertStyle == .none ? .quiet : .banners
        default: return .provisional   // provisional, and anything later macOS adds
        }
    }

    /// No title, so macOS shows the app's name there (HIG Notifications: avoid your app's name in the content).
    /// "Available", not "ready to install": nothing is downloaded until the person chooses Install Update.
    func post(_ item: UpdateItem) {
        let content = UNMutableNotificationContent()
        content.body = "Version \(item.version) is available."
        content.categoryIdentifier = Self.category
        content.userInfo = ["build": item.build]
        if #available(macOS 12.0, *) { content.interruptionLevel = .active }
        center.add(UNNotificationRequest(identifier: Self.identifier, content: content, trigger: nil))
    }

    func withdraw() {
        center.removeDeliveredNotifications(withIdentifiers: [Self.identifier])
        center.removePendingNotificationRequests(withIdentifiers: [Self.identifier])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        if #available(macOS 11.0, *) {
            completionHandler([.banner, .list])
        } else {
            completionHandler([.alert])
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let build = response.notification.request.content.userInfo["build"] as? String
        let action: UpdateNotificationAction?
        switch response.actionIdentifier {
        case UNNotificationDefaultActionIdentifier: action = .show
        case UpdateNotificationAction.skip.rawValue: action = .skip
        case UpdateNotificationAction.later.rawValue: action = .later
        default: action = nil   // dismissed
        }
        if let chosen = action, let build = build {
            // From the run loop, not the main queue: responding may show an alert (MainThread.async explains why).
            MainThread.async { [weak self] in self?.updater?.respond(to: chosen, build: build) }
        }
        completionHandler()
    }
}

// MARK: - The updater's windows

enum UpdateChoice { case install, later, skip }

/// What the updater shows: alerts, the progress window, Finder and the relaunch helper.
protocol UpdateUI: AnyObject {
    /// The update alert: Install Update, Remind Me Later or Skip This Version. `unprompted`: it appears by itself
    /// (an automatic check found the update and no notification could say so), not after the person asked.
    func offer(_ item: UpdateItem, current: String, unprompted: Bool) -> UpdateChoice
    func tell(_ title: String, _ message: String)
    /// The site couldn't be reached: Try Again (true) or Cancel.
    func retry(_ title: String, _ message: String) -> Bool
    /// Progress in the progress window: a fraction, or nil for a bar that only shows it's working; `detail` under the
    /// bar; `onCancel` adds a Cancel button.
    func progress(_ title: String, _ fraction: Double?, detail: String?, onCancel: (() -> Void)?)
    /// Ends the progress, showing `text` for a moment when there is one.
    func endProgress(_ text: String?)
    func reveal(_ url: URL)
    /// Before the restart: `unsaved` describes what a restart would stop. True to go ahead.
    func confirmRestart(_ unsaved: [String], version: String) -> Bool
    /// Opens `app` once this process has exited, then quits once `busy` says no. False when the helper that opens it
    /// couldn't start, and VeloDive keeps running.
    func relaunch(_ app: URL, waitWhile busy: @escaping () -> Bool) -> Bool
}

final class SystemUpdateUI: UpdateUI {
    func offer(_ item: UpdateItem, current: String, unprompted: Bool) -> UpdateChoice {
        let alert = Self.offerAlert(item, current: current, unprompted: unprompted)
        let previous = unprompted ? NSWorkspace.shared.frontmostApplication : nil
        NSApp.activate(ignoringOtherApps: true)
        let choice: UpdateChoice
        switch alert.runModal() {
        case .alertFirstButtonReturn: choice = .install
        case .alertThirdButtonReturn: choice = .skip
        default: choice = .later
        }
        // It came up by itself over another app: after Remind Me Later or Skip, that app gets the keyboard back.
        if choice != .install, let app = previous, app != NSRunningApplication.current { app.activate(options: []) }
        return choice
    }

    /// The update alert. Esc is Remind Me Later. Return is Install Update, except when the alert appears by itself:
    /// then no button is the default, so a Return meant for another app never installs and restarts anything (HIG
    /// Alerts: to have people read an alert, "avoid making any button the default button").
    static func offerAlert(_ item: UpdateItem, current: String, unprompted: Bool) -> NSAlert {
        let alert = NSAlert()
        // The version in the title, the one fact that matters (HIG Alerts: "complete and specific").
        alert.messageText = "VeloDive \(item.version) is available."
        alert.informativeText = "You have \(current). VeloDive restarts after the update is installed."
        let install = alert.addButton(withTitle: "Install Update")
        if unprompted { install.keyEquivalent = "" }
        alert.addButton(withTitle: "Remind Me Later").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Skip This Version")
        alert.accessoryView = notesView(item)
        return alert
    }

    /// The release notes (if the feed has any) in a small scrolling text view, with a link to the full notes.
    static func notesView(_ item: UpdateItem) -> NSView? {
        let text = NSMutableAttributedString()
        let body: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                                                   .foregroundColor: NSColor.labelColor]
        if let notes = item.releaseNotes { text.append(NSAttributedString(string: notes, attributes: body)) }
        if let url = item.releaseNotesURL {
            if text.length > 0 { text.append(NSAttributedString(string: "\n\n", attributes: body)) }
            var link = body
            link[.link] = url
            text.append(NSAttributedString(string: "Read the release notes", attributes: link))
        }
        guard text.length > 0 else { return nil }
        let width: CGFloat = 300
        let textView = NSTextView(frame: CGRect(x: 0, y: 0, width: width, height: 10))
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = CGSize(width: 0, height: 2)
        textView.textStorage?.setAttributedString(text)
        textView.isVerticallyResizable = true
        textView.textContainer?.widthTracksTextView = true
        var used: CGFloat = 40
        if let container = textView.textContainer, let layout = textView.layoutManager {
            layout.ensureLayout(for: container)
            used = layout.usedRect(for: container).height
        }
        let height = min(max(used + 6, 20), 140)
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: width, height: height))
        scroll.hasVerticalScroller = used + 6 > 140
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.documentView = textView
        textView.frame = CGRect(x: 0, y: 0, width: width, height: max(used + 6, height))
        textView.setAccessibilityLabel("Release notes")
        return scroll
    }

    func tell(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    func retry(_ title: String, _ message: String) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        return Self.retryAlert(title, message).runModal() == .alertFirstButtonReturn
    }

    /// Try Again on the trailing side, the default (the person asked for this); Cancel before it, also Esc.
    static func retryAlert(_ title: String, _ message: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "Try Again")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        return alert
    }

    func progress(_ title: String, _ fraction: Double?, detail: String?, onCancel: (() -> Void)?) {
        UpdateProgressWindow.shared.show(title, fraction: fraction, detail: detail, onCancel: onCancel)
    }

    func endProgress(_ text: String?) { UpdateProgressWindow.shared.finish(text) }

    func reveal(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }

    func confirmRestart(_ unsaved: [String], version: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Restart VeloDive to install version \(version)?"
        let them = unsaved.count == 1 ? "it" : "them"
        alert.informativeText = "\(unsaved.joined(separator: " ")) Restarting now stops \(them). To let \(them) finish, choose Not Now, then choose Update to VeloDive \(version)… in the menu later."
        alert.addButton(withTitle: "Not Now")
        let restart = alert.addButton(withTitle: "Restart and Install")
        if #available(macOS 11.0, *) { restart.hasDestructiveAction = true }
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn
    }

    func relaunch(_ app: URL, waitWhile busy: @escaping () -> Bool) -> Bool {
        do {
            try Relauncher.start(waitingFor: ProcessInfo.processInfo.processIdentifier, app.path)
        } catch {
            return false
        }
        // A moment for “Restarting VeloDive…” to show, then quit; the helper opens the new app once this has gone.
        quitWhenIdle(after: 0.6, busy)
        return true
    }

    /// Quits once VeloDive isn't listening, transcribing or acting on a request, so a restart never cuts one off.
    private func quitWhenIdle(after delay: TimeInterval, _ busy: @escaping () -> Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [self] in
            if busy() { quitWhenIdle(after: 0.5, busy) } else { NSApp.terminate(nil) }
        }
    }
}

// MARK: - The updater

final class Updater {
    static let didChange = Notification.Name("VeloDiveUpdaterDidChange")
    /// What the Try Again alerts say when the site couldn't be reached.
    static let checkConnection = "Check your internet connection or VPN."
    static let shared = Updater(environment: .app())

    /// What the updater works on. The app's comes from its bundle; the release check makes its own.
    struct Environment {
        var feedURL: URL?
        /// The release keys this copy trusts (VDUpdatePublicKey): for the feed's signature and the download's.
        var publicKeys: [Curve25519.Signing.PublicKey]
        /// The installed bundle the update replaces.
        var appURL: URL
        var bundleID: String
        var version: String
        var build: String
        var signer: CodeSigner
        /// Lets an ad-hoc or unsigned app update from a feed on this Mac (see CodeSignatureCheck).
        var localTestMode = false
        /// Revocation checks of the new app's certificate may use the network.
        var networkForCodeChecks = true
        /// Where the new app goes when the installed one can't be replaced, tried in order.
        var fallbackFolders: [URL]
        var system: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
        /// Why updates can't work in this copy, or nil when it can.
        var unavailableReason: String?

        var userAgent: String { "VeloDive/\(version)" }

        /// This app: Info.plist's VDUpdateFeedURL and VDUpdatePublicKey (set by scripts/build.sh), its version and
        /// build, and its own code signature.
        static func app(bundle: Bundle = .main, environment env: [String: String] = ProcessInfo.processInfo.environment) -> Environment {
            let info = bundle.infoDictionary ?? [:]
            let feed = (info["VDUpdateFeedURL"] as? String).flatMap(URL.init(string:))
            let keys = UpdateArchiveCheck.publicKeys(base64: info["VDUpdatePublicKey"] as? String)
            let signer = CodeSigner.running()
            let fm = FileManager.default
            // Downloads first (where people look); ~/Applications when macOS keeps VeloDive out of Downloads; last, a
            // temporary folder, which is always there.
            var fallbacks = [fm.urls(for: .downloadsDirectory, in: .userDomainMask).first].compactMap { $0 }
            let userApplications = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Applications", isDirectory: true)
            if fm.isWritableFile(atPath: userApplications.path) { fallbacks.append(userApplications) }
            fallbacks.append(fm.temporaryDirectory.appendingPathComponent("VeloDive Update", isDirectory: true))
            var result = Environment(feedURL: feed, publicKeys: keys, appURL: bundle.bundleURL,
                                     bundleID: bundle.bundleIdentifier ?? "", version: info["CFBundleShortVersionString"] as? String ?? "?",
                                     build: info["CFBundleVersion"] as? String ?? "0", signer: signer, fallbackFolders: fallbacks)
            var debug = false
            #if DEBUG
            debug = true
            #endif
            let loopbackFeed = feed.map(UpdateTransport.isLoopback) ?? false
            result.localTestMode = signer.teamID == nil && loopbackFeed && (debug || env["VD_UPDATE_LOCAL_TEST"] == "1")
            let elsewhere = "Download new versions from VeloDive’s releases page on GitHub."
            if bundle.bundleURL.pathExtension != "app" || bundle.bundleIdentifier == nil {
                result.unavailableReason = "Updates are available when VeloDive runs as an app."
            } else if let address = feed, !UpdateTransport.isAllowed(address, loopbackHTTP: true) {
                result.unavailableReason = "This copy of VeloDive has an update address that isn’t secure (\(address.absoluteString))."
            } else if feed == nil {
                result.unavailableReason = "This copy of VeloDive has no update address. \(elsewhere)"
            } else if keys.isEmpty {
                result.unavailableReason = "This copy of VeloDive was built without an update key, so it can’t check for updates. \(elsewhere)"
            } else if signer.teamID == nil && !result.localTestMode {
                result.unavailableReason = "This copy of VeloDive isn’t signed by its developer, so it can’t tell a genuine update from another app. \(elsewhere)"
            }
            return result
        }
    }

    enum Phase: Equatable { case idle, checking(manual: Bool), downloading, installing }

    /// A downloaded, verified and unpacked update, waiting to replace the installed app.
    struct Prepared {
        let folder: URL
        let app: URL
    }

    /// An update an automatic check found that hasn't reached the person yet: waiting for a moment to ask for
    /// notification permission (`ask`), or to show the update alert (`alert`), not before `due`.
    struct PendingNotice: Equatable {
        enum Stage: Equatable { case ask, alert }
        var item: UpdateItem
        var stage: Stage
        var due: Date
    }

    var environment: Environment
    var ui: UpdateUI = SystemUpdateUI()
    var notifier: UpdateNotifying?
    var now: () -> Date = Date.init
    /// VeloDive is listening, transcribing or acting on a request (the controller sets it): the update alert doesn't
    /// appear by itself then, and a restart waits for it to end.
    var isWorking: () -> Bool = { false }
    /// What a restart would stop, one sentence each (a model download, say); the controller sets it. Empty: nothing.
    var unsavedWork: () -> [String] = { [] }
    /// Whether the update alert would interrupt something now (UpdateMoment, and VeloDive's own work).
    lazy var isBusy: () -> Bool = { [unowned self] in UpdateMoment.isBusy() || self.isWorking() }
    /// Whether something is being watched or shown (UpdateMoment.isPresenting), which holds a waiting notice back for
    /// up to `UpdatePolicy.noticePatience`.
    var isPresenting: () -> Bool = UpdateMoment.isPresenting
    /// The update alert or the restart question is up. Nothing else of the updater's starts meanwhile: their modal
    /// run loop still fires the 15-minute timer, the wake check and notification clicks, and a check started under
    /// the alert made its Install Update do nothing (`install` needs the updater idle), a second alert stacked on it.
    private(set) var isAsking = false
    /// When this run of VeloDive started, for the launch grace (start() sets it again).
    var launchedAt = Date()
    private(set) var pendingNotice: PendingNotice?
    /// Fires the pending notice's next step. In the default run-loop mode only, so it never fires while a menu is
    /// open or a modal window runs.
    private var noticeTimer: Timer?
    /// The newest higher build the last check found (nil when up to date).
    var latest: UpdateItem? { didSet { if latest != oldValue { changed() } } }
    private(set) var phase: Phase = .idle { didSet { if phase != oldValue { changed() } } }
    private let queue = DispatchQueue(label: "velodive.updates", qos: .utility)
    private var timer: Timer?
    private var launchCheck: DispatchWorkItem?
    private var settingsObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var scheduledAutomatic: Bool?

    init(environment: Environment) {
        self.environment = environment
    }

    var isAvailable: Bool { environment.unavailableReason == nil }

    /// The automatic checks' timer is running.
    var isScheduled: Bool { timer != nil }

    /// The update the menu offers: the latest, unless it was skipped.
    var menuUpdate: UpdateItem? { latest.flatMap { UpdatePolicy.showsMenuItem($0) ? $0 : nil } }

    /// Check for Updates Automatically (Settings › General).
    private var automatic: Bool { Settings.shared.checkForUpdatesAutomatically }

    private func changed() {
        let post = { NotificationCenter.default.post(name: Updater.didChange, object: self) }
        if Thread.isMainThread { post() } else { DispatchQueue.main.async(execute: post) }
    }

    // MARK: Scheduling (app only)

    /// From the app's start: notifications, the 10-second launch check, the timer and the wake check.
    func start() {
        launchedAt = now()
        guard isAvailable else {
            Log.info("updates are off: \(environment.unavailableReason ?? "")", "updates")
            return
        }
        Log.info("updates: VeloDive \(environment.version) (build \(environment.build)), feed \(environment.feedURL?.absoluteString ?? "")", "updates")
        if notifier == nil, Bundle.main.bundleIdentifier != nil {
            let system = SystemUpdateNotifier()
            system.updater = self
            system.install()
            notifier = system
        }
        if settingsObserver == nil {
            settingsObserver = NotificationCenter.default.addObserver(forName: Settings.changed, object: nil, queue: .main) { [weak self] n in
                guard (n.userInfo?["key"] as? String) == Settings.Key.checkForUpdatesAutomatically else { return }
                self?.reschedule(launch: false)
                self?.changed()
            }
        }
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil,
                                                                             queue: .main) { [weak self] _ in self?.didWake() }
        }
        reschedule(launch: true)
    }

    /// Starts or stops the automatic checks to follow Settings › General › Check for Updates Automatically.
    func reschedule(launch: Bool) {
        let on = automatic
        guard launch || on != scheduledAutomatic else { return }
        scheduledAutomatic = on
        timer?.invalidate()
        timer = nil
        launchCheck?.cancel()
        launchCheck = nil
        // Turned off: a notice an automatic check left waiting doesn't appear by itself afterwards either.
        guard on else { dropNotice(); return }
        let first = DispatchWorkItem { [weak self] in
            guard let self = self, self.automatic else { return }
            self.check(manual: false)
        }
        launchCheck = first
        // At launch, after 10 s; turned on later, at once if a check is due.
        if launch {
            DispatchQueue.main.asyncAfter(deadline: .now() + UpdatePolicy.launchDelay, execute: first)
        } else if isDue(every: UpdatePolicy.interval) {
            DispatchQueue.main.async(execute: first)
        }
        let repeating = Timer(timeInterval: UpdatePolicy.tick, repeats: true) { [weak self] _ in self?.tick() }
        repeating.tolerance = 60
        RunLoop.main.add(repeating, forMode: .common)
        timer = repeating
    }

    /// An answered check is `every` old (or there was none), and no check started in the last 15 minutes.
    private func isDue(every: TimeInterval) -> Bool {
        UpdatePolicy.isDue(lastCheck: UpdatePreferences.lastCheck, lastAttempt: UpdatePreferences.lastAttempt, now: now(), every: every)
    }

    /// The timer's look whether a check is due (in the common modes, so also while a menu is open: two preference
    /// reads, about a microsecond).
    func tick() {
        guard automatic, isDue(every: UpdatePolicy.interval) else { return }
        check(manual: false)
    }

    private func didWake() {
        guard automatic, isDue(every: UpdatePolicy.wakeGap) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + UpdatePolicy.wakeDelay) { [weak self] in
            guard let self = self, self.automatic else { return }
            self.check(manual: false)
        }
    }

    // MARK: The steps (blocking; run on the updater's queue or in the release check)

    /// Reads the feed, once its detached signature shows it was made with the release key, and says whether it offers
    /// a higher build.
    func fetch() throws -> UpdateCheckResult {
        if let reason = environment.unavailableReason { throw UpdateError.notAvailable(reason) }
        guard let feedURL = environment.feedURL else { throw UpdateError.notAvailable("No update address.") }
        guard !environment.publicKeys.isEmpty else { throw UpdateError.notAvailable("No update key.") }
        let data = try UpdateTransport.fetch(feedURL, userAgent: environment.userAgent)
        let signature = try UpdateTransport.fetch(UpdateFeed.signatureURL(for: feedURL), maxBytes: UpdateFeed.maxSignatureBytes,
                                                  userAgent: environment.userAgent)
        try UpdateFeed.checkSignature(of: data, signatureFile: signature, keys: environment.publicKeys)
        let item = try UpdateFeed.parse(data, feedURL: feedURL)
        return UpdateFeed.evaluate(item, currentBuild: environment.build, system: environment.system)
    }

    /// The code-signature policy for a new version, from how this copy is signed.
    func signaturePolicy() throws -> CodeSignatureCheck.Policy {
        try CodeSignatureCheck.policy(bundleID: environment.bundleID, running: environment.signer, localTestMode: environment.localTestMode)
    }

    /// Downloads the update next to the installed app (a temporary folder on its volume), verifies the ZIP, unpacks
    /// it and checks the new app. Nothing installed changes here.
    func prepare(_ item: UpdateItem, cancellation: TransferCancellation? = nil,
                 progress: @escaping (Double) -> Void = { _ in }) throws -> Prepared {
        if let reason = environment.unavailableReason { throw UpdateError.notAvailable(reason) }
        guard !environment.publicKeys.isEmpty else { throw UpdateError.notAvailable("No update key.") }
        guard UpdateFeed.evaluate(item, currentBuild: environment.build, system: environment.system) == .available(item) else {
            throw UpdateError.notNewer("VeloDive \(item.version) (build \(item.build)) isn’t newer than the version you have, or needs a newer macOS.")
        }
        let policy = try signaturePolicy()
        let fm = FileManager.default
        let folder = UpdateInstaller.stagingFolder(for: environment.appURL, ignoresOwnership: UpdateInstaller.ignoresOwnership(environment.appURL))
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let zip = folder.appendingPathComponent("VeloDive-\(item.version)-\(item.build).zip")
            let loopback = environment.feedURL.map(UpdateTransport.isLoopback) ?? false
            try UpdateTransport.download(item.url, to: zip, length: item.length, loopbackHTTP: loopback,
                                         userAgent: environment.userAgent, cancellation: cancellation, progress: progress)
            if cancellation?.isCancelled == true { throw UpdateError.canceled }
            try UpdateArchiveCheck.verify(zip, item: item, keys: environment.publicKeys)
            let app = try UpdateInstaller.expand(zip, into: folder.appendingPathComponent("expanded", isDirectory: true))
            try? fm.removeItem(at: zip)
            try UpdateInstaller.checkInfo(of: app, item: item, bundleID: environment.bundleID,
                                          installedBuild: environment.build, system: environment.system)
            try CodeSignatureCheck.verify(app: app, policy: policy, network: environment.networkForCodeChecks)
            return Prepared(folder: folder, app: app)
        } catch {
            try? fm.removeItem(at: folder)
            throw error
        }
    }

    /// Puts the prepared app in place of the installed one, checks it again there (its Info.plist and its code
    /// signature, so nothing swapped in after the first check gets opened) and puts the old one back if that fails;
    /// when the installed app's folder can't be changed, the new app goes to a fallback folder for the person to move.
    func place(_ prepared: Prepared, _ item: UpdateItem) throws -> UpdateInstaller.Outcome {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: prepared.folder) }
        let environment = self.environment
        func parkIt(_ reason: String) throws -> UpdateInstaller.Outcome {
            .manual(try UpdateInstaller.park(prepared.app, version: item.version, in: environment.fallbackFolders), reason: reason)
        }
        if let reason = UpdateInstaller.blocker(for: environment.appURL) { return try parkIt(reason) }
        var policy = try signaturePolicy()
        // The second look: the same signature, not strict (a synced folder may stamp the bundle with Finder
        // information as soon as it lands), and without asking Gatekeeper again.
        policy.strict = false
        policy.gatekeeper = nil
        do {
            let installed = try UpdateInstaller.replace(environment.appURL, with: prepared.app) { placed in
                try UpdateInstaller.checkInfo(of: placed, item: item, bundleID: environment.bundleID,
                                              installedBuild: environment.build, system: environment.system)
                try CodeSignatureCheck.verify(app: placed, policy: policy, network: environment.networkForCodeChecks)
            }
            return .replaced(installed)
        } catch let failure as UpdateInstaller.SwapFailure {
            // The swap failed as a whole (replaceItemAt leaves the original alone then): hand the new app over instead.
            guard fm.fileExists(atPath: prepared.app.path) else { throw failure.underlying }
            return try parkIt(failure.underlying.localizedDescription)
        }
    }

    // MARK: The flow (main thread)

    /// A check: by hand (Check for Updates…), it always ends in an alert; automatic ones only announce an update.
    /// Results come back through MainThread.async rather than the main queue: they may run an alert, which must not
    /// hold up the main queue (see MainThread), and they stay in order with the progress.
    func check(manual: Bool) {
        // The update alert (or the restart question) is up: it is the answer, and a check now would keep its Install
        // Update from starting. The timer looks again in 15 minutes.
        guard !isAsking else { return }
        if case .checking(let wasManual) = phase {
            if manual && !wasManual {   // an automatic check is running: report its result
                phase = .checking(manual: true)
                showCheckingProgress()
            }
            return
        }
        guard phase == .idle else { return }
        if let reason = environment.unavailableReason {
            if manual { ui.tell("VeloDive can’t check for updates.", reason) }
            return
        }
        phase = .checking(manual: manual)
        UpdatePreferences.lastAttempt = now()
        if manual { showCheckingProgress() }
        queue.async {
            let result = Result { try self.fetch() }
            MainThread.async { self.finishCheck(result) }
        }
    }

    /// "Checking for Updates…", with Cancel: the check then goes on as an automatic one, which says nothing unless it
    /// finds an update (and then only through the menu and the usual notice).
    private func showCheckingProgress() {
        ui.progress("Checking for Updates…", nil, detail: nil) { [weak self] in
            guard let self = self, self.phase == .checking(manual: true) else { return }
            self.phase = .checking(manual: false)
            self.ui.endProgress(nil)
        }
    }

    private func finishCheck(_ result: Result<UpdateCheckResult, Error>) {
        let manual = phase == .checking(manual: true)
        phase = .idle
        if manual { ui.endProgress(nil) }
        // Only an answer counts as a check: after a failure the timer tries again in 15 minutes, not an hour.
        if case .success = result { UpdatePreferences.lastCheck = now() }
        switch result {
        case .success(.available(let item)):
            Log.info("update available: VeloDive \(item.version) (build \(item.build))", "updates")
            latest = item
            if manual { offer(item) } else { announce(item) }
        case .success(.upToDate):
            latest = nil
            dropNotice()
            if manual {
                ui.tell("You’re up to date.", "VeloDive \(environment.version) is the newest version.")
            }
        case .success(.needsNewerSystem(let item)):
            latest = nil
            dropNotice()
            if manual {
                ui.tell("VeloDive \(item.version) needs macOS \(item.minimumSystemVersion ?? "") or later.",
                        "This Mac has macOS \(UpdateVersion.string(environment.system)), so VeloDive \(environment.version) stays as it is.")
            }
        case .failure(let error):
            Log.error("update check failed: \(error.localizedDescription)", "updates")
            guard manual else { break }
            if case .unreachable? = error as? UpdateError {
                if asking({ ui.retry("VeloDive couldn’t check for updates.", Self.checkConnection) }) { check(manual: true) }
            } else {
                ui.tell("VeloDive couldn’t check for updates.", error.localizedDescription)
            }
        }
        changed()   // the last check's time, for Settings
    }

    /// An automatic check found an update: the person hears about it once, through a notification when macOS lets
    /// VeloDive post one (a banner, or quietly in Notification Center if that's what they chose), otherwise through
    /// the update alert (see UpdatePolicy.notice). Never twice for one build, never for a skipped one or during a
    /// snooze. The menu item shows it meanwhile, and after.
    func announce(_ item: UpdateItem) {
        guard UpdatePolicy.shouldNotify(item, now: now()) else { return }
        if let pending = pendingNotice, UpdateVersion.same(pending.item.build, item.build) { return }
        guard let notifier = notifier else { queueNotice(item, .alert, due: now()); return }
        notifier.permission { permission in MainThread.async { self.deliver(item, permission) } }
    }

    /// The notice for `item`, once the permission is known (and again once the permission question is answered).
    /// The notice is recorded as delivered (`notifiedBuild`) only when the banner is posted or the alert shows, so
    /// one that never made it (VeloDive quit first) comes at the next launch.
    func deliver(_ item: UpdateItem, _ permission: UpdateNotificationPermission) {
        guard isNews(item) else { return }
        switch UpdatePolicy.notice(for: permission, askedForAlerts: UpdatePreferences.askedForAlerts) {
        case .notification:
            dropNotice()
            UpdatePreferences.notifiedBuild = item.build
            notifier?.post(item)
        case .ask:
            queueNotice(item, .ask, due: now())
        case .inApp:
            queueNotice(item, .alert, due: now())
        }
    }

    /// The pending notice's next step, from its timer. It waits while it is too soon after launch, before its `due`
    /// time, while the person is busy, VeloDive is working or the updater is, or (for up to 4 hours) while something
    /// is being watched or shown, looking again 30 s later; then asks for permission (the alert follows if no answer
    /// comes within a minute) or shows the update alert.
    func deliverPendingNotice() {
        noticeTimer?.invalidate()
        noticeTimer = nil
        guard let pending = pendingNotice else { return }
        guard isNews(pending.item) else { pendingNotice = nil; return }
        let current = now()
        let wait = max(pending.due.timeIntervalSince(current),
                       launchedAt.addingTimeInterval(UpdatePolicy.noticeLaunchGrace).timeIntervalSince(current))
        if wait > 0 { scheduleNotice(after: wait); return }
        guard phase == .idle, !isAsking, !isBusy() else { scheduleNotice(after: UpdatePolicy.noticeRetry); return }
        if current.timeIntervalSince(pending.due) < UpdatePolicy.noticePatience, isPresenting() {
            scheduleNotice(after: UpdatePolicy.noticeRetry)
            return
        }
        let item = pending.item
        switch pending.stage {
        case .ask:
            guard let notifier = notifier else { queueNotice(item, .alert, due: current); return }
            UpdatePreferences.askedForAlerts = true
            queueNotice(item, .alert, due: current.addingTimeInterval(UpdatePolicy.permissionWait))
            // A late answer changes nothing once the alert has shown: by then the build is notified, snoozed or
            // skipped, and `deliver` drops it.
            notifier.requestPermission(UpdatePolicy.notificationOptions) { _ in
                notifier.permission { permission in MainThread.async { self.deliver(item, permission) } }
            }
        case .alert:
            offer(item, unprompted: true)   // records it as notified
        }
    }

    /// Still worth a notice: the newest update known, not skipped, snoozed or announced, not being installed, and
    /// automatic checks still on (turned off meanwhile, nothing appears by itself).
    private func isNews(_ item: UpdateItem) -> Bool {
        guard automatic, let known = latest, UpdateVersion.same(known.build, item.build),
              UpdatePolicy.shouldNotify(item, now: now()) else { return false }
        return phase != .downloading && phase != .installing
    }

    private func queueNotice(_ item: UpdateItem, _ stage: PendingNotice.Stage, due: Date) {
        pendingNotice = PendingNotice(item: item, stage: stage, due: due)
        scheduleNotice(after: max(0, due.timeIntervalSince(now())))
    }

    private func scheduleNotice(after seconds: TimeInterval) {
        noticeTimer?.invalidate()
        let next = Timer(timeInterval: seconds, repeats: false) { [weak self] _ in self?.deliverPendingNotice() }
        RunLoop.main.add(next, forMode: .default)
        noticeTimer = next
    }

    /// The person has seen the update (or it went away): no notice is still to come.
    private func dropNotice() {
        pendingNotice = nil
        noticeTimer?.invalidate()
        noticeTimer = nil
    }

    /// The menu's “Update to VeloDive 1.0.1…”: the alert, then what was chosen.
    func offerLatest() {
        guard phase == .idle else { return }
        guard let item = latest else { check(manual: true); return }
        offer(item)
    }

    /// The update alert, then what was chosen. Seeing it is the notice for that build, asked for or not: a notice still
    /// waiting for it is dropped and the build counts as announced, so its alert never comes a second time by itself.
    /// Not while the alert or the restart question is already up (a notification clicked meanwhile).
    private func offer(_ item: UpdateItem, unprompted: Bool = false) {
        guard !isAsking else { return }
        if let pending = pendingNotice, UpdateVersion.same(pending.item.build, item.build) { dropNotice() }
        UpdatePreferences.notifiedBuild = item.build
        let choice = asking { ui.offer(item, current: environment.version, unprompted: unprompted) }
        switch choice {
        case .install: install(item)
        case .later: remindLater(item.build)
        case .skip: skip(item.build)
        }
    }

    /// Runs one of the updater's alerts, with `isAsking` set meanwhile.
    private func asking<T>(_ body: () -> T) -> T {
        isAsking = true
        defer { isAsking = false }
        return body()
    }

    /// The notice waiting for `build`, if that is the build it's for, is dropped (one for a newer build stays).
    private func dropNotice(for build: String) {
        if let pending = pendingNotice, UpdateVersion.same(pending.item.build, build) { dropNotice() }
    }

    func skip(_ build: String) {
        UpdatePreferences.skippedBuild = build
        dropNotice(for: build)
        notifier?.withdraw()
        changed()
    }

    func remindLater(_ build: String) {
        UpdatePreferences.snoozedBuild = build
        UpdatePreferences.snoozedUntil = now().addingTimeInterval(UpdatePolicy.snooze)
        UpdatePreferences.notifiedBuild = nil   // announce it again once the snooze is over
        dropNotice(for: build)
        notifier?.withdraw()
        changed()
    }

    /// A notification was clicked, or one of its actions chosen.
    func respond(to action: UpdateNotificationAction, build: String) {
        switch action {
        case .show:
            // While a check runs (the timer's, say), it becomes one that shows its result: the alert, if it finds this.
            if case .checking = phase { check(manual: true); return }
            guard phase == .idle else { return }   // already downloading or installing
            if let item = latest, UpdateVersion.same(item.build, build) { offer(item) } else { check(manual: true) }
        case .skip: skip(build)
        case .later: remindLater(build)
        }
    }

    /// Asks before a restart would stop something under way (a model download, say). True to go ahead.
    private func mayRestart(for item: UpdateItem) -> Bool {
        let unsaved = unsavedWork()
        return unsaved.isEmpty || asking { ui.confirmRestart(unsaved, version: item.version) }
    }

    /// Downloads, verifies and installs the update, then restarts VeloDive. When something a restart would stop is
    /// running it asks first, before the download and again before the swap (one may have started meanwhile).
    func install(_ item: UpdateItem) {
        guard phase == .idle else { return }
        if let reason = environment.unavailableReason {
            ui.tell("VeloDive can’t install updates.", reason)
            return
        }
        guard mayRestart(for: item) else { return }
        phase = .downloading
        dropNotice()
        notifier?.withdraw()
        let cancellation = TransferCancellation()
        let title = "Downloading VeloDive \(item.version)…"
        let cancel: () -> Void = { cancellation.cancel() }
        ui.progress(title, 0, detail: Self.sizeLine(0, of: item.length), onCancel: cancel)
        queue.async {
            let prepared: Prepared
            do {
                prepared = try self.prepare(item, cancellation: cancellation) { fraction in
                    MainThread.async {
                        guard self.phase == .downloading, !cancellation.isCancelled else { return }
                        self.ui.progress(title, fraction, detail: Self.sizeLine(fraction, of: item.length), onCancel: cancel)
                    }
                }
            } catch {
                MainThread.async { self.finishInstall(.failure(error), item) }
                return
            }
            MainThread.async {
                guard !cancellation.isCancelled, self.mayRestart(for: item) else {
                    try? FileManager.default.removeItem(at: prepared.folder)
                    self.phase = .idle
                    self.ui.endProgress(nil)
                    return
                }
                self.phase = .installing
                self.ui.progress("Installing VeloDive \(item.version)…", nil, detail: nil, onCancel: nil)
                self.queue.async {
                    let outcome = Result { try self.place(prepared, item) }
                    MainThread.async { self.finishInstall(outcome, item) }
                }
            }
        }
    }

    /// "12.3 MB of 48.1 MB".
    static func sizeLine(_ fraction: Double, of length: Int) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        let done = Int64((max(0, min(1, fraction)) * Double(length)).rounded())
        return "\(f.string(fromByteCount: done)) of \(f.string(fromByteCount: Int64(length)))"
    }

    private func finishInstall(_ result: Result<UpdateInstaller.Outcome, Error>, _ item: UpdateItem) {
        switch result {
        case .success(.replaced(let app)):
            Log.info("updated to VeloDive \(item.version) (build \(item.build)); restarting", "updates")
            latest = nil
            ui.endProgress("Restarting VeloDive…")
            // The phase stays .installing, so the menu stays dimmed until VeloDive quits.
            guard ui.relaunch(app, waitWhile: isWorking) else {
                // The new version is in place but this process keeps running: checks now compare with what's installed.
                phase = .idle
                environment.version = item.version
                environment.build = item.build
                ui.tell("VeloDive was updated, but couldn’t restart itself.", "Quit VeloDive and open it again to use version \(item.version).")
                return
            }
        case .success(.manual(let app, let reason)):
            phase = .idle
            ui.endProgress(nil)
            ui.reveal(app)
            ui.tell("VeloDive can’t replace itself.",
                    "\(reason) The new version is in \(FileManager.default.displayName(atPath: app.deletingLastPathComponent().path)), shown in Finder. Quit VeloDive, then drag the new version into the Applications folder, choosing Replace if asked.")
        case .failure(let error):
            phase = .idle
            ui.endProgress(nil)
            if case .canceled? = error as? UpdateError {
                Log.info("update download canceled", "updates")
                return
            }
            Log.error("update failed: \(error.localizedDescription)", "updates")
            if case .unreachable? = error as? UpdateError {
                if asking({ ui.retry("VeloDive couldn’t download the update.", Self.checkConnection) }) { install(item) }
            } else if let updateError = error as? UpdateError, case .damagedInstall = updateError {
                ui.tell("VeloDive couldn’t install the update.", error.localizedDescription)
            } else {
                ui.tell("VeloDive couldn’t install the update.", "\(error.localizedDescription) The version you have is unchanged.")
            }
        }
    }

    /// One line for Settings › General › Updates, under "VeloDive 1.0.0": what the updater is doing, the update it
    /// found, or when it last checked.
    func statusLine(now date: Date = Date()) -> String {
        if let reason = environment.unavailableReason { return reason }
        switch phase {
        case .checking: return "Checking for updates…"
        case .downloading: return "Downloading the update…"
        case .installing: return "Installing the update…"
        case .idle: break
        }
        if let update = menuUpdate { return "VeloDive \(update.version) is available." }
        guard let last = UpdatePreferences.lastCheck else { return "Not checked yet." }
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        f.doesRelativeDateFormatting = true
        return "Up to date. Last checked \(f.string(from: last).lowercasedFirstWordIfRelative)."
    }

    /// Everything `statusLine` and the Updates rows depend on, for Settings' rebuild check.
    var signature: String {
        "\(phase)#\(menuUpdate?.build ?? "")#\(UpdatePreferences.lastCheck?.timeIntervalSince1970 ?? 0)#\(isAvailable)"
    }
}

private extension String {
    /// "Today at 10:42" reads "today at 10:42" inside a sentence; "Dec 21, 2026 at 10:42" stays as it is.
    var lowercasedFirstWordIfRelative: String {
        for word in ["Today", "Yesterday"] where hasPrefix(word) { return word.lowercased() + dropFirst(word.count) }
        return self
    }
}

// MARK: - Menu

/// “Update to VeloDive 1.0.1…” at the top of the menu-bar menu (hidden while there is none), and “Check for Updates…”
/// above Settings…. StatusMenuController adds them, and refreshes them whenever the updater changes, but never moves a
/// row while the menu is open (nor as it opens), so its rows never move under the pointer. The menu-bar menu sets
/// its items' enabled state itself (autoenablesItems is off); the app menu asks UpdateMenuTarget.
enum UpdateMenu {
    static let checkTitle = "Check for Updates…"
    static let updateTag = 4801, separatorTag = 4802, checkTag = 4803

    static func title(for item: UpdateItem) -> String { "Update to VeloDive \(item.version)…" }

    /// The update item and the separator under it, hidden until `refresh` finds an update.
    static func topItems() -> [NSMenuItem] {
        let item = NSMenuItem(title: "Update to VeloDive…", action: #selector(UpdateMenuTarget.installUpdate), keyEquivalent: "")
        item.target = UpdateMenuTarget.shared
        item.tag = updateTag
        item.isHidden = true
        item.explanation = "Shows what’s new, then installs the new version and restarts VeloDive."
        let separator = NSMenuItem.separator()
        separator.tag = separatorTag
        separator.isHidden = true
        return [item, separator]
    }

    static func checkItem() -> NSMenuItem {
        let item = NSMenuItem(title: checkTitle, action: #selector(UpdateMenuTarget.checkForUpdates), keyEquivalent: "")
        item.target = UpdateMenuTarget.shared
        item.tag = checkTag
        item.explanation = "Looks for a new version of VeloDive now."
        return item
    }

    /// Menus open now (StatusMenuController's menuWillOpen and menuDidClose say so).
    private static let openMenus = NSHashTable<NSMenu>.weakObjects()

    static func isOpen(_ menu: NSMenu) -> Bool { openMenus.contains(menu) }

    static func willOpen(_ menu: NSMenu) { openMenus.add(menu) }

    /// The menu closed: the update row catches up with what the updater found while it was open.
    static func didClose(_ menu: NSMenu, updater: Updater = UpdateMenuTarget.shared.updater) {
        openMenus.remove(menu)
        refresh(menu, updater: updater)
    }

    /// The updater changed: the update row follows, unless the menu is open. A row that appears (or goes) at the top
    /// of an open menu moves every row under the pointer, and the highlight lands a row off; it waits for `didClose`.
    /// Dimming never moves anything, so that follows at once.
    static func follow(_ menu: NSMenu, updater: Updater = UpdateMenuTarget.shared.updater) {
        if isOpen(menu) { setEnabled(menu, updater: updater) } else { refresh(menu, updater: updater) }
    }

    /// Shows the update item with its version, or hides it.
    static func refresh(_ menu: NSMenu, updater: Updater = UpdateMenuTarget.shared.updater) {
        let update = updater.menuUpdate
        if let item = menu.item(withTag: updateTag) {
            item.isHidden = update == nil
            if let found = update { item.title = title(for: found) }
        }
        menu.item(withTag: separatorTag)?.isHidden = update == nil
        setEnabled(menu, updater: updater)
    }

    /// Both are dimmed while a check, download or install is under way.
    private static func setEnabled(_ menu: NSMenu, updater: Updater) {
        let idle = updater.phase == .idle
        menu.item(withTag: updateTag)?.isEnabled = idle
        menu.item(withTag: checkTag)?.isEnabled = idle
    }
}

final class UpdateMenuTarget: NSObject, NSMenuItemValidation {
    /// Menu items hold their target weakly, so it lives here for good.
    static let shared = UpdateMenuTarget()
    var updater: Updater = .shared

    @objc func installUpdate() { updater.offerLatest() }
    @objc func checkForUpdates() { updater.check(manual: true) }

    /// For menus that enable their items themselves (the app menu): dimmed while a check, download or install runs.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { updater.phase == .idle }
}
