// "open X" / "switch to X" / "quit X": turns a spoken name into an app, website,
// folder or file, and opens it with NSWorkspace (activates = false in background).

import AppKit
import VeloDiveShared

enum OpenTarget: Equatable {
    case app(URL)              // an .app bundle
    case url(URL)              // http(s) or mailto
    case file(URL)             // a document or folder

    var summary: String {
        switch self {
        case .app(let u): return u.deletingPathExtension().lastPathComponent
        case .url(let u): return u.absoluteString
        case .file(let u): return u.path
        }
    }
}

enum AppLauncher {
    // MARK: Resolution

    /// Spoken names that differ from the app's own name.
    static let aliases: [String: [String]] = [
        "chrome": ["Google Chrome"], "google chrome": ["Google Chrome"],
        "vscode": ["Visual Studio Code"], "vs code": ["Visual Studio Code"], "code": ["Visual Studio Code"],
        "visual studio code": ["Visual Studio Code"],
        "terminal": ["Terminal"], "the terminal": ["Terminal"], "iterm": ["iTerm"], "iterm2": ["iTerm"],
        "finder": ["Finder"], "files": ["Finder"],
        "settings": ["System Settings", "System Preferences"], "system settings": ["System Settings", "System Preferences"],
        "system preferences": ["System Settings", "System Preferences"], "preferences": ["System Settings", "System Preferences"],
        "word": ["Microsoft Word"], "excel": ["Microsoft Excel"], "powerpoint": ["Microsoft PowerPoint"],
        "outlook": ["Microsoft Outlook"], "teams": ["Microsoft Teams", "Microsoft Teams (work or school)"],
        "edge": ["Microsoft Edge"], "firefox": ["Firefox"], "brave": ["Brave Browser"], "arc": ["Arc"],
        "zoom": ["zoom.us"], "whatsapp": ["WhatsApp"], "app store": ["App Store"], "appstore": ["App Store"],
        "activity monitor": ["Activity Monitor"], "task manager": ["Activity Monitor"],
        "calculator": ["Calculator"], "calc": ["Calculator"], "textedit": ["TextEdit"], "text edit": ["TextEdit"],
        "notes": ["Notes"], "mail": ["Mail"], "email": ["Mail"], "messages": ["Messages"], "imessage": ["Messages"],
        "music": ["Music", "iTunes"], "itunes": ["Music", "iTunes"], "photos": ["Photos"], "maps": ["Maps"],
        "calendar": ["Calendar"], "reminders": ["Reminders"], "contacts": ["Contacts"], "facetime": ["FaceTime"],
        "preview": ["Preview"], "safari": ["Safari"], "xcode": ["Xcode"], "spotify": ["Spotify"],
        "slack": ["Slack"], "discord": ["Discord"], "notion": ["Notion"], "figma": ["Figma"], "obsidian": ["Obsidian"],
        "keynote": ["Keynote"], "pages": ["Pages"], "numbers": ["Numbers"], "podcasts": ["Podcasts"],
        "screenshot": ["Screenshot"], "disk utility": ["Disk Utility"], "console": ["Console"],
        "chatgpt": ["ChatGPT"], "claude": ["Claude"], "ollama": ["Ollama"], "lm studio": ["LM Studio"],
    ]

    /// Bare site names that are clearly websites when no app has that name.
    static let sites: [String: String] = [
        "youtube": "youtube.com", "gmail": "mail.google.com", "google": "google.com", "google search": "google.com",
        "github": "github.com", "twitter": "x.com", "reddit": "reddit.com", "facebook": "facebook.com",
        "instagram": "instagram.com", "linkedin": "linkedin.com", "wikipedia": "wikipedia.org",
        "amazon": "amazon.com", "netflix": "netflix.com", "hacker news": "news.ycombinator.com",
        "google maps": "maps.google.com", "google docs": "docs.google.com", "google drive": "drive.google.com",
    ]

    static let folders: [String: String] = [
        "home": "", "home folder": "", "desktop": "Desktop", "documents": "Documents", "downloads": "Downloads",
        "pictures": "Pictures", "music folder": "Music", "movies": "Movies", "applications": "/Applications",
        "applications folder": "/Applications", "public": "Public",
        // The Trash opens in Finder like a folder (stat works without Full Disk Access; Finder reads it).
        "trash": ".Trash", "the trash": ".Trash", "trash can": ".Trash", "the trash can": ".Trash",
    ]

