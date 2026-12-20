// Exact names of what macOS shows around the apps, for whole-screen questions whose answer is a
// list: "what apps are in my dock?", "what's in my menu bar?", "what windows are open?", "which
// apps are running?". Read from the picture alone, GUI-Owl named 11 of 37 Dock items ("… and other
// applications"); with these names in its plain-answer prompt it can name them all, spelled right.
//
// Sources (all read-only, off the main thread, each accessibility call ≤ 0.25 s):
//  - Dock: the Dock's accessibility list (AXDockItem titles, left to right).
//  - Menu bar: macOS's own status icons from MenuBarAgent's AXExtrasMenuBar (macOS 26+: Focus,
//    Battery, "Wi‑Fi, connected, 3 bars", Control Center, Clock) or SystemUIServer/Control Center
//    before; apps' own icons from each app's AXExtrasMenuBar (asked in parallel, 50 ms each).
//  - Windows: the on-screen window list (owner and title; VeloDive's own left out).
//  - Running apps: NSWorkspace's regular apps.

import Foundation
import AppKit
import ApplicationServices
import VeloDiveShared

enum SystemNames {
    enum Topic: Equatable { case dock, menuBar, windows, apps }

    /// What a question asks about, in a stable order. Empty = not a list question about these.
    static func topics(_ request: String) -> [Topic] {
        let low = " " + PlannerPrompt.words(request).joined(separator: " ") + " "
        var t: [Topic] = []
        if low.contains(" dock ") { t.append(.dock) }
        if [" menu bar ", " menubar ", " status bar ", " status icon", " menu extra", " top bar "].contains(where: { low.contains($0) }) {
            t.append(.menuBar)
        }
        if low.contains(" window ") || low.contains(" windows ") { t.append(.windows) }
        let appWords = [" app ", " apps ", " application ", " applications ", " programs ", " program "]
        let runWords = [" open ", " opened ", " running ", " launched ", " active ", " using ", " on "]
        if !t.contains(.dock), appWords.contains(where: { low.contains($0) }), runWords.contains(where: { low.contains($0) }) {
            t.append(.apps)
        }
        return t
    }

