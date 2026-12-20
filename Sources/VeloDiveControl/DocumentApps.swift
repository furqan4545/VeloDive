// Document apps (TextEdit, Pages, Numbers, Keynote, Script Editor, Preview, …) often come up
// showing only their file Open panel, with no document. Then "open TextEdit" + "type …" must
// not type into the panel's file browser (that is what went wrong live). After open/switch
// launches or reopens such an app, AppReadiness waits for its first window; when that is
// an Open panel and no other window exists, this presses the panel's New Document button
// through accessibility, waits (≤ 1.5 s, looking every 25 ms) for the new window and puts
// the keyboard focus in its text area. Generic: an app counts as a document app when its Info.plist names an
// NSDocument class; the panel and its button are found through accessibility.
// Pages, Numbers and Keynote answer New Document with a template (Keynote: theme) chooser,
// not a page. Then the result says "Opened Pages; choose a template." (not verified),
// unless the choice is unambiguous: the selected template is "Blank" and the default button
// is Create, which is pressed (only for a chooser VeloDive brought up or a fresh launch).

import AppKit
import VeloDiveShared

enum DocumentApps {
    private static let lock = NSLock()
    private static var kindCache: [String: Bool] = [:]      // bundle path -> NSDocument-based

    /// An NSDocument-based app (its Info.plist names a document class). Cached per bundle.
    static func isDocumentApp(_ app: NSRunningApplication) -> Bool {
        guard let url = app.bundleURL else { return false }
        lock.lock()
        if let k = kindCache[url.path] { lock.unlock(); return k }
        lock.unlock()
        var result = false
        if let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")),
           let types = info["CFBundleDocumentTypes"] as? [[String: Any]] {
            result = types.contains { $0["NSDocumentClass"] != nil }
        }
        lock.lock(); kindCache[url.path] = result; lock.unlock()
        return result
    }

    struct Win {
        let element: AXUIElement
        let title: String
        let subrole: String
        let identifier: String
        var hasDefaultButton = false
        var hasCancelButton = false
    }

    /// The app's windows. `buttons`: also whether each has a default and a cancel button
    /// (one more read per window; only the chooser apps need it).
    static func windows(_ pid: pid_t, buttons: Bool = false) -> [Win] {
        return AX.elements(AX.app(pid), kAXWindowsAttribute).prefix(12).compactMap { w in
            guard let v = AX.batch(w, [kAXRoleAttribute, kAXTitleAttribute, kAXSubroleAttribute, kAXIdentifierAttribute]).values,
                  AX.stringValue(v[0]) == "AXWindow" else { return nil }
            var win = Win(element: w, title: AX.stringValue(v[1]) ?? "", subrole: AX.stringValue(v[2]) ?? "",
                          identifier: AX.stringValue(v[3]) ?? "")
            // Separate read: an app that fails the whole batch on an unknown name keeps the above.
            if buttons, let b = AX.batch(w, [kAXDefaultButtonAttribute, kAXCancelButtonAttribute]).values {
                win.hasDefaultButton = AX.asElement(b[0]) != nil
                win.hasCancelButton = AX.asElement(b[1]) != nil
            }
            return win
        }
    }

    /// What ensureDocument did about the app's windows.
    enum Outcome: Equatable {
        case made(String)       // a new document window is there: replaces the open message (verified)
        case choose(String)     // the app waits for the user to pick (a template): replaces it, not verified
        case note(String)       // something is in the way: added to the open message, not verified
    }

    /// Apps whose New Document shows a chooser instead of a page, and what it chooses. The
    /// current iWork apps ("Pages Creator Studio" 16 etc.) are com.apple.Pages/Numbers/Keynote;
    /// older ones com.apple.iWork.*. Their chooser (TSApplication's TemplateChooserBottomBarView
    /// nib, read on this Mac) has Create with Return and Cancel with Escape as key equivalents,
    /// so accessibility reports them as the window's default and cancel buttons.
    static let chooserApps: [String: String] = [
        "com.apple.Pages": "template", "com.apple.Numbers": "template", "com.apple.Keynote": "theme",
        "com.apple.iWork.Pages": "template", "com.apple.iWork.Numbers": "template", "com.apple.iWork.Keynote": "theme",
    ]

