// Exact facts read from the app with accessibility, given to the model every turn so it doesn't
// have to guess small things from the picture (live: a 4B model said text was "selected" and
// "bold" when it wasn't). Read-only, capped at ~60 ms and ~400 nodes; never reads password fields.

import AppKit
import ApplicationServices
import VeloDiveShared

enum AppFacts {
    static func read(pid: pid_t) -> [String] {
        guard pid > 0, AXIsProcessTrusted() else { return [] }
        let t0 = nowMillis()
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var out: [String] = []

        // The window in front, and a sheet or dialog over it.
        let window = element(app, kAXFocusedWindowAttribute) ?? element(app, kAXMainWindowAttribute)
        if let win = window {
            let title = string(win, kAXTitleAttribute) ?? ""
            let sub = string(win, kAXSubroleAttribute) ?? ""
            var w = "Window in front: " + (title.isEmpty ? "(no title)" : "\"\(clip(title, 80))\"")
            if sub == "AXDialog" || sub == "AXSystemDialog" { w += " — it is a dialog" }
            out.append(w)
            if let sheets = elements(win, "AXSheets"), let sheet = sheets.first {
                out.append("A sheet is open over it: " + describe(sheet))
            }
            // A browser's page address (its web area's AXURL): "is the search done?" can be checked
            // in code (results?search_query=…), not guessed from the picture.
            if RunningApps.isBrowser(pid), let url = pageAddress(win) { out.append("Page address: " + clip(url, 160)) }
            if let folder = finderFolder(win, pid: pid) {
                out.append("Folder in this window: \"\(folder)\" (run reads, opens and moves its files by this path)")
            }
        }

        // The focused element: what has the keyboard, its text, the selection and its font.
        if let f = element(app, kAXFocusedUIElementAttribute) {
            let role = string(f, kAXRoleAttribute) ?? ""
            let sub = string(f, kAXSubroleAttribute) ?? ""
            let label = string(f, kAXTitleAttribute) ?? string(f, kAXDescriptionAttribute)
                ?? string(f, kAXPlaceholderValueAttribute) ?? ""
            if sub == "AXSecureTextField" {
                out.append("Focused: a password field")
            } else if ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField"].contains(role) {
                let value = string(f, kAXValueAttribute) ?? ""
                out.append("Focused: \(short(role))\(label.isEmpty ? "" : " \"\(clip(label, 40))\"") with \(value.count) characters"
                           + (value.isEmpty ? " (empty)" : ": \"\(clip(value, 160))\""))
                let selected = string(f, kAXSelectedTextAttribute) ?? ""
                out.append(selected.isEmpty ? "Selected text: none (nothing is highlighted)"
                                            : "Selected text: \"\(clip(selected, 80))\" (\(selected.count) characters)")
                if let range = selectedRange(f) {
                    // Font of the selection, or of the character before the caret.
                    var probe = range
                    if probe.length == 0 { probe = CFRange(location: max(0, range.location - 1), length: value.isEmpty ? 0 : 1) }
                    if probe.length > 0, let font = fontName(f, probe) {
                        let n = font.lowercased()
                        let bold = n.contains("bold") || n.contains("black") || n.contains("heavy") || n.contains("semibold")
                        let italic = n.contains("italic") || n.contains("oblique")
                        out.append("Font \(range.length > 0 ? "of the selected text" : "at the cursor"): \(font) — bold: \(bold ? "yes" : "no"), italic: \(italic ? "yes" : "no")")
                    }
                }
            } else if !role.isEmpty {
                out.append("Focused: \(short(role))" + (label.isEmpty ? "" : " \"\(clip(label, 60))\""))
            }
        }

        // Text fields of the window with their labels (To:, Cc:, Subject:, search…) and the
        // selected rows of a list (Finder files).
        if let win = window {
            var fields: [String] = []
            var rows: [String] = []
            var budget = 400
            walk(win, depth: 0, budget: &budget, fields: &fields, rows: &rows, deadline: nowMillis() + 60)
            if !fields.isEmpty { out.append("Fields in the window: " + fields.prefix(6).joined(separator: "; ")) }
            if !rows.isEmpty { out.append("Selected in the list: " + rows.prefix(8).joined(separator: ", ")) }
        }
        Log.debug("app facts for pid \(pid): \(out.count) lines in \(Int(nowMillis() - t0)) ms", "control")
        return out
    }

    /// The folder a Finder window shows, as run writes it ("$HOME/Lease"). Finder doesn't say, but
    /// its first file does. (22 Dec 2026: "what does my lease say", with the lease's folder open:
    /// without the path the model searched the whole home folder for it.)
    private static func finderFolder(_ win: AXUIElement, pid: pid_t) -> String? {
        guard NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.finder" else { return nil }
        var level = [win]
        var budget = 60
        let end = nowMillis() + 40
        while !level.isEmpty {
            var next: [AXUIElement] = []
            for e in level {
                budget -= 1
                guard budget > 0, nowMillis() < end else { return nil }
                var v: CFTypeRef?
                if AXUIElementCopyAttributeValue(e, kAXURLAttribute as CFString, &v) == .success, let u = v as? NSURL,
                   let path = u.filePathURL?.deletingLastPathComponent().path {
                    let home = NSHomeDirectory()
                    return path == home ? "$HOME" : path.hasPrefix(home + "/") ? "$HOME" + path.dropFirst(home.count) : path
                }
                // The files only, not the sidebar's favourites.
                if string(e, kAXDescriptionAttribute) == "sidebar" || string(e, kAXIdentifierAttribute) == "_NS:8" { continue }
                next += (elements(e, kAXChildrenAttribute as String) ?? []).prefix(8)
            }
            level = next
        }
        return nil
    }

    /// A text input (field, area, combo box, search field) has the keyboard focus in that app.
    static func focusedIsText(pid: pid_t) -> Bool {
        guard pid > 0, AXIsProcessTrusted() else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        guard let f = element(app, kAXFocusedUIElementAttribute) else { return false }
        let role = string(f, kAXRoleAttribute) ?? ""
        return ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField"].contains(role)
            && (string(f, kAXSubroleAttribute) ?? "") != "AXSecureTextField"
    }

    /// The focused text input itself (not a password field), or nil.
    static func focusedTextElement(pid: pid_t) -> AXUIElement? {
        guard focusedIsText(pid: pid) else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        return element(app, kAXFocusedUIElementAttribute)
    }

    /// The text of the focused text input, or nil (none focused, a password field, unreadable).
    static func focusedValue(pid: pid_t) -> String? {
        guard focusedIsText(pid: pid) else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        guard let f = element(app, kAXFocusedUIElementAttribute) else { return nil }
        return string(f, kAXValueAttribute)
    }

    /// Selects all the text of the focused text input, so typing replaces it (AXSelectedTextRange;
    /// a select-all key went to the page's menu in Safari and the new words landed after the old
    /// ones). true when the field is empty or its whole text is selected now.
    static func selectAllInFocused(pid: pid_t) -> Bool {
        guard focusedIsText(pid: pid) else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        guard let f = element(app, kAXFocusedUIElementAttribute) else { return false }
        let v = string(f, kAXValueAttribute) ?? ""
        let length = (v as NSString).length
        if length == 0 { return true }
        var r = CFRange(location: 0, length: length)
        guard let range = AXValueCreate(.cfRange, &r) else { return false }
        AXUIElementSetAttributeValue(f, kAXSelectedTextRangeAttribute as CFString, range)
        usleep(30_000)
        let selected = string(f, kAXSelectedTextAttribute) ?? ""
        return (selected as NSString).length == length
    }

    /// The focused field's text once it equals `want` (polled every 50 ms up to `seconds`: a web
    /// field can show the new text a moment after the keys), else the last text read.
    static func focusedValue(pid: pid_t, waitingFor want: String, seconds: Double = 0.4) -> String? {
        let end = Date().addingTimeInterval(seconds)
        var last = focusedValue(pid: pid)
        while let v = last, !TextMatch.same(v, want), Date() < end {
            usleep(50_000)
            last = focusedValue(pid: pid)
        }
        return last
    }

    static func collapse(_ s: String) -> String {
        return s.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    // MARK: - Walk

    private static func walk(_ el: AXUIElement, depth: Int, budget: inout Int, fields: inout [String],
                             rows: inout [String], deadline: Double) {
        guard depth < 8, budget > 0, nowMillis() < deadline else { return }
        budget -= 1
        let role = string(el, kAXRoleAttribute) ?? ""
        if ["AXTextField", "AXComboBox", "AXSearchField"].contains(role), fields.count < 6,
           (string(el, kAXSubroleAttribute) ?? "") != "AXSecureTextField" {
            let label = titleOf(el)
            let value = string(el, kAXValueAttribute) ?? ""
            if !label.isEmpty || !value.isEmpty {
                fields.append("\(label.isEmpty ? short(role) : label) = \"\(clip(value, 60))\"")
            }
        }
        if (role == "AXOutline" || role == "AXTable" || role == "AXList"), rows.isEmpty,
           let selected = elements(el, kAXSelectedRowsAttribute) ?? elements(el, kAXSelectedChildrenAttribute) {
            for r in selected.prefix(8) { rows.append("\"\(clip(rowName(r), 50))\"") }
        }
        guard let kids = elements(el, kAXChildrenAttribute) else { return }
        for k in kids.prefix(60) {
            walk(k, depth: depth + 1, budget: &budget, fields: &fields, rows: &rows, deadline: deadline)
            if budget <= 0 || nowMillis() >= deadline { return }
        }
    }

    /// The URL of the first web area in the window (breadth first, ≤ 6 levels, ≤ 80 nodes, ≤ 25 ms).
    private static func pageAddress(_ win: AXUIElement) -> String? {
        let deadline = nowMillis() + 25
        var queue: [(AXUIElement, Int)] = [(win, 0)]
        var head = 0
        while head < queue.count, head < 80, nowMillis() < deadline {
            let (el, depth) = queue[head]
            head += 1
            if string(el, kAXRoleAttribute) == "AXWebArea" {
                if let u = value(el, "AXURL") {
                    if let url = u as? URL { return url.absoluteString }
                    if CFGetTypeID(u) == CFURLGetTypeID() { return (u as! CFURL as URL).absoluteString }
                    if let s = u as? String, !s.isEmpty { return s }
                }
                return nil
            }
            guard depth < 6, let kids = elements(el, kAXChildrenAttribute) else { continue }
            for k in kids.prefix(12) { queue.append((k, depth + 1)) }
        }
        return nil
    }

    private static func titleOf(_ el: AXUIElement) -> String {
        if let t = element(el, kAXTitleUIElementAttribute), let s = string(t, kAXValueAttribute) ?? string(t, kAXTitleAttribute), !s.isEmpty {
            return clip(s.trimmingCharacters(in: CharacterSet(charactersIn: ": ")), 30)
        }
        for a in [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute] {
            if let s = string(el, a), !s.isEmpty { return clip(s, 30) }
        }
        return ""
    }

    private static func rowName(_ row: AXUIElement) -> String {
        if let s = string(row, kAXTitleAttribute) ?? string(row, kAXDescriptionAttribute), !s.isEmpty { return s }
        var budget = 30
        var found = ""
        func look(_ e: AXUIElement, _ d: Int) {
            guard d < 4, budget > 0, found.isEmpty else { return }
            budget -= 1
            let r = string(e, kAXRoleAttribute) ?? ""
            if r == "AXTextField" || r == "AXStaticText", let v = string(e, kAXValueAttribute), !v.isEmpty { found = v; return }
            for k in (elements(e, kAXChildrenAttribute) ?? []).prefix(10) { look(k, d + 1) }
        }
        look(row, 0)
        return found.isEmpty ? "(a row)" : found
    }

    private static func describe(_ container: AXUIElement) -> String {
        var texts: [String] = []
        var buttons: [String] = []
        var budget = 120
        func look(_ e: AXUIElement, _ d: Int) {
            guard d < 6, budget > 0 else { return }
            budget -= 1
            let r = string(e, kAXRoleAttribute) ?? ""
            if r == "AXStaticText", let v = string(e, kAXValueAttribute), !v.isEmpty, texts.count < 3 { texts.append("\"\(clip(v, 80))\"") }
            if r == "AXButton", let t = string(e, kAXTitleAttribute) ?? string(e, kAXDescriptionAttribute), !t.isEmpty, buttons.count < 5 {
                buttons.append(t)
            }
            for k in (elements(e, kAXChildrenAttribute) ?? []).prefix(30) { look(k, d + 1) }
        }
        look(container, 0)
        return (texts.isEmpty ? "" : texts.joined(separator: " ") + " ") + (buttons.isEmpty ? "" : "buttons: " + buttons.joined(separator: ", "))
    }

    // MARK: - AX helpers

    private static func value(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        // The timeout isn't inherited from the app element: set it on every element (a local call),
        // so a busy web view can't hold the main thread for the ~6 s system default.
        AXUIElementSetMessagingTimeout(el, 0.15)
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return nil }
        return v
    }

    private static func string(_ el: AXUIElement, _ name: String) -> String? {
        return value(el, name) as? String
    }

    private static func element(_ el: AXUIElement, _ name: String) -> AXUIElement? {
        guard let v = value(el, name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    private static func elements(_ el: AXUIElement, _ name: String) -> [AXUIElement]? {
        guard let v = value(el, name) as? [AnyObject] else { return nil }
        let out = v.compactMap { o -> AXUIElement? in
            CFGetTypeID(o) == AXUIElementGetTypeID() ? (o as! AXUIElement) : nil
        }
        return out.isEmpty ? nil : out
    }

    private static func selectedRange(_ el: AXUIElement) -> CFRange? {
        guard let v = value(el, kAXSelectedTextRangeAttribute), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var r = CFRange()
        guard AXValueGetValue(v as! AXValue, .cfRange, &r) else { return nil }
        return r
    }

    private static func fontName(_ el: AXUIElement, _ r: CFRange) -> String? {
        var range = r
        guard let rv = AXValueCreate(.cfRange, &range) else { return nil }
        var out: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(el, kAXAttributedStringForRangeParameterizedAttribute as CFString, rv, &out) == .success,
              let s = out as? NSAttributedString, s.length > 0 else { return nil }
        let attrs = s.attributes(at: 0, effectiveRange: nil)
        for key in ["AXFont", "AXFontText"] {
            if let f = attrs[NSAttributedString.Key(key)] as? [String: Any], let name = f["AXFontName"] as? String { return name }
        }
        return nil
    }

    private static func short(_ role: String) -> String {
        switch role {
        case "AXTextArea": return "text area"
        case "AXTextField": return "text field"
        case "AXComboBox": return "combo box"
        case "AXSearchField": return "search field"
        default: return role.hasPrefix("AX") ? String(role.dropFirst(2)).lowercased() : role.lowercased()
        }
    }

    private static func clip(_ s: String, _ n: Int) -> String {
        let one = s.replacingOccurrences(of: "\n", with: " ")
        return one.count > n ? String(one.prefix(n)) + "…" : one
    }
}

public extension ControlModule {
    /// Accessibility calls on elements without their own timeout use this process-wide default
    /// (not the ~6 s system one), from launch on, whether or not a click has set it yet.
    static func setAccessibilityTimeout() {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.25)
    }

    /// Exact facts about the app with that pid (window, sheet, focused field, selection, font,
    /// labelled fields, selected rows), for the model's turn prompt. Read-only, ~10-60 ms.
    static func appFacts(pid: pid_t) -> [String] { AppFacts.read(pid: pid) }
}