    /// The prompt lines for these topics (nil when nothing could be read). Call off the main thread.
    static func text(for topics: [Topic]) -> String? {
        var lines: [String] = []
        for topic in topics {
            switch topic {
            case .dock:
                let d = dockItems()
                if !d.apps.isEmpty || !d.other.isEmpty {
                    var s = "Dock, left to right: " + d.apps.joined(separator: ", ")
                    if !d.other.isEmpty { s += "; after the divider: " + d.other.joined(separator: ", ") }
                    lines.append(s + ".")
                }
            case .menuBar:
                let m = menuBarIcons()
                // Names like "Wi‑Fi, connected, 3 bars" have commas of their own: semicolons between items.
                if !m.system.isEmpty { lines.append("Menu bar, macOS icons at the right end, left to right: " + m.system.joined(separator: "; ") + ".") }
                if !m.apps.isEmpty { lines.append("Menu bar icons of apps: " + m.apps.joined(separator: "; ") + ".") }
            case .windows:
                let w = windows()
                if !w.isEmpty { lines.append("Windows on screen, front to back: " + w.joined(separator: "; ") + ".") }
            case .apps:
                let a = runningApps()
                if !a.isEmpty { lines.append("Apps running: " + a.joined(separator: ", ") + ".") }
            }
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    // MARK: - Readers

    /// Dock items in order: apps (and anything else before the divider), then folders, stacks,
    /// minimized windows and the Trash after it.
    static func dockItems() -> (apps: [String], other: [String]) {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return ([], []) }
        let app = AXUIElementCreateApplication(dock.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let list = children(app).first(where: { role($0) == "AXList" }) ?? children(app).first else { return ([], []) }
        var apps: [String] = [], other: [String] = []
        var afterDivider = false
        for item in children(list) {
            let sub = string(item, kAXSubroleAttribute) ?? ""
            if sub == "AXSeparatorDockItem" { afterDivider = true; continue }
            guard let name = label(item) else { continue }
            if sub == "AXApplicationDockItem" && !afterDivider { apps.append(name) } else { other.append(name) }
        }
        return (apps, other)
    }

    /// Menu bar status icons: macOS's own (left to right) and apps' own (by app).
    static func menuBarIcons() -> (system: [String], apps: [String]) {
        var system: [(CGFloat, String)] = []
        for bundle in ["com.apple.MenuBarAgent", "com.apple.controlcenter", "com.apple.systemuiserver"] {
            for a in NSRunningApplication.runningApplications(withBundleIdentifier: bundle) {
                let e = AXUIElementCreateApplication(a.processIdentifier)
                AXUIElementSetMessagingTimeout(e, 0.25)
                guard let bar = element(e, "AXExtrasMenuBar") else { continue }
                for item in extras(bar) where !system.contains(where: { $0.1 == item.1 }) { system.append(item) }
            }
        }
        system.sort { $0.0 < $1.0 }
        // Apps' own icons (Hex, Ollama, …): every app asked at once, 150 ms each. Measured on this Mac
        // (79 apps): one after another ~20 ms each, 1.2 s in all; at once with 50 ms timeouts 76 of 79
        // calls failed ("cannot complete"); at once with 150 ms all 11 icons came back in ~150 ms.
        let me = getpid()
        let skip: Set<String> = ["com.apple.MenuBarAgent", "com.apple.controlcenter", "com.apple.systemuiserver", "com.apple.dock"]
        let candidates = NSWorkspace.shared.runningApplications.filter { a in
            a.activationPolicy != .prohibited && !a.isTerminated && a.processIdentifier != me
                && !skip.contains(a.bundleIdentifier ?? "")
        }
        var perApp = [[(CGFloat, String)]](repeating: [], count: candidates.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: candidates.count) { i in
            let a = candidates[i]
            let e = AXUIElementCreateApplication(a.processIdentifier)
            AXUIElementSetMessagingTimeout(e, 0.15)
            guard let bar = element(e, "AXExtrasMenuBar") else { return }
            let name = a.localizedName ?? ""
            let items = children(bar).compactMap { item -> (CGFloat, String)? in
                let l = label(item) ?? name
                guard !l.isEmpty else { return nil }
                return (frame(item)?.minX ?? 0, l == name || name.isEmpty ? l : "\(l) (\(name))")
            }
            lock.lock(); perApp[i] = items; lock.unlock()
        }
        let found = perApp.flatMap { $0 }
        var apps = found.sorted { $0.0 < $1.0 }.map { $0.1 }
        // VeloDive's own icon (its process isn't asked about itself).
        if Bundle.main.bundleIdentifier == Paths.bundleID, !apps.contains("VeloDive") { apps.append("VeloDive") }
        return (system.map { $0.1 }, apps)
    }

    /// "App: title" for every normal window on screen, front to back (VeloDive's own left out).
    static func windows() -> [String] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        let me = getpid()
        var out: [String] = []
        for w in list {
            guard (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pid != me,
                  let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b),
                  r.width > 60, r.height > 60 else { continue }
            let owner = (w[kCGWindowOwnerName as String] as? String) ?? NSRunningApplication(processIdentifier: pid)?.localizedName ?? "?"
            let title = PlannerPrompt.oneLine((w[kCGWindowName as String] as? String) ?? "").trimmingCharacters(in: .whitespaces)
            let line = title.isEmpty ? "\(owner) (a window without a title)" : "\(owner): \(PlannerPrompt.clip(title, 80))"
            if !out.contains(line) { out.append(line) }
            if out.count >= 30 { break }
        }
        return out
    }

    /// Regular apps that are running (VeloDive's own process left out), in launch order.
    static func runningApps() -> [String] {
        let me = getpid()
        var out: [String] = []
        for a in NSWorkspace.shared.runningApplications where a.activationPolicy == .regular && !a.isTerminated && a.processIdentifier != me {
            if let n = a.localizedName, !n.isEmpty, !out.contains(n) { out.append(n) }
        }
        return out
    }

    // MARK: - Accessibility helpers (read-only)

    private static func value(_ e: AXUIElement, _ a: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
    }

    private static func element(_ e: AXUIElement, _ a: String) -> AXUIElement? {
        guard let v = value(e, a), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    private static func children(_ e: AXUIElement) -> [AXUIElement] {
        return (value(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }

    private static func string(_ e: AXUIElement, _ a: String) -> String? {
        return value(e, a) as? String
    }

    private static func role(_ e: AXUIElement) -> String { return string(e, kAXRoleAttribute) ?? "" }

    private static func label(_ e: AXUIElement) -> String? {
        for a in [kAXTitleAttribute, kAXDescriptionAttribute] {
            if let s = string(e, a) {
                let t = PlannerPrompt.oneLine(s).trimmingCharacters(in: .whitespaces)
                if !t.isEmpty { return t }
            }
        }
        return nil
    }

    private static func frame(_ e: AXUIElement) -> CGRect? {
        guard let p = value(e, kAXPositionAttribute), let s = value(e, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &pt)
        AXValueGetValue(s as! AXValue, .cgSize, &sz)
        return CGRect(origin: pt, size: sz)
    }

    /// Menu extras under a status bar element: its items, or (macOS 26+) items inside one group each.
    private static func extras(_ bar: AXUIElement) -> [(CGFloat, String)] {
        var out: [(CGFloat, String)] = []
        for c in children(bar) {
            let items = role(c) == "AXMenuBarItem" ? [c] : children(c).filter { role($0) == "AXMenuBarItem" }
            for item in items {
                guard let l = label(item) else { continue }
                out.append((frame(item)?.minX ?? 0, l))
            }
        }
        return out
    }
}
