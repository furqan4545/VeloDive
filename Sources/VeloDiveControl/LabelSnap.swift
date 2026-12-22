// "click 44 615 pause button": the model names what it clicks; this finds that control in the
// app's accessibility tree near the model's point and returns its exact centre. Live, qwen4 put
// YouTube's pause button ~125 pt left of where it is (outside Safari's window), so the real
// pointer clicked the wrong place. Read-only, capped at ~120 ms / 2,500 nodes.

import AppKit
import ApplicationServices
import VeloDiveShared

enum LabelSnap {
    static func snap(point: CGPoint, label: String, preferPID: pid_t?, radius: CGFloat) -> (CGPoint, String)? {
        guard AXIsProcessTrusted() else { return nil }
        let words = significantWords(label)
        guard !words.isEmpty else { return nil }
        let t0 = nowMillis()
        // Whole screen (the click goes to whatever is on top there): the app that owns the window
        // under the point first. Otherwise the click goes to the task app at that point, so only its
        // controls count (review: another app's window covering the spot gave its control).
        var pids: [pid_t] = []
        if WholeScreen.on || preferPID == nil, let top = topWindowPID(at: point) { pids.append(top) }
        if let p = preferPID, !pids.contains(p) { pids.append(p) }
        var best: (score: Double, dist: CGFloat, center: CGPoint, name: String)?
        for pid in pids {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.15)
            var roots: [AXUIElement] = []
            if let w = element(app, kAXFocusedWindowAttribute) { roots.append(w) }
            if let w = element(app, kAXMainWindowAttribute), !roots.contains(where: { CFEqual($0, w) }) { roots.append(w) }
            var budget = 2500
            for root in roots {
                walk(root, depth: 0, budget: &budget, deadline: t0 + 120) { el, role, name, frame in
                    guard frame.width >= 4, frame.height >= 4, frame.width < 900, frame.height < 600 else { return }
                    let hay = name.lowercased()
                    let hits = words.filter { hay.contains($0) }.count
                    guard hits > 0 else { return }
                    let center = CGPoint(x: frame.midX, y: frame.midY)
                    let dist = hypot(center.x - point.x, center.y - point.y)
                    guard dist <= radius else { return }
                    let actionable = ["AXButton", "AXLink", "AXMenuItem", "AXMenuBarItem", "AXCheckBox", "AXRadioButton",
                                      "AXTab", "AXPopUpButton", "AXMenuButton", "AXDisclosureTriangle", "AXCell",
                                      "AXTextField", "AXSearchField", "AXComboBox", "AXImage", "AXRow"].contains(role)
                    let score = Double(hits) / Double(words.count) + (actionable ? 0.5 : 0)
                    if best == nil || score > best!.score || (score == best!.score && dist < best!.dist) {
                        best = (score, dist, center, "\(role.dropFirst(2).lowercased()) “\(name.count > 50 ? String(name.prefix(50)) + "…" : name)”")
                    }
                }
                if budget <= 0 || nowMillis() > t0 + 120 { break }
            }
            if best != nil { break }
        }
        Log.debug("label snap “\(label)” near \(Int(point.x)),\(Int(point.y)): \(best.map { "\($0.name) at \(Int($0.center.x)),\(Int($0.center.y)), \(Int($0.dist)) pt away" } ?? "no match") in \(Int(nowMillis() - t0)) ms", "control")
        guard let b = best else { return nil }
        return (b.center, b.name)
    }

    /// Words worth matching: "the pause button" → ["pause"].
    static func significantWords(_ label: String) -> [String] {
        let stop: Set<String> = ["the", "a", "an", "button", "icon", "link", "on", "of", "in", "to", "at", "for", "and",
                                 "click", "tap", "press", "video", "player", "bar", "menu", "item", "this", "that", "it",
                                 "first", "second", "top", "bottom", "left", "right", "small", "big", "blue", "red", "white", "black"]
        let parts = label.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
        let kept = parts.filter { $0.count >= 2 && !stop.contains($0) }
        return kept.isEmpty ? parts.filter { $0.count >= 3 } : kept
    }

    private static func walk(_ el: AXUIElement, depth: Int, budget: inout Int, deadline: Double,
                             visit: (AXUIElement, String, String, CGRect) -> Void) {
        guard depth < 25, budget > 0, nowMillis() < deadline else { return }
        budget -= 1
        let role = string(el, kAXRoleAttribute) ?? ""
        let name = [string(el, kAXTitleAttribute), string(el, kAXDescriptionAttribute), string(el, kAXHelpAttribute),
                    role == "AXStaticText" ? string(el, kAXValueAttribute) : nil]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        if !name.isEmpty, let f = frame(el) { visit(el, role, name, f) }
        guard let kids = elements(el, kAXChildrenAttribute) else { return }
        for k in kids.prefix(200) {
            walk(k, depth: depth + 1, budget: &budget, deadline: deadline, visit: visit)
            if budget <= 0 { return }
        }
    }

    private static func topWindowPID(at p: CGPoint) -> pid_t? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        let me = getpid()
        for w in list {
            guard let layer = w[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  let b = w[kCGWindowBounds as String] as? [String: Any],
                  let r = CGRect(dictionaryRepresentation: b as CFDictionary), r.contains(p) else { continue }
            return pid
        }
        return nil
    }

    private static func value(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(el, 0.15)      // not inherited: every element, a local call
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return nil }
        return v
    }

    /// Bumped when a run ends: a waitfor still polling stops (it no longer holds agent-desktop's queue).
    static var waitGeneration = 0
    static let waitLock = NSLock()

    /// A name as the brain's baseline has it: lowercased, whitespace collapsed.
    static func waitKey(_ s: String) -> String {
        return s.lowercased().components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }
    private static func string(_ el: AXUIElement, _ name: String) -> String? { value(el, name) as? String }

    /// The named control under a point as macOS sees it now (the word inside a button counts as the
    /// button): what a click there would press, also when a crowded page's list left it out.
    /// In this app when `pid` is given (its window may be covered), else in whatever is on top.
    static func control(at p: CGPoint, pid: pid_t?) -> (role: String, title: String)? {
        var el = pid.map { AX.element(atGlobal: p, inApp: AXUIElementCreateApplication($0)) } ?? AX.element(atGlobal: p)
        for _ in 0..<5 {
            guard let e = el else { return nil }
            let role = AX.role(e)
            if ["AXButton", "AXLink", "AXMenuItem", "AXMenuButton", "AXPopUpButton", "AXCheckBox"].contains(role) {
                let name = [string(e, kAXTitleAttribute), string(e, kAXDescriptionAttribute), string(e, kAXHelpAttribute)]
                    .compactMap { $0 }.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                return name.map { (role.replacingOccurrences(of: "AX", with: "").lowercased(), $0) }
            }
            if role == "AXWindow" || role == "AXWebArea" { return nil }
            guard let up = value(e, kAXParentAttribute), CFGetTypeID(up) == AXUIElementGetTypeID() else { return nil }
            el = (up as! AXUIElement)
        }
        return nil
    }
    private static func element(_ el: AXUIElement, _ name: String) -> AXUIElement? {
        guard let v = value(el, name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }
    private static func elements(_ el: AXUIElement, _ name: String) -> [AXUIElement]? {
        guard let v = value(el, name) as? [AnyObject] else { return nil }
        return v.compactMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    }
    private static func frame(_ el: AXUIElement) -> CGRect? {
        guard let p = value(el, kAXPositionAttribute), let s = value(el, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &pt), AXValueGetValue(s as! AXValue, .cgSize, &sz) else { return nil }
        return CGRect(origin: pt, size: sz)
    }
}

