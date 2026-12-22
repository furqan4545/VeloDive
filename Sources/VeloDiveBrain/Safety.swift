// Deterministic safety rules (no model): docs/ARCHITECTURE.md › Safety.
//  - Never send: lock screen, log out, Force Quit, power/eject chords. Refused for everyone.
//  - Ask first (only for planner-written actions, when confirmRisky is on): pressing or
//    clicking (not right-clicking: that only opens a menu) an element whose label has a risk
//    word; ⌘⌫, ⇧⌘⌫, ⌘Q, Mail's ⇧⌘D; Return or a typed line ending in a newline in a terminal
//    app, a chat compose field, or a messaging app where focus is unknown (in an email app
//    Return never sends; ⌘Return still asks); Delete/Forward Delete outside a text field.
//    Questions about a message name the open chat ("chat with “Mom”"). And opening something that runs
//    or installs when it is opened (RunsCode), never an app, a folder or a document.
//  - With the setting off, a request that has a file's own words in it (AgentRun.alwaysAsk) still asks before
//    it sends, pays, deletes, or opens something that runs or an address the person didn't say. Not before
//    every command line, and not before it quits an app.
//  - What the user said explicitly runs without asking (except never-send).
// Risk-word list and the "_" as space trick adapted from Freefall (MIT): src/freefall/decide/local.py

import Foundation
import CoreGraphics
import VeloDiveShared

enum SafetyVerdict: Equatable {
    case allow
    case confirm(String)   // the question for the user, in plain words
    case deny(String)      // why it was refused
}

enum Safety {
    /// Chords that are never sent (subset match, so ⌥⇧⌘Q is caught by ⇧⌘Q).
    static let neverSend: [Set<String>] = [
        ["ctrl", "cmd", "q"],          // lock screen
        ["shift", "cmd", "q"],         // log out
        ["option", "cmd", "esc"],      // Force Quit window
    ]
    /// Keys that, with any modifier, sleep, restart or shut down the Mac.
    static let powerKeys: Set<String> = ["power", "eject"]

    static let askChords: [Set<String>] = [
        ["cmd", "delete"],             // move to Trash / delete
        ["cmd", "shift", "delete"],    // empty Trash
        ["cmd", "q"],                  // quit the app
    ]

    /// Shortcuts that send in one app only (bundle id -> chords).
    static let appSendChords: [String: [Set<String>]] = [
        "com.apple.mail": [["cmd", "shift", "d"]],   // Message › Send
    ]