    /// "template" or "theme" when `w` is a template chooser (iWork's after New Document), else
    /// nil. By its English title ("Choose a Template", "Choose a Theme"); in other languages,
    /// a non-alert window of an iWork app that waits for a choice (a default and a cancel
    /// button: Create / Cancel).
    static func chooserKind(_ w: Win, bundleID: String?) -> String? {
        if isOpenPanel(w) { return nil }
        let t = w.title.lowercased()
        if t.hasPrefix("choose a theme") { return "theme" }
        if t.hasPrefix("choose a template") { return "template" }
        guard let b = bundleID, let kind = chooserApps[b], w.hasDefaultButton, w.hasCancelButton,
              w.subrole != "AXDialog", w.subrole != "AXSystemDialog" else { return nil }
        return kind
    }

    /// NSOpenPanel's window ("open-panel"); its English title is "Open".
    static func isOpenPanel(_ w: Win) -> Bool {
        let id = w.identifier.lowercased()
        return (id.contains("open") && id.hasSuffix("panel")) || (w.identifier.isEmpty && w.title == "Open" && w.subrole != "AXStandardWindow")
    }

    /// For open/switch: when `pid` is a document app showing only its Open panel, makes a new
    /// document; when it shows its template chooser, says so (or picks Blank when that is the
    /// unambiguous choice). nil when nothing needed doing (a window is already there, or the
    /// app is not a document app).
    static func ensureDocument(pid: pid_t, background: Bool, cancelled: () -> Bool) -> Outcome? {
        guard AXIsProcessTrusted(), let app = RunningApps.app(pid) else { return nil }
        let bundleID = app.bundleIdentifier
        let chooserApp = chooserApps[bundleID ?? ""] != nil
        guard chooserApp || isDocumentApp(app) else { return nil }
        let name = RunningApps.name(of: pid)
        let start = nowMillis()
        // 1. The first window (a fresh launch or a reopen shows the panel a moment later).
        var panel: Win?
        while panel == nil {
            let wins = windows(pid, buttons: chooserApp)
            // A document (or other) window is there.
            if wins.contains(where: { !isOpenPanel($0) && chooserKind($0, bundleID: bundleID) == nil }) { return nil }
            // iWork without iCloud Drive starts in its chooser. One that was already up may be
            // the user's choice in progress: Blank is picked only right after a launch.
            if let c = wins.first(where: { chooserKind($0, bundleID: bundleID) != nil }) {
                let fresh = app.launchDate.map { Date().timeIntervalSince($0) < 8 } ?? false
                return chooser(c, pid: pid, name: name, bundleID: bundleID, mayCreate: fresh, background: background,
                               start: start, cancelled: cancelled)
            }
            panel = wins.first(where: isOpenPanel)
            if panel != nil { break }
            if nowMillis() - start > 1200 || cancelled() { return nil }
            usleep(25_000)
        }
        guard let p = panel else { return nil }
        // 2. Its New Document button.
        guard let (button, title) = newDocumentButton(in: p.element, deadline: nowMillis() + 300) else {
            Log.info("\(name) shows its Open panel; no New Document button in it", "control")
            return .note("\(name) is showing its Open panel (no document is open). Open a file there, or press New Document if it has one.")
        }
        let userFront = RunningApps.frontmostPID()
        let err = AX.perform(button, kAXPressAction)
        guard err == .success || err == .cannotComplete else {
            return .note("\(name) is showing its Open panel, and its \(Executor.quoted(title)) button did not respond.")
        }
        // 3. The new window: a document, or (Pages, Numbers, Keynote) the template chooser.
        let pressed = nowMillis()
        var made: Win?
        repeat {
            usleep(25_000)
            made = windows(pid, buttons: chooserApp).first { !isOpenPanel($0) }
        } while made == nil && nowMillis() - pressed < 1500 && !cancelled()
        keepUserFront(userFront, pid: pid, background: background)
        guard let doc = made else {
            return .note("\(name) was showing its Open panel; I pressed \(Executor.quoted(title)), but no new window appeared yet.")
        }
        if chooserKind(doc, bundleID: bundleID) != nil {
            Log.info("\(name): pressed \(title) in its Open panel; it shows its chooser \"\(doc.title)\"", "control")
            return chooser(doc, pid: pid, name: name, bundleID: bundleID, mayCreate: true, background: background,
                           start: start, cancelled: cancelled)
        }
        focusText(in: doc.element, pid: pid)
        Log.info("\(name): pressed \(title) in its Open panel; new window \"\(doc.title)\" in \(Int(nowMillis() - start)) ms", "control")
        let shown = doc.title.isEmpty ? "" : " (\(Executor.quoted(doc.title)))"
        return .made("Opened \(name) with a new document\(shown)\(background ? " in the background" : "").")
    }

