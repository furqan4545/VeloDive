// Where things are: the speech engine libraries, the running VeloDive app, other apps,
// and the files the app writes for the CLI.

import Foundation
import AppKit
import VeloDiveShared

enum Env {
    /// Absolute path of this executable (CommandLine.arguments[0] can be a bare name from $PATH).
    static var executableURL: URL {
        return (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments.first ?? "velodive-cli"))
            .resolvingSymlinksInPath()
    }

    /// Makes sure the speech engine (transcribe.cpp dylibs) can be found before SpeechModule
    /// looks. Paths.transcribeLibDir already checks $VELODIVE_TRANSCRIBE_DIR, an app bundle, and
    /// Vendor/transcribe/lib above argv[0]. When that finds nothing (e.g. the CLI was started
    /// through $PATH, or copied elsewhere), point VELODIVE_TRANSCRIBE_DIR at the first of:
    /// Vendor/transcribe/lib above the real executable, a VeloDive.app next to it, the running
    /// VeloDive app, /Applications/VeloDive.app, ~/Applications/VeloDive.app, ./Vendor/transcribe/lib.
    /// Returns the folder in use, or nil.
    @discardableResult
    static func prepareTranscribeDir() -> String? {
        if let dir = Paths.transcribeLibDir { return dir.path }
        let fm = FileManager.default
        var candidates: [URL] = []
        var dir = executableURL.deletingLastPathComponent()
        for _ in 0..<8 {
            candidates.append(dir.appendingPathComponent("Vendor/transcribe/lib", isDirectory: true))
            dir = dir.deletingLastPathComponent()
        }
        let beside = executableURL.deletingLastPathComponent()
        candidates.append(beside.appendingPathComponent("VeloDive.app/Contents/Frameworks/transcribe", isDirectory: true))
        if let app = runningVeloDive()?.bundleURL {
            candidates.append(app.appendingPathComponent("Contents/Frameworks/transcribe", isDirectory: true))
        }
        candidates.append(URL(fileURLWithPath: "/Applications/VeloDive.app/Contents/Frameworks/transcribe", isDirectory: true))
        candidates.append(URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Applications/VeloDive.app/Contents/Frameworks/transcribe", isDirectory: true))
        candidates.append(URL(fileURLWithPath: fm.currentDirectoryPath)
            .appendingPathComponent("Vendor/transcribe/lib", isDirectory: true))
        for c in candidates where fm.fileExists(atPath: c.appendingPathComponent("libtranscribe.dylib").path) {
            setenv("VELODIVE_TRANSCRIBE_DIR", c.path, 1)
            return c.path
        }
        return nil
    }

    // MARK: The VeloDive app

    /// The running VeloDive app, found by bundle id, else by executable name (a bare binary).
    static func runningVeloDive() -> NSRunningApplication? {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: Paths.bundleID).first {
            return app
        }
        return NSWorkspace.shared.runningApplications.first {
            $0.executableURL?.lastPathComponent == "VeloDive" && $0.processIdentifier != getpid()
        }
    }

    /// ~/Library/Logs/VeloDive/cli-results.jsonl: one JSON line per finished --allow-cli request.
    static var resultsFile: URL { Paths.logs.appendingPathComponent("cli-results.jsonl") }
    /// ~/Library/Logs/VeloDive/status.json: rewritten when the app gets com.velodive.mac.status.
    static var statusFile: URL { Paths.logs.appendingPathComponent("status.json") }

    /// Notification names the app listens for when started with --allow-cli.
    enum Note {
        static let command = Notification.Name("com.velodive.mac.command")
        static let sayFile = Notification.Name("com.velodive.mac.say-file")
        static let status = Notification.Name("com.velodive.mac.status")
        static let handsFree = Notification.Name("com.velodive.mac.handsfree")
        static let model = Notification.Name("com.velodive.mac.model")
    }

    static func post(_ name: Notification.Name, _ info: [String: String]) {
        DistributedNotificationCenter.default().postNotificationName(
            name, object: nil, userInfo: info, deliverImmediately: true)
    }

    /// A short unique request id, e.g. "cli-3f9a1c2b".
    static func newRequestID() -> String {
        return "cli-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
    }

    // MARK: Other apps

    /// A running regular app by name ("Safari", case-insensitive), bundle id, or name prefix.
    static func runningApp(named name: String) -> NSRunningApplication? {
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let lower = name.lowercased()
        return apps.first { $0.localizedName?.lowercased() == lower }
            ?? apps.first { $0.bundleIdentifier?.lowercased() == lower }
            ?? apps.first { $0.localizedName?.lowercased().hasPrefix(lower) == true }
    }

    /// An installed app's bundle URL by name or bundle id (for apps that aren't running).
    static func installedApp(named name: String) -> URL? {
        if name.contains("."), let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: name) {
            return url
        }
        let fm = FileManager.default
        let folders = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                       "/Applications/Utilities", NSHomeDirectory() + "/Applications"]
        let wanted = (name.lowercased().hasSuffix(".app") ? name : name + ".app").lowercased()
        for folder in folders {
            guard let items = try? fm.contentsOfDirectory(atPath: folder) else { continue }
            if let hit = items.first(where: { $0.lowercased() == wanted }) {
                return URL(fileURLWithPath: folder).appendingPathComponent(hit)
            }
        }
        return nil
    }
}
