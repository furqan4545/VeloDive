// What the app in front offers right now, as the list the quick model picks from (Brain's
// QuickPick.swift), and the menu action it can choose.
//
// The list reads as Kinglet-2B learned it (OpenDive's fastcu/mac/convert.py, MIT): the menu bar's
// commands ("File > New Window", detail "cmd-N"), the controls in the window ("Reload", detail
// "button"), then the apps. Each keeps its handle here; the model only ever sees names.
// Shortcut first (the user, 22 Dec 2026): a command with a shortcut is done with its keys, one
// without is pressed in the menu. The pointer isn't used here.

import AppKit
import ApplicationServices
import VeloDiveShared

extension Executor {
    func menu(_ path: String, _ s: Step) -> ActionResult {
        if !s.dryRun, let denied = needsAccessibility() { return denied }
        guard let pid = targetPID(s) else { return ActionResult(ok: false, message: "There is no app in front.") }
        let app = RunningApps.name(of: pid)
        guard let item = MenuShortcuts.command(path, pid: pid) else {
            return ActionResult(ok: false, message: "\(app) has no command “\(path)” right now.")
        }
        guard item.enabled else { return ActionResult(ok: false, message: "“\(path)” is greyed out in \(app) right now.") }
        if let why = PowerGuard.refusal(for: item.element) { return ActionResult(ok: false, message: why) }
        // Another command can hold the same keys (an alternate): then the keys wouldn't be this one.
        let combo = MenuShortcuts.combo(item).flatMap { c in
            MenuShortcuts.find(c, pid: pid)?.path == path && Executor.sameKeys(c, pid: pid, background: s.background) ? c : nil
        }
        if s.dryRun {
            return ActionResult(ok: true, message: combo.map { "Would press \($0.display) (\(path)) in \(app)." }
                                ?? "Would choose \(path) in \(app)'s menu.")
        }
        if let c = combo {
            var r = pressCombo(c, pid: pid, s)
            if r.ok {
                if !r.message.contains(path) { r.message = "Pressed \(c.display) (\(path)) in \(app)." }
                return r
            }
            if s.cancelled { return r }
            Log.info("\(c.display) didn't go through in \(app) (\(r.message)); choosing it in the menu", "control")
        }
        switch AX.perform(item.element, kAXPressAction) {
        case .success: return ActionResult(ok: true, message: "Chose \(path) in \(app)'s menu.")
        case .cannotComplete:
            // It most likely ran (a dialog is up): never do it twice.
            return ActionResult(ok: true, message: "Chose \(path) in \(app)'s menu; the app is busy (it may be showing a dialog).", verified: false)
        default: return ActionResult(ok: false, message: "\(app) didn't take “\(path)” from its menu.")
        }
    }
}

extension Executor {
    /// Whether pressing these keys really runs the menu command that shows them.
    /// Not in a web page that answers them itself (⌘D there: Fill down in Google Sheets, not "add a
    /// bookmark"), except where the page's own answer is the one that is meant: select all, undo, find,
    /// save, print, zoom. And not when the keyboard needs Shift for the digit (AZERTY: ⌘3 would be ⇧⌘3,
    /// a screenshot).
    static func sameKeys(_ c: KeyCombo, pid: pid_t, background: Bool) -> Bool {
        if !background, let f = c.stroke?.flags,
           f.contains(.maskShift) && !c.has(.shift) && (c.keyName ?? "").allSatisfy({ $0.isNumber || $0.isLetter })
            || c.stroke?.flags.contains(.maskAlternate) == true && !c.has(.option) { return false }
        guard pageGetsKeys(c, pid: pid) else { return true }
        let k = (c.keyName ?? "").lowercased()
        if c.modifiers == [.command] { return ["a", "z", "f", "g", "s", "p", "=", "+", "-", "0"].contains(k) }
        return c.modifiers == [.command, .shift] && ["z", "g", "=", "+"].contains(k)
    }
}

enum QuickOptions {
    static let maxElements = 150
    private static let queue = DispatchQueue(label: "velodive.quick-options", qos: .userInitiated)
    private static let reader = AXReader()

    /// OpenDive's names for the roles the model knows; any other control is left out.
    static let roleNames: [String: String] = [
        "button": "button", "link": "link", "textfield": "text field", "textarea": "text area", "searchfield": "search field",
        "combobox": "combo box", "checkbox": "checkbox", "radio": "radio button", "menubutton": "menu button",
        "popup": "pop-up button", "row": "row", "disclosure": "disclosure triangle", "slider": "slider", "switch": "switch",
        "tab": "tab", "menuitem": "menu item", "securefield": "password field",
    ]

    static func read(pid: pid_t, completion: @escaping (QuickScreen?) -> Void) {
        queue.async {
            let q = build(pid)
            DispatchQueue.main.async { completion(q) }
        }
    }