    /// In the background the user's app stays in front.
    private static func keepUserFront(_ userFront: pid_t?, pid: pid_t, background: Bool) {
        if background, let u = userFront, u != pid, RunningApps.frontmostPID() == pid { _ = RunningApps.activate(u, wait: 0.4) }
    }

    /// The app shows its template chooser, not a page. Presses Create only when the choice is
    /// unambiguous (blankChoice) and `mayCreate`; otherwise the user has to choose.
    private static func chooser(_ w: Win, pid: pid_t, name: String, bundleID: String?, mayCreate: Bool, background: Bool,
                                start: Double, cancelled: () -> Bool) -> Outcome {
        let kind = chooserKind(w, bundleID: bundleID) ?? "template"
        let bg = background ? " in the background" : ""
        if mayCreate, let (create, title) = blankChoice(in: w.element, deadline: nowMillis() + 300) {
            let userFront = RunningApps.frontmostPID()
            let err = AX.perform(create, kAXPressAction)
            if err == .success || err == .cannotComplete {
                let pressed = nowMillis()
                var doc: Win?
                repeat {
                    usleep(25_000)
                    doc = windows(pid, buttons: chooserApps[bundleID ?? ""] != nil).first {
                        !isOpenPanel($0) && chooserKind($0, bundleID: bundleID) == nil
                    }
                } while doc == nil && nowMillis() - pressed < 1500 && !cancelled()
                keepUserFront(userFront, pid: pid, background: background)
                guard let d = doc else {
                    return .choose("Opened \(name)\(bg); I chose the Blank \(kind), but no document window appeared yet.")
                }
                focusText(in: d.element, pid: pid)
                Log.info("\(name): pressed \(title) for the Blank \(kind); new window \"\(d.title)\" in \(Int(nowMillis() - start)) ms", "control")
                let shown = d.title.isEmpty ? "" : " (\(Executor.quoted(d.title)))"
                return .made("Opened \(name) with a new blank document\(shown)\(bg).")
            }
        }
        Log.info("\(name) shows its \(kind) chooser (\"\(w.title)\"); the user has to choose", "control")
        return .choose("Opened \(name)\(bg); choose a \(kind).")
    }

    /// The chooser's Create button, only when the choice is unambiguous: the window's default
    /// button is "Create" (or "Choose") and enabled, and the selected item is the "Blank"
    /// template. English names only: anything else is left to the user.
    static func blankChoice(in window: AXUIElement, deadline: Double) -> (AXUIElement, String)? {
        guard let b = AX.element(window, kAXDefaultButtonAttribute),
              let v = AX.batch(b, [kAXTitleAttribute, kAXEnabledAttribute]).values,
              let title = AX.stringValue(v[0]), ["create", "choose"].contains(title.lowercased()),
              (v[1] as? Bool) != false else { return nil }
        return selectedLabels(in: window, deadline: deadline).contains("blank") ? (b, title) : nil
    }

    /// The names (lowercased) of the selected items under `root`: elements whose AXSelected
    /// is true and the AXSelectedChildren of lists and collections. Breadth first, at most
    /// 400 elements, until `deadline`.
    static func selectedLabels(in root: AXUIElement, deadline: Double) -> Set<String> {
        var queue: [AXUIElement] = [root]
        var head = 0
        var selected: [AXUIElement] = []
        while head < queue.count, head < 400, nowMillis() < deadline {
            let e = queue[head]
            head += 1
            guard let v = AX.batch(e, [kAXSelectedAttribute, kAXSelectedChildrenAttribute, kAXChildrenAttribute],
                                   timeout: AX.readTimeout).values else { continue }
            if (v[0] as? Bool) == true { selected.append(e) }
            selected.append(contentsOf: AX.asElements(v[1]).prefix(8))
            queue.append(contentsOf: AX.asElements(v[2]).prefix(80))
        }
        var labels = Set<String>()
        for e in selected.prefix(16) {
            if let l = itemLabel(e) { labels.insert(l.lowercased()) }
        }
        return labels
    }

