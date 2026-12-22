// velodive-cli quick "<words>" [--app NAME] [--words FILE] [--show]
// What the quick way (QuickPick.swift) would do with short commands in an app, without doing any of it:
// the line Kinglet picks, how sure it is, and what the rule says. The app stays where it is.
// --words FILE: JSON lines {"text": …, "gold": [ids]}, all on one reading of the app; one JSON line each.
// --screen FILE: a saved list (OpenDive's format) instead of a running app: nothing on the screen is touched.
// Names of controls are hidden (they can be private) unless --show.

import AppKit
import Foundation
import VeloDiveBrain
import VeloDiveControl
import VeloDiveShared

enum QuickCommand {
    static func run(_ raw: [String]) {
        let args = Args(raw, flags: ["--show"], values: ["--app", "--words", "--pid", "--screen"])
        var pid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        if let p = args.value("--pid").flatMap({ Int32($0) }) { pid = p } else if let name = args.value("--app") {
            guard let a = Env.runningApp(named: name) else { CLI.fail("\(name) isn't running.", code: 2) }
            pid = a.processIdentifier
        }
        var jobs: [[String: Any]] = []
        if let f = args.value("--words") {
            jobs = ((try? String(contentsOfFile: f, encoding: .utf8)) ?? "").split(separator: "\n")
                .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        } else { jobs = [["text": args.text]] }
        guard !jobs.isEmpty else { CLI.usageError("quick needs words or --words FILE") }
        BrainModule.quickScreenProvider = { ControlModule.quickScreen(pid: $0, completion: $1) }
        let saved = args.value("--screen").map { f -> QuickScreen in
            guard let s = load(f) else { CLI.fail("Couldn't read \(f).", code: 2) }
            return s
        }
        let read: (@escaping (QuickScreen?) -> Void) -> Void = { done in
            if let s = saved { done(s) } else { ControlModule.quickScreen(pid: pid, completion: done) }
        }
        read { s in
            guard let s = s else { CLI.fail("Couldn't read that app (Accessibility?).") }
            var kinds: [String: Int] = [:]
            for o in s.options { kinds[o.kind, default: 0] += 1 }
            line(["app": s.snapshot.appName, "lines": kinds, "shortcuts": s.options.filter { $0.hasShortcut }.count, "whole": s.complete, "readMs": Int(s.millis)])
            func masked(_ id: String) -> String { id.hasPrefix("el:") && !args.has("--show") ? "el:*" : id }
            func next(_ i: Int) {
                guard i < jobs.count else { CLI.finish(0) }
                let gold = jobs[i]["gold"] as? [String] ?? []
                BrainModule.quickReport(jobs[i]["text"] as? String ?? "", screen: s) { r in
                    var d: [String: Any] = ["text": jobs[i]["text"] ?? "", "acts": r.acts, "best": masked(r.best), "p": (r.sure * 100).rounded() / 100, "ms": Int(r.pickMillis), "notYet": (r.notYet * 100).rounded() / 100, "other": (r.other * 100).rounded() / 100]
                    if r.acts { d["does"] = r.option.hasPrefix("el:") && !args.has("--show") ? "press el:*" : r.action } else { d["why"] = r.best.hasPrefix("el:") && !args.has("--show") ? r.why.replacingOccurrences(of: r.best, with: "el:*") : r.why }
                    if !gold.isEmpty { d["right"] = gold.contains(r.best); d["listed"] = s.options.contains { gold.contains($0.id) } }
                    line(d)
                    next(i + 1)
                }
            }
            next(0)
        }
        CLI.after(110) { CLI.fail("quick took too long.") }
    }

    private static func load(_ file: String) -> QuickScreen? {
        guard let d = FileManager.default.contents(atPath: file), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let c = j["context"] as? [String: Any], let list = c["candidates"] as? [[String: Any]] else { return nil }
        let app = c["front_app"] as? String ?? ""
        let bundles = ["Microsoft Edge": "com.microsoft.edgemac", "Safari": "com.apple.Safari", "Finder": "com.apple.finder", "System Settings": "com.apple.systempreferences"]
        var options: [QuickOption] = [], elements: [UIElement] = []
        for x in list {
            guard let id = x["id"] as? String, let kind = x["kind"] as? String, let text = x["text"] as? String else { continue }
            let own = x["app"] as? String ?? "", detail = x["detail"] as? String ?? ""
            var action = Action.open(text)
            if kind == "menu" {
                guard !own.isEmpty else { continue }       // the Apple menu: VeloDive doesn't list it
                action = .menu(text.replacingOccurrences(of: " > ", with: " › "))
            } else if kind == "element" {
                elements.append(UIElement(index: elements.count + 1, role: detail.replacingOccurrences(of: " ", with: ""), title: text, value: nil,
                                          frame: .zero, enabled: true, focused: false, isSecure: false, context: nil, pid: 0, ax: nil))
                action = .press(elements.count)
                if x["again"] as? Bool == true { continue }     // a second one of that name: in the window, not on the list
            } else if kind != "app" { continue }
            var o = QuickOption(id: id, kind: kind, text: text, app: own, detail: detail, action: action, isOn: x["on"] as? Bool, hasShortcut: kind == "menu" && !detail.isEmpty)
            o.several = x["several"] as? Bool == true
            options.append(o)
        }
        let snap = ScreenSnapshot(timestamp: 0, appName: app, bundleID: bundles[app], pid: 0, windowTitle: c["window_title"] as? String, windowFrame: nil,
                                  elements: elements, truncated: false, axAvailable: true, screenFrame: .zero, readMillis: 0, otherApps: [])
        return QuickScreen(snapshot: snap, focused: c["focused"] as? String ?? "", secureFocus: false, options: options, complete: true, millis: 0)
    }

    private static func line(_ d: [String: Any]) {
        if let j = try? JSONSerialization.data(withJSONObject: d, options: [.sortedKeys, .withoutEscapingSlashes]) { CLI.out(String(decoding: j, as: UTF8.self)) }
    }
}