    // "clear" is risky (Clear History…), but not a search field's "Clear text" button.
    static let riskWords = Rx(#"\b((?:un)?send|delete|remove|erase|trash|buy|purchase|pay|payment|order|checkout|check out|transfer|submit|post|publish|tweet|sign out|log out|logout|signout|uninstall|empty|format|reset|discard|don['’]?t save|replace|overwrite|clear(?!\s+(?:text|search|field|filter|filters|selection|input|query))|revert|leave|block|deactivate)\b"#)

    static let terminalBundles: Set<String> = [
        "com.apple.terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.warp-stable",
        "dev.warp.warp", "com.github.wez.wezterm", "org.alacritty", "io.alacritty", "net.kovidgoyal.kitty",
    ]
    static let messageBundles: Set<String> = [
        "com.apple.mail", "com.apple.mobilesms", "com.apple.ichat", "com.tinyspeck.slackmacgap",
        "net.whatsapp.whatsapp", "desktop.whatsapp", "com.hnc.discord", "ru.keepcoder.telegram",
        "org.telegram.desktop", "com.microsoft.teams", "com.microsoft.teams2", "com.microsoft.outlook",
        "com.facebook.archon", "org.whispersystems.signal-desktop", "com.readdle.smartemail-mac",
        "com.superhuman.electron", "com.google.chrome.app.gmail", "com.apple.facetime",
    ]
    private static let composeWords = Rx(#"\b(message|compose|reply|chat|comment|tweet|post|what's happening|email body|write a|type a|send a)\b"#)

    /// The verdict for one action. `fromUser` = the user said it (instant command).
    /// `snapshot` is the element table the action refers to, with focus as it stands now:
    /// the agent marks the element it typed into as focused, and clears every focus flag
    /// when focus may have moved (after pressing a button or a key) - "focus unknown".
    /// `fileWords`: words from inside a file are in this request. `said`: all the person said, for the
    /// addresses that are theirs.
    static func check(_ action: Action, snapshot: ScreenSnapshot?, fromUser: Bool,
                      confirmRisky: Bool, fileWords: Bool = false, said: String = "") -> SafetyVerdict {
        if case .key(let combo) = action, let why = neverSendReason(combo) { return .deny(why) }
        if case .shell(let command) = action, let why = ShellGuard.refusal(command) { return .deny(why) }
        if fromUser || !confirmRisky && !fileWords { return .allow }
        if !confirmRisky {
            switch action {
            case .shell(let command) where !ShellGuard.deletes(command): return .allow
            case .quit: return .allow
            case .key(let combo) where KeyCombo.parts(combo).contains("q"): return .allow
            default: break
            }
        }
        if case .shell(let command) = action {
            // Long lines: the start, the end and every program in it, so nothing runs unseen.
            let one = command.replacingOccurrences(of: "\n", with: " ")
            if one.count <= 220 { return .confirm("Run this command? \(one)") }
            let programs = Array(Set(ShellGuard.programsIn(command))).sorted().joined(separator: ", ")
            return .confirm("Run this command (\(programs))? \(one.prefix(120)) … \(one.suffix(80))")
        }

        switch action {
        case .key(let combo):
            let keys = KeyCombo.parts(combo)
            if askChords.contains(where: { $0.isSubset(of: keys) }) {
                if keys.contains("q") { return .confirm("Quit \(appName(snapshot))?") }
                return .confirm("Press \(pretty(combo)) in \(appName(snapshot))? It deletes things.")
            }
            if let b = snapshot?.bundleID?.lowercased(), let chords = appSendChords[b], chords.contains(keys) {
                return .confirm("Press \(pretty(combo)) in \(appName(snapshot))? It sends the message.")
            }
            // An address written into the browser's address bar opens like any other.
            if keys == ["enter"], fileWords, let a = focused(snapshot), isAddressBar(a, snapshot),
               case .confirm(let q) = opening(a.value ?? "", fileWords: true, said: said) { return .confirm(q) }
            // Return or Space on a button that has the focus presses it (Tab from an email's text goes to Send).
            if keys == ["enter"] || keys == ["cmd", "enter"] || keys == ["space"], let f = focused(snapshot),
               ["button", "menuitem", "link"].contains(where: { f.role.lowercased().contains($0) }),
               case .confirm(let q) = named(f.title, role: f.role, snapshot) { return .confirm(q) }
            if keys == ["enter"] || keys == ["cmd", "enter"] {
                if isTerminal(snapshot) { return .confirm("Press Return in \(appName(snapshot))? It runs the command.") }
                // In an email app Return only confirms an address or starts a new line; ⌘Return
                // (Outlook, Spark) and ⇧⌘D (Mail) or the Send button send.
                if keys == ["enter"], isEmailApp(snapshot) { return .allow }
                if let f = focusedCompose(snapshot) {
                    return .confirm("Press Return in “\(f)”\(conversation(snapshot))? It may send a message.")
                }
                // A messaging app where focus may have moved (e.g. after pressing Reply):
                // Return could send. A known search field or list is fine (Freefall #2048:
                // never ask on every Return). ⌘Return sends in web mail and chats too (Gmail).
                // Also from its Subject and To fields; and plain Return may be on a Send button after a Tab.
                let browser = InstantPhrases.browsers.contains(snapshot?.bundleID?.lowercased() ?? "")
                let f = focused(snapshot)
                let web = browser && (keys.contains("cmd")
                    ? f.map { isTextInput($0.role) && !$0.role.lowercased().contains("search") && !$0.title.lowercased().contains("address and search") } ?? true
                    : f == nil && snapshot?.elements.contains { $0.role.contains("button") && $0.enabled && $0.title.lowercased().hasPrefix("send") } == true)
                if web || isMessageApp(snapshot) && f == nil {
                    return .confirm("Press Return in \(appName(snapshot))\(conversation(snapshot))? It may send a message.")
                }
            }
            // Delete / Forward Delete outside a text field deletes the selected item
            // (a mail, a note, a file), with or without modifiers.
            if keys.contains("delete") || keys.contains("forwarddelete") {
                if let f = focused(snapshot), isTextInput(f.role) { return .allow }
                return .confirm("Delete the selected item in \(appName(snapshot))?")
            }
            return .allow
        case .press(let n):
            return elementCheck(snapshot?.element(n), snapshot)
        case .click(let point, let button, let count):
            // A right-click only opens a menu; the item picked from it is checked then
            // ("empty the trash": right-clicking the Trash itself is not the risky step).
            if button == .right && count == 1 { return .allow }
            if case .global(let x, let y) = point, let s = snapshot {
                return elementCheck(element(at: CGPoint(x: x, y: y), in: s), s)
            }
            return .allow
        case .drag(let pts, _):
            // Dropping onto the Trash (or a Delete target) deletes: ask, like the key that deletes.
            if case .global(let x, let y)? = pts.last, let s = snapshot, let el = element(at: CGPoint(x: x, y: y), in: s) {
                let t = el.title.lowercased()
                if t.contains("trash") || t == "bin" || t.contains("delete") { return .confirm("Drag onto “\(el.title)” in \(appName(snapshot))? It deletes things.") }
            }
            return .allow
        case .typeInto(let n, let text):
            let el = snapshot?.element(n)
            if text.hasSuffix("\n"), fileWords, let e = el, isAddressBar(e, snapshot),
               case .confirm(let q) = opening(text, fileWords: true, said: said) { return .confirm(q) }
            if el?.isSecure == true { return .confirm("Type into the password field “\(el?.title ?? "")”?") }
            if text.hasSuffix("\n") && !isEmailApp(snapshot) {
                if isTerminal(snapshot) { return .confirm("Type and run a command in \(appName(snapshot))?") }
                if let e = el, isComposeField(e, snapshot) { return .confirm("Type and send in “\(e.title)”\(conversation(snapshot))?") }
            }
            return .allow
        case .type(let text):
            if text.hasSuffix("\n"), fileWords, let f = focused(snapshot), isAddressBar(f, snapshot),
               case .confirm(let q) = opening(text, fileWords: true, said: said) { return .confirm(q) }
            if text.hasSuffix("\n") && !isEmailApp(snapshot) {
                if isTerminal(snapshot) { return .confirm("Type and run a command in \(appName(snapshot))?") }
                if let f = focusedCompose(snapshot) { return .confirm("Type and send in “\(f)”\(conversation(snapshot))?") }
                if isMessageApp(snapshot), focused(snapshot) == nil {
                    return .confirm("Type and send in \(appName(snapshot))\(conversation(snapshot))?")
                }
            }
            if let f = snapshot?.elements.first(where: { $0.focused }), f.isSecure {
                return .confirm("Type into the password field “\(f.title)”?")
            }
            return .allow
        case .quit(let app):
            return .confirm("Quit \(app)?")
        case .open(let target):
            return opening(target, fileWords: fileWords, said: said)
        default:
            return .allow
        }
    }

    // MARK: - Opening

    /// `target` as the model wrote it, read the way it will be opened (AppLauncher.resolve).
    private static func opening(_ target: String, fileWords: Bool, said: String) -> SafetyVerdict {
        var t = target.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’`.,!?"))
        for v in ["${HOME}", "$HOME"] where t == v || t.hasPrefix(v + "/") { t = "~" + t.dropFirst(v.count) }
        if t.hasPrefix("/") || t.hasPrefix("~") { return openingFile(((t as NSString).expandingTildeInPath as NSString).standardizingPath) }
        if AppIndex.shared.exactAppName(for: t) != nil || t.lowercased().hasSuffix(".app") && AppIndex.shared.exactAppName(for: String(t.dropLast(4))) != nil { return .allow }
        // A letter can say "open this page", and an address can carry what the letter says to someone.
        if t.lowercased().hasPrefix("mailto:") || isOwnMail(t) {
            let to = EmailLink.recipients(t)          // cc and bcc too
            guard fileWords, !to.allSatisfy({ isTheirs(t, site: $0, said: said) }) else { return .allow }
            return .confirm("Write an email to \(to.joined(separator: ", "))?")
        }
        if let site = address(t) {
            return !fileWords || isTheirs(t, site: site, said: said) ? .allow : .confirm("Open \(PlannerPrompt.clip(t, 160))?")
        }
        // "tidy up.command": a file by its name, in one of the usual folders.
        for folder in ["Desktop", "Documents", "Downloads"] where t.contains(".") && !t.contains("/") {
            let path = NSHomeDirectory() + "/" + folder + "/" + t
            if FileManager.default.fileExists(atPath: path) { return openingFile(path) }
        }
        return .allow
    }

    private static func openingFile(_ path: String) -> SafetyVerdict {
        // The apps the person installed are theirs to open.
        let apps = ["/Applications/", "/System/Applications/", "/System/Library/", NSHomeDirectory() + "/Applications/"]
        if path.hasSuffix(".app"), apps.contains(where: { path.hasPrefix($0) }) { return .allow }
        guard RunsCode.mayRun(path: path) else { return .allow }
        return .confirm("“\((path as NSString).lastPathComponent)” runs something when it is opened. Open it?")
    }

    /// The person's own mail on the web: nothing leaves it before Send, which asks. An empty new email is
    /// like opening Mail; one already addressed is looked at like any mail address.
    private static func isOwnMail(_ t: String) -> Bool {
        guard let u = URLComponents(string: t.contains("://") ? t : "https://" + t), u.user == nil, ["https", nil].contains(u.scheme?.lowercased()) else { return false }
        switch u.host?.lowercased() {
        case "mail.google.com", "mail.yahoo.com", "mail.proton.me": return true
        case "outlook.live.com", "outlook.office.com", "outlook.office365.com": return u.path.lowercased().hasPrefix("/mail") || u.path.count < 2
        case "www.icloud.com", "icloud.com": return u.path.lowercased().hasPrefix("/mail")
        default: return false
        }
    }

    /// The site a web address leads to ("acme.example"); nil for anything else.
    private static func address(_ t: String) -> String? {
        let l = t.lowercased()
        guard !l.contains(" ") else { return nil }
        let scheme = ["https://", "http://"].first { l.hasPrefix($0) }
        // "https://acme.example@evil.example" leads to the second one.
        let whole = l.dropFirst(scheme?.count ?? 0).prefix { !"/?#".contains($0) }
        let host = whole.split(separator: "@").last?.prefix { $0 != ":" } ?? ""
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard scheme != nil || parts.count > 1 && !parts.contains("") && parts.last!.count > 1 && parts.last!.allSatisfy({ $0.isLetter }) else { return nil }
        return String(host.hasPrefix("www.") ? host.dropFirst(4) : host)
    }

    /// The person said this address or named its site, or it is only the front page of a site everyone knows
    /// ("write to them" opens Gmail).
    private static func isTheirs(_ t: String, site: String, said: String) -> Bool {
        let words = said.lowercased()
        // As it is said aloud: "pay at acme dot example".
        let written = words.replacingOccurrences(of: " dot ", with: ".").replacingOccurrences(of: " at ", with: "@")
        let whole = #"(?<![\w.@-])(?:www\.)?"# + NSRegularExpression.escapedPattern(for: site.lowercased()) + #"(?![\w@-]|\.\w)"#
        if [words, written].contains(where: { $0.range(of: whole, options: .regularExpression) != nil }) { return true }
        return KnownSites.all.contains { s in
            guard let home = address(s.home), site == home || site.hasSuffix("." + home) || s.names.contains(where: { $0 + ".com" == site }) else { return false }
            let front = URL(string: t.contains("://") ? t : "https://" + t).map { ["", "/"].contains($0.path) && $0.query == nil && $0.fragment == nil } ?? false
            return front || s.names.contains { words.range(of: #"\b"# + NSRegularExpression.escapedPattern(for: $0) + #"\b"#, options: .regularExpression) != nil }
        }
    }

    /// The field for addresses in a browser's own window.
    private static func isAddressBar(_ e: UIElement, _ s: ScreenSnapshot?) -> Bool {
        let name = e.title.lowercased()
        guard InstantPhrases.browsers.contains(s?.bundleID?.lowercased() ?? ""), isTextInput(e.role) else { return false }
        return name.contains("address") && !name.contains("mail") || name.contains("smart search")
    }

    /// Why a chord is never sent, or nil when it's fine.
    static func neverSendReason(_ combo: String) -> String? {
        let keys = KeyCombo.parts(combo)
        if neverSend.contains(where: { $0.isSubset(of: keys) }) || !keys.isDisjoint(with: powerKeys) {
            return "VeloDive never presses \(pretty(combo)): it locks the screen, logs out, force quits or turns off the Mac."
        }
        return nil
    }

    /// True when a label contains a risk word. "_" counts as a space (send_button).
    static func isRisky(_ label: String) -> Bool {
        let t = label.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
        return riskWords.matches(t.lowercased())
    }

    /// Labels that only name a place (Finder's sidebar row, the Dock icon, a mailbox): clicking one
    /// opens it. "Move to Trash", "Empty Trash" and a button or link named Trash still ask.
    private static let placeNames: Set<String> = ["trash", "bin", "deleted items", "recently deleted"]
    private static let placeRoles: Set<String> = ["row", "cell", "text", "statictext", "dockitem", "group", "image", "outline"]

    private static func elementCheck(_ el: UIElement?, _ s: ScreenSnapshot?) -> SafetyVerdict {
        guard let e = el else { return .allow }
        return named(e.title, role: e.role, s)
    }

    /// Pressing or clicking a control with this name.
    static func named(_ title: String, role: String, _ s: ScreenSnapshot?) -> SafetyVerdict {
        let label = title.trimmingCharacters(in: .whitespaces)
        if placeNames.contains(label.lowercased()), placeRoles.contains(role.lowercased()) { return .allow }
        // A headline that has such a word in it ("How to delete a page in Word") opens something. Short
        // ones still ask: a page's own commands can be links ("Yes, delete my account").
        let said = label.split(separator: " ")
        if ["link", "row", "cell", "heading"].contains(role.lowercased()), said.count > 5, !isRisky(String(said[0])) { return .allow }
        if isRisky(label) {
            return .confirm("Press “\(label)” in \(appName(s))\(conversation(s))?")
        }
        return .allow
    }

    /// " (chat with “Mom”)": in a chat app, the open conversation (its window title), so the
    /// user sees who a message would go to before saying yes. "" for email apps (their window
    /// title is a subject), elsewhere, or when unknown.
    static func conversation(_ s: ScreenSnapshot?) -> String {
        guard let s = s, isMessageApp(s), let b = s.bundleID?.lowercased(), !emailBundles.contains(b),
              let raw = s.windowTitle?.trimmingCharacters(in: .whitespaces), !raw.isEmpty,
              raw.caseInsensitiveCompare(s.appName) != .orderedSame else { return "" }
        let t = raw.replacingOccurrences(of: "\n", with: " ")
        return " (chat with “\(t)”)"
    }

    static func isEmailApp(_ s: ScreenSnapshot?) -> Bool {
        guard let b = s?.bundleID?.lowercased() else { return false }
        return emailBundles.contains(b)
    }

    static let emailBundles: Set<String> = [
        "com.apple.mail", "com.microsoft.outlook", "com.readdle.smartemail-mac", "com.superhuman.electron",
        "com.google.chrome.app.gmail",
    ]

    /// The smallest element whose frame contains the point.
    static func element(at p: CGPoint, in s: ScreenSnapshot) -> UIElement? {
        return s.elements.filter { $0.frame.contains(p) && $0.frame.width > 0 }
            .min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    }

    static func isTerminal(_ s: ScreenSnapshot?) -> Bool {
        guard let b = s?.bundleID?.lowercased() else { return false }
        return terminalBundles.contains(b)
    }

    static func isMessageApp(_ s: ScreenSnapshot?) -> Bool {
        guard let b = s?.bundleID?.lowercased() else { return false }
        return messageBundles.contains(b)
    }

    private static func focused(_ s: ScreenSnapshot?) -> UIElement? {
        return s?.elements.first(where: { $0.focused })
    }

    /// Roles that take typed text (not static text or a web area).
    static func isTextInput(_ role: String) -> Bool {
        let r = role.lowercased()
        if r == "text" || r == "statictext" || r.contains("webarea") { return false }
        return r.contains("text") || r.contains("field") || r.contains("combobox") || r.contains("area")
    }

    /// The title of the focused element when it is a mail/message compose field.
    private static func focusedCompose(_ s: ScreenSnapshot?) -> String? {
        guard let s = s, let f = focused(s) else { return nil }
        return isComposeField(f, s) ? (f.title.isEmpty ? "the message field" : f.title) : nil
    }

    private static func isComposeField(_ e: UIElement, _ s: ScreenSnapshot?) -> Bool {
        let role = e.role.lowercased()
        let texty = role.contains("text") || role.contains("area") || role.contains("field") || role.contains("webarea")
            || role.contains("combobox")
        guard texty, !role.contains("search") else { return false }
        if let b = s?.bundleID?.lowercased(), messageBundles.contains(b) { return true }
        return composeWords.matches(e.title.lowercased())
    }

    private static func appName(_ s: ScreenSnapshot?) -> String {
        guard let n = s?.appName, !n.isEmpty else { return "this app" }
        return n
    }

    /// "cmd+shift+delete" -> "⌘⇧⌫" style for the HUD.
    static func pretty(_ combo: String) -> String {
        let symbols: [String: String] = ["cmd": "⌘", "shift": "⇧", "option": "⌥", "ctrl": "⌃", "delete": "⌫",
                                         "enter": "↩", "esc": "⎋", "tab": "⇥", "forwarddelete": "⌦", "fn": "fn "]
        return combo.split(separator: "+").map { symbols[String($0)] ?? String($0).uppercased() }.joined()
    }
}
