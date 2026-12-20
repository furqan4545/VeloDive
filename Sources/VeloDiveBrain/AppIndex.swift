// Names of the apps on this Mac, so "open chrome" becomes "Google Chrome" instantly and
// "open the second link" is NOT mistaken for an app called "Second Link".
// The folder scan runs once in the background (about 10–30 ms); lookups are a dictionary read.

import AppKit
import VeloDiveShared

final class AppIndex {
    static let shared = AppIndex()

    private let lock = NSLock()
    private var installed: [String: String] = [:]   // normalized name -> display name
    private var builtAt: Double = 0
    private var building = false

    /// Spoken nicknames -> the app's real name (only used when that app exists).
    private static let aliases: [String: [String]] = [
        "chrome": ["Google Chrome"], "google chrome": ["Google Chrome"],
        "vs code": ["Visual Studio Code"], "vscode": ["Visual Studio Code"], "code": ["Visual Studio Code"],
        "visual studio code": ["Visual Studio Code"],
        "settings": ["System Settings", "System Preferences"],
        "system settings": ["System Settings", "System Preferences"],
        "system preferences": ["System Settings", "System Preferences"],
        "preferences": ["System Settings", "System Preferences"],
        "word": ["Microsoft Word"], "excel": ["Microsoft Excel"], "powerpoint": ["Microsoft PowerPoint"],
        "outlook": ["Microsoft Outlook"], "teams": ["Microsoft Teams", "Microsoft Teams (work or school)"],
        "edge": ["Microsoft Edge"], "brave": ["Brave Browser"], "zoom": ["zoom.us"],
        "itunes": ["Music"], "apple music": ["Music"], "apple maps": ["Maps"], "imessage": ["Messages"],
        "text edit": ["TextEdit"], "quicktime": ["QuickTime Player"], "quick time": ["QuickTime Player"],
        "iterm": ["iTerm"], "iterm2": ["iTerm"], "i term": ["iTerm"], "the terminal": ["Terminal"],
        "app store": ["App Store"], "the app store": ["App Store"], "face time": ["FaceTime"],
        "activity monitor": ["Activity Monitor"], "photo booth": ["Photo Booth"],
        "whatsapp": ["WhatsApp"], "whats app": ["WhatsApp"], "what's app": ["WhatsApp"],
        "chatgpt": ["ChatGPT"], "chat gpt": ["ChatGPT"], "claude": ["Claude"],
        "finder": ["Finder"], "files": ["Finder"],
    ]

    private init() {}

    /// Builds (or refreshes) the folder index off the main thread.
    func warm() {
        lock.lock()
        let stale = nowMillis() - builtAt > 120_000
        let start = stale && !building
        if start { building = true }
        lock.unlock()
        guard start else { return }
        DispatchQueue.global(qos: .utility).async { self.rebuild() }
    }

    private func rebuild() {
        let t0 = nowMillis()
        var map: [String: String] = [:]
        let fm = FileManager.default
        let home = NSHomeDirectory()
        let folders = ["/Applications", "/Applications/Utilities", "/System/Applications",
                       "/System/Applications/Utilities", home + "/Applications",
                       "/Applications/Setapp"]
        for f in folders {
            guard let items = try? fm.contentsOfDirectory(atPath: f) else { continue }
            for item in items where item.hasSuffix(".app") {
                let name = String(item.dropLast(4))
                map[AppIndex.normalize(name)] = name
            }
        }
        map["finder"] = "Finder"
        lock.lock()
        installed = map
        builtAt = nowMillis()
        building = false
        lock.unlock()
        Log.debug("app index: \(map.count) apps in \(Int(nowMillis() - t0)) ms", "brain")
    }

    /// Lowercase letters and digits only: "Google Chrome" -> "googlechrome".
    static func normalize(_ s: String) -> String {
        return String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    /// The real name of an app the user named, or nil if no such app is installed or running.
    func appName(for spoken: String) -> String? {
        var name = spoken.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " .,!?"))
        for p in ["the ", "my "] where name.hasPrefix(p) { name = String(name.dropFirst(p.count)) }
        for s in [" application", " app"] where name.hasSuffix(s) && name.count > s.count + 1 {
            name = String(name.dropLast(s.count))
        }
        guard !name.isEmpty, name.count <= 40 else { return nil }
        let index = snapshot()
        let running = AppIndex.runningNames()
        func exists(_ display: String) -> Bool {
            let k = AppIndex.normalize(display)
            return index[k] != nil || running[k] != nil
        }
        if let list = AppIndex.aliases[name], let hit = list.first(where: exists) { return hit }
        let key = AppIndex.normalize(name)
        guard key.count >= 2 else { return nil }
        if let hit = running[key] ?? index[key] { return hit }
        // A unique prefix match for longer names ("photoshop" -> "Adobe Photoshop 2026" is not
        // a prefix, but "visual studio" -> "Visual Studio Code" is).
        if key.count >= 5 {
            let all = Set(index.values).union(running.values)
            let hits = all.filter { AppIndex.normalize($0).hasPrefix(key) }
            if hits.count == 1 { return hits.first }
        }
        return nil
    }

    /// Like appName(for:), but only an exact name or nickname: no prefix guesses, so a word in
    /// a sentence ("turn on bluetooth") never becomes an app ("Bluetooth File Exchange").
    func exactAppName(for spoken: String) -> String? {
        var name = spoken.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " .,!?"))
        for p in ["the ", "my "] where name.hasPrefix(p) { name = String(name.dropFirst(p.count)) }
        for s in [" application", " app"] where name.hasSuffix(s) && name.count > s.count + 1 {
            name = String(name.dropLast(s.count))
        }
        guard !name.isEmpty, name.count <= 40 else { return nil }
        let index = snapshot()
        let running = AppIndex.runningNames()
        if let list = AppIndex.aliases[name],
           let hit = list.first(where: { index[AppIndex.normalize($0)] != nil || running[AppIndex.normalize($0)] != nil }) {
            return hit
        }
        let key = AppIndex.normalize(name)
        guard key.count >= 3 else { return nil }
        return running[key] ?? index[key]
    }

    private func snapshot() -> [String: String] {
        lock.lock()
        let empty = installed.isEmpty
        lock.unlock()
        if empty { rebuild() }        // first use (CLI): build synchronously, once
        else { warm() }
        lock.lock(); defer { lock.unlock() }
        return installed
    }

    /// True when an app with this name is running.
    static func isRunning(_ name: String) -> Bool {
        return runningNames()[normalize(name)] != nil
    }

    private static let runningLock = NSLock()
    private static var runningCache: (names: [String: String], at: Double) = ([:], -1e12)

    /// Regular running apps by normalized name (cached for one second: a compound command
    /// asks several times within a few microseconds).
    static func runningNames() -> [String: String] {
        runningLock.lock()
        let cached = runningCache
        runningLock.unlock()
        if nowMillis() - cached.at < 1000 { return cached.names }
        var out: [String: String] = [:]
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            if let n = app.localizedName { out[normalize(n)] = n }
        }
        runningLock.lock()
        runningCache = (out, nowMillis())
        runningLock.unlock()
        return out
    }
}