    /// An item's name: its own title, description or text value, else the first one inside
    /// it (two levels down: a template is often a picture with its name under it).
    static func itemLabel(_ e: AXUIElement, depth: Int = 0) -> String? {
        guard let v = AX.batch(e, [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXChildrenAttribute],
                               timeout: AX.readTimeout).values else { return nil }
        for slot in v.prefix(3) {
            guard let s = slot, s is String || s is NSAttributedString,
                  let text = AX.stringValue(s)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { continue }
            return text
        }
        guard depth < 2 else { return nil }
        for c in AX.asElements(v[3]).prefix(6) {
            if let l = itemLabel(c, depth: depth + 1) { return l }
        }
        return nil
    }

    /// The panel's New Document button: by title or identifier; in another language, the
    /// left-most button of the panel's bottom row ([New Document] [Show Options] … [Cancel] [Open]).
    static func newDocumentButton(in panel: AXUIElement, deadline: Double) -> (AXUIElement, String)? {
        var queue: [AXUIElement] = [panel]
        var head = 0
        var buttons: [(AXUIElement, String, CGRect)] = []
        while head < queue.count, head < 600, nowMillis() < deadline {
            let e = queue[head]
            head += 1
            guard let v = AX.batch(e, [kAXRoleAttribute, kAXTitleAttribute, kAXIdentifierAttribute, kAXPositionAttribute,
                                       kAXSizeAttribute, kAXChildrenAttribute], timeout: AX.readTimeout).values else { continue }
            if AX.stringValue(v[0]) == "AXButton" {
                let title = AX.stringValue(v[1]) ?? ""
                let ident = (AX.stringValue(v[2]) ?? "").lowercased().replacingOccurrences(of: "_", with: "")
                if title.lowercased() == "new document" || ident.contains("newdocument") { return (e, title.isEmpty ? "New Document" : title) }
                if !title.isEmpty, let f = AX.frame(position: v[3], size: v[4]) { buttons.append((e, title, f)) }
                continue
            }
            queue.append(contentsOf: AX.asElements(v[5]).prefix(60))
        }
        // English panel without one (Preview): nothing to press.
        if buttons.contains(where: { $0.1 == "Cancel" || $0.1 == "Open" }) { return nil }
        guard let pf = AX.frame(panel), let rowY = buttons.map({ $0.2.midY }).max() else { return nil }
        let row = buttons.filter { abs($0.2.midY - rowY) < 6 }.sorted { $0.2.minX < $1.2.minX }
        guard row.count >= 3, let first = row.first, first.2.midX < pf.midX else { return nil }
        return (first.0, first.1)
    }

    /// Keyboard focus into the new window's text area when it is not in a text input already.
    static func focusText(in window: AXUIElement, pid: pid_t) {
        if let f = AX.element(AX.app(pid), kAXFocusedUIElementAttribute),
           let v = AX.batch(f, [kAXRoleAttribute, kAXSubroleAttribute]).values,
           AXRoles.isTextInput(role: AX.stringValue(v[0]) ?? "", subrole: AX.stringValue(v[1]) ?? "") { return }
        var queue: [AXUIElement] = [window]
        var head = 0
        let deadline = nowMillis() + 150
        while head < queue.count, head < 200, nowMillis() < deadline {
            let e = queue[head]
            head += 1
            guard let v = AX.batch(e, [kAXRoleAttribute, kAXChildrenAttribute], timeout: AX.readTimeout).values else { continue }
            if AX.stringValue(v[0]) == "AXTextArea" {
                AX.set(e, kAXFocusedAttribute, kCFBooleanTrue)
                return
            }
            queue.append(contentsOf: AX.asElements(v[1]).prefix(40))
        }
    }
}