    private static func build(_ pid: pid_t) -> QuickScreen? {
        guard AXIsProcessTrusted(), pid > 0, pid != getpid(), !MenuShortcuts.tooBig(pid) else { return nil }
        let t = nowMillis()
        // Starts the clock that puts a browser's accessibility switch back when no request follows.
        ControlRun.touch()
        let snap = reader.read(targetPID: pid)
        guard snap.pid == pid, snap.axAvailable else { return nil }
        let menus = MenuShortcuts.commands(pid)
        var out: [QuickOption] = []
        var used = Set<String>()
        func unique(_ base: String) -> String {
            var id = base, n = 1
            while !used.insert(id).inserted { n += 1; id = "\(base)-\(n)" }
            return id
        }

        let appSlug = slug(snap.appName)
        for m in menus.items where m.enabled {
            let parts = m.path.components(separatedBy: " › ")
            out.append(QuickOption(id: unique("menu:" + ([appSlug] + parts.map { slug($0) }).joined(separator: ".")), kind: "menu",
                                   text: parts.joined(separator: " > "), app: snap.appName, detail: MenuShortcuts.shortcutText(m),
                                   action: .menu(m.path), isOn: m.ticked ? true : nil, hasShortcut: MenuShortcuts.combo(m) != nil))
        }

        let rows = snap.elements.filter { $0.role == "row" }.map { $0.frame }
        var seen = Set<String>(), count: [String: Int] = [:], kept = 0
        var links: [String: (at: Int, url: String?)] = [:]
        // An address that says nothing (a script's "#") doesn't make two "reply" links the same one.
        func url(_ e: UIElement) -> String? {
            guard let u = e.ax.flatMap({ AX.attr($0, "AXURL") as? URL }), u.scheme?.lowercased() != "javascript", !u.absoluteString.hasSuffix("#") else { return nil }
            return u.absoluteString
        }
        for e in snap.elements where e.enabled && kept < maxElements {
            guard let role = roleNames[e.role], !e.title.isEmpty else { continue }
            // A field in a row is a file's name in Finder: the row is what is chosen.
            if role.hasSuffix("field") || role == "text area", rows.contains(where: { $0.contains(e.center) }) { continue }
            let label = e.title.count > 80 ? String(e.title.prefix(79)).trimmingCharacters(in: .whitespaces) + "…" : e.title
            guard seen.insert(role + "|" + label.lowercased()).inserted else {
                if role == "link", let i = links[label.lowercased()], !out[i.at].several, i.url == nil || url(e) != i.url { out[i.at].several = true }
                continue
            }
            if role == "link" { links[label.lowercased()] = (out.count, url(e)) }
            let base = "el:" + (slug(label, 40).isEmpty ? slug(role) : slug(label, 40))
            count[base, default: 0] += 1
            kept += 1
            out.append(QuickOption(id: "\(base)-\(count[base]!)", kind: "element", text: label, app: snap.appName, detail: role,
                                   action: .press(e.index), isOn: e.value == "on" ? true : e.value == "off" ? false : nil))
        }

        var names = Set<String>()
        func addApp(_ name: String) {
            guard !name.isEmpty, names.insert(name.lowercased()).inserted else { return }
            out.append(QuickOption(id: unique("app:" + name), kind: "app", text: name, app: "", detail: "", action: .open(name)))
        }
        for a in AppIndex.shared.all().sorted(by: { $0.rank < $1.rank }) { addApp(a.names.count > 1 ? a.names[1] : a.names[0]) }
        for a in NSWorkspace.shared.runningApplications where a.activationPolicy == .regular { addApp(a.localizedName ?? "") }

        let f = snap.elements.first { $0.focused }
        let role = f.flatMap { roleNames[$0.role] } ?? ""
        return QuickScreen(snapshot: snap, focused: role.isEmpty ? "" : (f!.title.isEmpty ? role : "\(role): \(f!.title.prefix(80))"),
                           secureFocus: f?.isSecure == true, options: out, complete: menus.whole,
                           millis: nowMillis() - t)
    }

    /// Lower case, letters and digits kept (any script), everything else one "_" (OpenDive's ids).
    static func slug(_ text: String, _ max: Int = 48) -> String {
        var s = ""
        for u in text.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(u) || u == "_" { s.unicodeScalars.append(u) } else if !s.hasSuffix("_") { s += "_" }
        }
        let edge = CharacterSet(charactersIn: "_")
        return String(s.trimmingCharacters(in: edge).prefix(max)).trimmingCharacters(in: edge)
    }
}

extension ControlModule {
    /// What the app offers now: menu commands, controls and apps (QuickPick.swift). Main queue.
    public static func quickScreen(pid: pid_t, completion: @escaping (QuickScreen?) -> Void) {
        QuickOptions.read(pid: pid, completion: completion)
    }
}