public extension ControlModule {
    /// The exact centre (global points) of a control named like `label` near `point`, plus a
    /// short description, or nil when nothing matches within `radius` points.
    static func snapToLabel(point: CGPoint, label: String, preferPID: pid_t?, radius: CGFloat = 300) -> (CGPoint, String)? {
        LabelSnap.snap(point: point, label: label, preferPID: preferPID, radius: radius)
    }

    /// The named controls a click at this point can press right now: the app's own (its window may be
    /// covered) and whatever is on top there (LabelSnap.control).
    static func controlsUnder(_ p: CGPoint, pid: pid_t?) -> [(role: String, title: String)] {
        return [pid.flatMap { LabelSnap.control(at: p, pid: $0) }, LabelSnap.control(at: p, pid: nil)].compactMap { $0 }
    }
}

public extension ControlModule {
    /// Waits until a NEW element whose name contains `label` appears in the app (one that wasn't
    /// there when the wait began: YouTube's always-present "Skip navigation" doesn't count, the
    /// ad's "Skip" button does). Checks about twice a second via agent-desktop. Completion on
    /// the main queue with the element's name, or nil after `seconds`.
    /// `baseline`: the (lowercased) names that were already there before the step that came
    /// before this wait; nil = the names there when the wait starts. Names are compared without roles.
    static func waitForElement(pid: pid_t, label: String, seconds: Double, baseline: Set<String>? = nil,
                               completion: @escaping (String?) -> Void) {
        guard AgentDesktopBridge.enabled else { DispatchQueue.main.async { completion(nil) }; return }
        let bridge = AgentDesktopBridge.shared
        func names(_ found: Set<String>) -> [String: String] {
            var out: [String: String] = [:]
            for f in found {
                let name = f.split(separator: ":", maxSplits: 1).last.map(String.init) ?? f
                out[LabelSnap.waitKey(name)] = name
            }
            return out
        }
        // Names the brain listed as already there; one cut at "…" counts by its start.
        let given = baseline.map { Set($0.map(LabelSnap.waitKey)) }
        func known(_ key: String, in base: Set<String>) -> Bool {
            if base.contains(key) { return true }
            return base.contains { $0.hasSuffix("…") && key.hasPrefix(String($0.dropLast())) }
        }
        LabelSnap.waitLock.lock(); let generation = LabelSnap.waitGeneration; LabelSnap.waitLock.unlock()
        func cancelled() -> Bool {
            LabelSnap.waitLock.lock(); defer { LabelSnap.waitLock.unlock() }
            return LabelSnap.waitGeneration != generation
        }
        // The loop sleeps on its own queue; only each find holds agent-desktop's queue, so snapshots
        // and presses run in between (review: a 90 s wait held it and emptied the next run's lists).
        DispatchQueue.global(qos: .userInitiated).async {
            let deadline = Date().addingTimeInterval(seconds)
            let base = given ?? Set(names(bridge.queue.sync { bridge.findNames(pid: pid, label: label) } ?? []).keys)
            var first = given != nil
            while Date() < deadline {
                if !first { usleep(400_000) }
                first = false
                if cancelled() { return }
                guard let now = bridge.queue.sync(execute: { bridge.findNames(pid: pid, label: label) }) else { continue }
                if let fresh = names(now).first(where: { !known($0.key, in: base) }) {
                    DispatchQueue.main.async { completion(fresh.value) }
                    return
                }
            }
            if !cancelled() { DispatchQueue.main.async { completion(nil) } }
        }
    }
}