    /// Resolves what the user said. Never launches anything.
    static func resolve(_ raw: String) -> OpenTarget? {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’`.,!?"))
        guard !name.isEmpty, !name.contains("\0") else { return nil }
        // "$HOME/Desktop" (the shell way, which the how-to teaches for run lines) is a path. Left
        // as is, it loosely matched Apple's Home app and `open "$HOME/Desktop"` opened Home (22 Dec).
        for v in ["${HOME}", "$HOME"] where name == v || name.hasPrefix(v + "/") { name = "~" + name.dropFirst(v.count) }
        let low = name.lowercased()
        let home = FileManager.default.homeDirectoryForCurrentUser.path

        // 1. A URL with a scheme.
        if let u = webURL(name) { return .url(u) }
        // 2. A path.
        if name.hasPrefix("/") || name == "~" || name.hasPrefix("~/") {
            let path = (name.hasPrefix("~") ? home + name.dropFirst() : name) as NSString
            let p = path.standardizingPath
            guard FileManager.default.fileExists(atPath: p) else { return nil }
            return p.hasSuffix(".app") ? .app(URL(fileURLWithPath: p)) : .file(URL(fileURLWithPath: p))
        }
        // 3. Well-known folders.
        if let sub = folders[low] {
            let p = sub.hasPrefix("/") ? sub : (sub.isEmpty ? home : home + "/" + sub)
            if FileManager.default.fileExists(atPath: p) { return .file(URL(fileURLWithPath: p, isDirectory: true)) }
        }
        // 4. An app: exact name, alias, bundle id, running app.
        if let app = AppIndex.shared.find(name, minScore: 90) { return .app(app) }
        // 5. A website: "youtube.com", "www.apple.com/mac".
        if let u = websiteURL(name) { return .url(u) }
        // 6. An app by a looser match ("visual studio", "safar").
        // (Never for something path-like: a folder that isn't there is not a reason to open an app.)
        if !name.contains("/"), !name.contains("$"), let app = AppIndex.shared.find(name, minScore: 50) { return .app(app) }
        // 7. Known site names ("open youtube").
        if let host = sites[low], let u = URL(string: "https://" + host) { return .url(u) }
        // 8. A document by its file name in the usual folders.
        if name.contains("."), !name.contains("/") {
            for dir in ["Desktop", "Documents", "Downloads"] {
                let p = home + "/" + dir + "/" + name
                if FileManager.default.fileExists(atPath: p) { return .file(URL(fileURLWithPath: p)) }
            }
        }
        return nil
    }

    /// http/https/mailto only; other schemes (file:, javascript:, app schemes) are refused.
    static func webURL(_ s: String) -> URL? {
        let lower = s.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("mailto:") else { return nil }
        // An email opened filled in holds its whole text (EmailLink).
        let mail = lower.hasPrefix("mailto:") || lower.hasPrefix("https://mail.google.com/mail/")
        guard s.count <= (mail ? 8000 : 2000), !s.contains(" "), let u = URL(string: s), let scheme = u.scheme?.lowercased() else { return nil }
        if scheme == "mailto" { return u }
        guard let host = u.host, !host.isEmpty, u.user == nil, u.password == nil else { return nil }
        return u
    }

    /// "youtube.com", "www.apple.com/mac", "localhost:3000" -> https URL.
    static func websiteURL(_ s: String) -> URL? {
        guard !s.contains(" "), s.count <= 2000 else { return nil }
        let hostPart = s.split(separator: "/", maxSplits: 1).first.map(String.init) ?? s
        let host = hostPart.split(separator: ":").first.map(String.init) ?? hostPart
        let isLocal = host == "localhost" || host == "127.0.0.1"
        if !isLocal {
            let labels = host.split(separator: ".")
            guard labels.count >= 2, let tld = labels.last, (2...24).contains(tld.count),
                  tld.allSatisfy({ $0.isLetter }), labels.allSatisfy({ !$0.isEmpty }) else { return nil }
        }
        let scheme = isLocal ? "http://" : "https://"
        guard let u = URL(string: scheme + s), let h = u.host, !h.isEmpty else { return nil }
        return u
    }

    /// The running app the user means (for switch/quit): exact name, bundle id, then a loose match.
    static func runningApp(named raw: String) -> NSRunningApplication? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’.,!?"))
        guard !name.isEmpty else { return nil }
        let apps = NSWorkspace.shared.runningApplications.filter {
            $0.processIdentifier != RunningApps.ownPID && $0.activationPolicy != .prohibited && !$0.isTerminated
        }
        let low = name.lowercased()
        if let a = apps.first(where: { $0.bundleIdentifier?.lowercased() == low }) { return a }
        let wanted = [name] + (aliases[low] ?? [])
        var best: (NSRunningApplication, Int)?
        for a in apps {
            guard let n = a.localizedName else { continue }
            let fileName = a.bundleURL?.deletingPathExtension().lastPathComponent ?? n
            let score = wanted.map { max(AppIndex.score(query: $0, candidate: n), AppIndex.score(query: $0, candidate: fileName)) }.max() ?? 0
            let bonus = a.activationPolicy == .regular ? 1 : 0
            if score >= 50, score + bonus > (best?.1 ?? 0) { best = (a, score + bonus) }
        }
        return best?.0
    }

    // MARK: Opening

    struct OpenOutcome {
        let ok: Bool
        let message: String
        let pid: pid_t?
    }

    /// Opens the target. Background: activates = false (the user's front app stays in
    /// front). Waits up to `wait` seconds (cancellable) for an app to finish launching.
    /// `browser`: open a web address in this browser app instead of the default browser.
    static func open(_ target: OpenTarget, activate: Bool, wait: TimeInterval = 2.0, browser: URL? = nil,
                     cancelled: () -> Bool) -> OpenOutcome {
        let ws = NSWorkspace.shared
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = activate
        let done = DispatchSemaphore(value: 0)
        let box = ResultBox()
        let handler: (NSRunningApplication?, Error?) -> Void = { app, err in
            box.set(app, err)
            done.signal()
        }
        var expectedApp: URL?
        switch target {
        case .app(let url):
            expectedApp = url
            ws.openApplication(at: url, configuration: cfg, completionHandler: handler)
        case .url(let url):
            if let b = browser {
                expectedApp = b
                ws.open([url], withApplicationAt: b, configuration: cfg, completionHandler: handler)
            } else {
                expectedApp = ws.urlForApplication(toOpen: url)
                ws.open(url, configuration: cfg, completionHandler: handler)
            }
        case .file(let url):
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            let handlerApp = isDir.boolValue && !ws.isFilePackage(atPath: url.path)
                ? ws.urlForApplication(withBundleIdentifier: "com.apple.finder")
                : ws.urlForApplication(toOpen: url)
            guard let appURL = handlerApp else {
                return OpenOutcome(ok: false, message: "No app on this Mac opens “\(url.lastPathComponent)”.", pid: nil)
            }
            expectedApp = appURL
            ws.open([url], withApplicationAt: appURL, configuration: cfg, completionHandler: handler)
        }
        // Wait for LaunchServices, in slices so a cancel is quick.
        let deadline = Date().addingTimeInterval(wait)
        while done.wait(timeout: .now() + 0.05) == .timedOut {
            if cancelled() { return OpenOutcome(ok: false, message: "Stopped.", pid: nil) }
            if Date() >= deadline { break }
        }
        let (app, err) = box.get()
        if let e = err {
            return OpenOutcome(ok: false, message: "Couldn't open \(target.summary): \(e.localizedDescription)", pid: nil)
        }
        var running = app
        if running == nil, let u = expectedApp {
            running = ws.runningApplications.first { $0.bundleURL?.standardizedFileURL == u.standardizedFileURL }
        }
        if let r = running {
            while !r.isFinishedLaunching, Date() < deadline, !cancelled() { usleep(30_000) }
        }
        let name = running?.localizedName ?? target.summary
        let how = activate ? "" : " in the background"
        switch target {
        case .app:
            if running == nil {
                return OpenOutcome(ok: true, message: "Asked macOS to open \(name)\(how); it is still starting.", pid: nil)
            }
            return OpenOutcome(ok: true, message: "Opened \(name)\(how).", pid: running?.processIdentifier)
        case .url(let u):
            return OpenOutcome(ok: true, message: "Opened \(u.absoluteString) in \(name)\(how).", pid: running?.processIdentifier)
        case .file(let u):
            return OpenOutcome(ok: true, message: "Opened \(u.lastPathComponent) in \(name)\(how).", pid: running?.processIdentifier)
        }
    }

    /// Thread-safe holder for the NSWorkspace completion values.
    private final class ResultBox {
        private let lock = NSLock()
        private var app: NSRunningApplication?
        private var error: Error?
        func set(_ a: NSRunningApplication?, _ e: Error?) { lock.lock(); app = a; error = e; lock.unlock() }
        func get() -> (NSRunningApplication?, Error?) { lock.lock(); defer { lock.unlock() }; return (app, error) }
    }
}

/// Web browsers, by bundle id: "open <web address>" while working in one of them opens the
/// address there, not in the default browser.
enum Browsers {
    static let bundleIDs: Set<String> = [
        "com.apple.Safari", "com.apple.SafariTechnologyPreview",
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev", "com.google.Chrome.canary",
        "com.microsoft.edgemac", "com.microsoft.edgemac.Beta", "com.microsoft.edgemac.Dev", "com.microsoft.edgemac.Canary",
        "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly",
        "company.thebrowser.Browser", "company.thebrowser.dia",
        "com.brave.Browser", "com.brave.Browser.beta", "com.brave.Browser.nightly",
        "com.operasoftware.Opera", "com.operasoftware.OperaGX", "com.operasoftware.OperaNext",
        "com.vivaldi.Vivaldi", "com.kagi.kagimacOS", "org.chromium.Chromium",
        "app.zen-browser.zen", "ai.perplexity.comet", "com.openai.atlas", "com.duckduckgo.macos.browser",
    ]

    /// The running browser app `pid` belongs to, or nil when it is not a browser.
    static func app(_ pid: pid_t?) -> NSRunningApplication? {
        guard let p = pid, let a = RunningApps.app(p), !a.isTerminated, let b = a.bundleIdentifier,
              bundleIDs.contains(b), a.bundleURL != nil else { return nil }
        return a
    }
}

/// Installed apps by name, built from the usual folders and cached for a few minutes.
final class AppIndex {
    static let shared = AppIndex()

    struct Entry {
        let url: URL
        let names: [String]       // file name, display name (localized), bundle name
        let bundleID: String?
        let rank: Int             // lower = preferred folder
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private var builtAt: Double = -1

    static var directories: [(String, Int)] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [("/Applications", 0), ("/System/Applications", 0), ("/Applications/Utilities", 1),
                ("/System/Applications/Utilities", 1), (home + "/Applications", 1), ("/System/Library/CoreServices", 3),
                ("/System/Library/CoreServices/Applications", 3)]
    }

    func all() -> [Entry] {
        lock.lock()
        if builtAt >= 0, nowMillis() - builtAt < 300_000 { let e = entries; lock.unlock(); return e }
        lock.unlock()
        let built = AppIndex.build()
        lock.lock()
        entries = built
        builtAt = nowMillis()
        lock.unlock()
        return built
    }

    private static func build() -> [Entry] {
        let fm = FileManager.default
        var out: [Entry] = []
        var seen = Set<String>()
        func add(_ url: URL, rank: Int) {
            let path = url.standardizedFileURL.path
            guard seen.insert(path).inserted else { return }
            let file = url.deletingPathExtension().lastPathComponent
            var names = [file]
            let display = fm.displayName(atPath: path)
            let d = display.hasSuffix(".app") ? String(display.dropLast(4)) : display
            if d != file { names.append(d) }
            let bundle = Bundle(url: url)
            if let bn = bundle?.infoDictionary?["CFBundleName"] as? String, !names.contains(bn) { names.append(bn) }
            out.append(Entry(url: url, names: names, bundleID: bundle?.bundleIdentifier, rank: rank))
        }
        for (dir, rank) in directories {
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for item in items {
                let url = URL(fileURLWithPath: dir).appendingPathComponent(item)
                if item.hasSuffix(".app") {
                    // CoreServices holds many internal helpers: only the user-facing ones.
                    if rank == 3, !["Finder.app", "Screen Sharing.app", "Ticket Viewer.app", "Siri.app"].contains(item),
                       dir.hasSuffix("CoreServices") { continue }
                    add(url, rank: rank)
                } else if rank <= 1, !item.hasPrefix(".") {
                    // One folder deep: "/Applications/Microsoft Office/…app", "Adobe Photoshop 2025/…".
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue,
                       let sub = try? fm.contentsOfDirectory(atPath: url.path) {
                        for s in sub where s.hasSuffix(".app") { add(url.appendingPathComponent(s), rank: rank + 1) }
                    }
                }
            }
        }
        return out
    }

    /// Best installed (or running) app for a spoken name, or nil below `minScore`.
    func find(_ raw: String, minScore: Int) -> URL? {
        let low = raw.lowercased()
        // A bundle id.
        if low.contains("."), !low.contains(" "), let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: raw) {
            return u
        }
        var queries = [raw]
        if let a = AppLauncher.aliases[low] { queries = a + queries }
        var best: (URL, Int, Int)?     // url, score, rank
        func consider(_ url: URL, _ score: Int, _ rank: Int) {
            guard score >= minScore else { return }
            if let b = best, (b.1, -b.2) >= (score, -rank) { return }
            best = (url, score, rank)
        }
        // Aliases win when that app is installed: "settings" -> System Settings (13+) or Preferences.
        for (i, q) in queries.enumerated() {
            let aliasBonus = (i < queries.count - 1) ? 5 : 0
            for e in all() {
                let s = e.names.map { AppIndex.score(query: q, candidate: $0) }.max() ?? 0
                consider(e.url, s + (s >= 100 ? aliasBonus : 0), e.rank)
            }
            for a in NSWorkspace.shared.runningApplications where a.activationPolicy == .regular {
                guard let n = a.localizedName, let u = a.bundleURL else { continue }
                consider(u, AppIndex.score(query: q, candidate: n), 0)
            }
        }
        return best?.0
    }

    // MARK: Fuzzy scoring

    static func normalize(_ s: String) -> String {
        var t = s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
        if t.hasSuffix(".app") { t.removeLast(4) }
        t = String(t.map { $0.isLetter || $0.isNumber ? $0 : " " })
        var words = t.split(separator: " ").map(String.init)
        if words.first == "the", words.count > 1 { words.removeFirst() }
        return words.joined(separator: " ")
    }

    /// 100 exact, 90 same letters ignoring spaces, 80 prefix, 75 word prefixes,
    /// 70 the query starts with the app name, 60 contains, 50 a typo or two.
    static func score(query: String, candidate: String) -> Int {
        let q = normalize(query), c = normalize(candidate)
        guard !q.isEmpty, !c.isEmpty else { return 0 }
        if q == c { return 100 }
        let qs = q.replacingOccurrences(of: " ", with: ""), cs = c.replacingOccurrences(of: " ", with: "")
        if qs == cs { return 90 }
        if q.count >= 3, c.hasPrefix(q) { return 80 }
        let qw = q.split(separator: " "), cw = c.split(separator: " ")
        if qw.count >= 1, qw.count <= cw.count, q.count >= 3,
           zip(qw, cw).allSatisfy({ $1.hasPrefix($0) }) { return 75 }
        if c.count >= 4, q.hasPrefix(c + " ") { return 70 }
        if q.count >= 4, c.contains(q) { return 60 }
        if qs.count >= 4 {
            let d = editDistance(qs, cs)
            if d <= 1 || (qs.count >= 7 && d <= 2) { return 50 }
        }
        return 0
    }

    static func editDistance(_ a: String, _ b: String) -> Int {
        let x = Array(a), y = Array(b)
        if abs(x.count - y.count) > 2 { return 99 }
        var prev = Array(0...y.count)
        for i in 1...max(1, x.count) where !x.isEmpty {
            var cur = [i] + Array(repeating: 0, count: y.count)
            for j in 1...max(1, y.count) where !y.isEmpty {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return x.isEmpty ? y.count : prev[y.count]
    }
}
