// Short commands, done at once (the user, 22 Dec 2026: "run short jobs with Kinglet … use shortcuts …
// use the cursor when a shortcut fails or can't be used").
//
// "Open a new tab", "make this bold", "zoom in": Control lists what the app in front offers
// (QuickOptions.swift), Kinglet-2B says which line the words mean and how sure it is (about 60 ms, a
// helper on 127.0.0.1 that only scores), and QuickGate, plain code, decides whether that line is done
// now or the whole request goes to the big model as before. Kinglet never decides that itself.
//
// Done in this order: the command's keyboard shortcut, else its menu item or the control itself, and
// the real pointer only when pressing a control changed nothing. When that doesn't work either, the big
// model takes over and is told what was tried.
//
// To the big model, always: several steps, text to write, questions, conditions, words about another
// app, anything that sends, deletes, buys, quits, locks or restarts, commands that only open a dialog
// ("Print…"), and anything Kinglet isn't sure of. No helper, or no answer in time: the big model.

import AppKit
import Foundation
import VeloDiveShared

struct QuickAnswer {
    var best: String
    var raw: Double
    /// How sure, now that the sentence is over. Kinglet learned on words still being spoken and says
    /// "not finished yet" to short ones ("mute"); at the end that answer is taken out and the rest
    /// counts alone (OpenDive's fastcu/eos.py), unless little else is left ("make this look better").
    var p: Double { return finished(raw) }
    func finished(_ score: Double) -> Double {
        let notYet = fixed["@not_yet"] ?? 0
        return raw >= 0.3 && notYet < 0.7 ? min(1, score / (1 - notYet)) : score
    }
    var fixed: [String: Double]      // "@not_yet", "@handoff", "@none"
    var takesText: Bool              // the line needs words of the person's ("Search the web <query>")
    /// The five best lines: a menu command and a button for the same thing share the vote ("zoom in").
    var top: [(id: String, p: Double)] = []
    var millis: Double
}

/// What became of the words: the action to do, or why the big model gets them.
enum QuickVerdict {
    case act(QuickOption, String)    // what to do, and how sure ("0.98")
    case ask(QuickOption, String)    // no big model to pass it to: the person says yes or no
    case pass(String)
}

// MARK: - The rule

enum QuickGate {
    /// How sure Kinglet must be. 78 commands on nine apps (22 Dec 2026): every pick over 0.55 was the
    /// right one, so 0.8 is enough for what one more command puts back (a view, a tab, bold, a page
    /// scrolled). What changes a file or presses a button somebody else named needs 0.95 before the
    /// end-of-sentence correction, unless the words say just that ("save this", "close this tab").
    static let sure = 0.8, verySure = 0.95

    private static func needed(_ o: QuickOption, _ s: QuickScreen) -> Double {
        if o.kind == "element" { return ["tab", "radio button", "checkbox", "switch", "row"].contains(o.detail) ? sure : verySure }
        guard o.kind == "menu" else { return sure }
        let path = o.text.components(separatedBy: " > ")
        guard path[0] == "File" || path[0] == "Edit" || path[0] == s.snapshot.appName else { return sure }
        return path[path.count - 1].hasSuffix("…") || path.count == 2 && (path[1].hasPrefix("New ") || path[1].hasPrefix("Hide ")) ? sure : verySure
    }

    static func words(_ text: String) -> [String] {
        return text.lowercased().replacingOccurrences(of: "’", with: "'")
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'")).inverted)
            .filter { !$0.isEmpty }
    }

    /// Why these words never go to Kinglet, read before anything else; nil = ask it.
    static func skip(_ text: String) -> String? {
        let w = words(text)
        guard let first = w.first else { return "no words" }
        if w.count > 14 { return "a long request" }
        if ["and", "also", "then", "no", "nope", "wait", "actually", "stop", "cancel", "yes", "yeah", "yep", "or", "but"].contains(first) {
            return "goes on from what was said before"
        }
        if ["what", "what's", "whats", "why", "how", "who", "where", "when", "which", "is", "are", "does", "did"].contains(first) {
            return "a question"
        }
        let set = Set(w)
        if !set.isDisjoint(with: ["again", "instead", "same", "before", "those", "them", "earlier", "previously"]) { return "points back at something" }
        if !set.isDisjoint(with: ["if", "unless", "until", "when", "whenever", "every", "each", "except", "without", "don't", "dont",
                                  "not", "never", "later", "tomorrow", "tonight", "after", "remember", "remind"]) {
            return "has a condition"
        }
        return nil
    }

    /// Does the line Kinglet picked really cover the request, and may it be done without asking?
    /// `alone`: Kinglet is the only model. A line that fits but for a word it doesn't cover, or that
    /// Kinglet is only fairly sure of, is then put to the person instead of dropped ("show the files
    /// as a list" is View › as List; "files" isn't in it). Every other rule stays.
    static func decide(_ text: String, _ a: QuickAnswer, _ s: QuickScreen, frontNames: Set<String>, alone: Bool = false) -> QuickVerdict {
        var p = a.p, raw = a.raw, doubt = false
        var sure: String { String(format: "%.2f", p) }
        if let f = a.fixed.filter({ $0.key != "@not_yet" }).max(by: { $0.value < $1.value }), f.value > a.raw {
            return .pass(f.key == "@handoff" ? "more than one press" : "nothing here fits")
        }
        if a.takesText { return .pass("needs words typed (\(a.best))") }
        guard s.complete else { return .pass("the app's list was cut short") }
        let w = words(text), set = Set(w)
        var option: QuickOption
        if a.best.hasPrefix("sys:") {
            guard let o = system(a.best, set) else { return .pass("\(a.best) isn't one for the quick way") }
            if a.best.contains("scroll_to") || a.best.hasSuffix("scroll_top") || a.best.hasSuffix("scroll_bottom"),
               let f = s.snapshot.elements.first(where: { $0.focused })?.role, f.contains("field") || f == "combobox" || f == "textarea" && !(s.snapshot.bundleID ?? "").hasPrefix("com.apple.") {
                return .pass("a text box has the keys")       // Home and End would move in it
            }
            option = o
            // The app's own command says which way it goes ("exit full screen" with only Enter Full Screen there).
            if a.best == "sys:full_screen", let m = s.options.first(where: { $0.kind == "menu"
                && Set(words($0.text.components(separatedBy: " > ").last ?? "")).subtracting(["enter", "exit", "toggle"]) == ["full", "screen"] }) { option = m }
        } else if let o = s.options.first(where: { $0.id == a.best }) {
            option = o
        } else {
            return .pass("\(a.best) isn't on the list any more")
        }
        // Finder's Clean Up only lines up the icons. "Clean up this folder" means sorting what is in it
        // (live 22 Dec 2026: it was "done" in a second, with 18 loose files still there).
        if option.text.hasPrefix("View > Clean Up"), s.snapshot.bundleID == "com.apple.finder", !words(text).contains("icons") {
            return .pass("Finder's Clean Up only lines up icons")
        }
        let browser = InstantPhrases.browsers.contains((s.snapshot.bundleID ?? "").lowercased())
        if option.kind != "app", !(browser && option.kind == "element") {
            // A button and the menu command for the same thing: their scores add up, and the one with a shortcut does it.
            let twin = a.top.filter { t in t.id != a.best }.compactMap { t in s.options.first { $0.id == t.id }.map { ($0, t.p) } }
                .first { sameThing($0.0, option, s) }
            raw += twin?.1 ?? 0
            p = min(1, a.finished(raw))
            if let t = twin?.0, t.hasShortcut { option = t }
        }
        let label = Set(words(option.text)), browserPage = browser && !set.isDisjoint(with: ["page", "tab", "site", "website"])
        let own = Set(words(option.text.components(separatedBy: " > ").last ?? option.text))
        // The words name the command and nothing more ("save this", "print this page"), and leave out
        // nothing that tells it from its neighbours ("close this tab" is not Close Window).
        let undoes = !own.isDisjoint(with: ["undo", "redo"])       // "Undo Typing": apps add what it undoes
        let unsaid = own.subtracting(set).subtracting(smallWords).subtracting(browserPage ? ["page", "tab"] : [])
        let exact = (unsaid.isEmpty || undoes)
            && set.subtracting(label).subtracting(openWords).subtracting(["this", "it", "that", "here", "window", "dialog", "page", "document", "file", "note", "tab"]).isEmpty
        let need = exact ? QuickGate.sure : needed(option, s)
        if need > QuickGate.sure { p = raw }
        if p < need {
            guard alone, p >= 0.55 else { return .pass("not sure enough (\(a.best) \(sure))") }
            doubt = true
        }

        // More than one thing asked ("open Safari and search for cats"), unless that is the command's own name ("Find and Replace").
        let joins: Set<String> = ["and", "then", "plus", "also", "afterwards"]
        if !set.intersection(joins).subtracting(label).isEmpty { return .pass("more than one thing to do") }
        if text.trimmingCharacters(in: CharacterSet(charactersIn: " .,!?")).contains(",") , w.count > 3 { return .pass("more than one thing to do") }
        // A number the command doesn't have ("zoom to 150 percent").
        if w.contains(where: { isNumber($0) && !label.contains($0) && !label.contains(digits[$0] ?? "-") }) { return .pass("has an amount") }

        if option.kind == "app" { return opensOnly(w, option) ? .act(option, sure) : .pass("more than opening \(option.text)") }
        // Another app is named ("arrange these photos" in Calendar, "paste it in Notes", "hide Slack").
        // What is done to a whole app or window takes everyday names too ("hide Music").
        let wholeApp = ["sys:hide_app", "sys:minimize_window", "sys:full_screen"].contains(option.id)
            || option.kind == "menu" && !own.isDisjoint(with: ["hide", "minimize", "minimise", "zoom"]) && (option.text.hasPrefix("Window > ") || option.text.hasPrefix((s.snapshot.appName) + " > "))
            || own.isSuperset(of: ["full", "screen"])
        if wholeApp || ["sys:hide_others", "sys:hide_other_apps"].contains(option.id) {
            // Whatever is left names something else, also by a short name ("hide Settings", "minimize
            // Zoom's window", "make the video full screen", "minimize the sidebar").
            let front = Set(frontNames.flatMap { words($0) }), rest = w.map { $0.hasSuffix("'s") ? String($0.dropLast(2)) : $0 }
            let known = label.union(front).union(openWords).union(windowWords).union(own.isDisjoint(with: ["other", "others"]) ? [] : ["everything", "all", "else", "other", "others", "apps", "windows"])
            if let x = rest.first(where: { !known.contains($0) }) {
                return .pass("“\(x)” isn't the app in front")
            }
        }
        let others = s.options.filter { $0.kind == "app" && !frontNames.contains($0.text.lowercased()) }.map { words($0.text) }
        if let o = others.first(where: { n in !n.isEmpty && n.count <= w.count && !label.isSuperset(of: n) && (wholeApp || !commonNames.contains(n.joined(separator: " ")))
            && (0...(w.count - n.count)).contains { Array(w[$0..<($0 + n.count)]) == n } }) {
            return .pass("names another app (\(o.joined(separator: " ")))")
        }
        // Said to be on or off, shown or hidden, and the command goes the other way ("show the sidebar"
        // with only Hide Sidebar there, "mute my microphone" with only Unmute Audio).
        if option.kind != "system", option.detail != "radio button", option.detail != "tab", option.detail != "row", option.detail != "link" {
            let wantsOff = !set.isDisjoint(with: offWords) || set.contains("out") && own.isSuperset(of: ["full", "screen"]), saysOff = !own.isDisjoint(with: offWords), saysOn = !own.isDisjoint(with: onWords)
            if wantsOff, !saysOff, option.isOn != true { return .pass("“\(option.text)” may turn it on") }
            if !wantsOff, saysOff, !saysOn, let f = words(option.text.components(separatedBy: " > ").last ?? "").first, turnsOff.contains(f),
               set.isDisjoint(with: ["toggle", f]) { return .pass("“\(option.text)” turns it off") }
            if saysOff, saysOn, option.isOn == nil, wantsOff || !set.isDisjoint(with: onWords) { return .pass("“\(option.text)” goes both ways") }
        }
        // Words about something the command doesn't name: "archive the email from Sarah" is not
        // Archive, "make the title bold" is not Bold at the cursor.
        // (Commands that go to a place have their own, stricter rule below.)
        let settings = s.snapshot.bundleID == "com.apple.systempreferences"
        // The name of the app in front says nothing new ("switch to the scientific calculator"), unless
        // it is also what the app holds ("notes", "messages", "mail").
        let appWords = Set(frontNames.flatMap { words($0) }.filter { !$0.hasSuffix("s") && $0 != "mail" })
        let place = option.kind == "menu" && (option.text.hasPrefix("Go > ") || option.text.hasPrefix("View > ") && settings)
        if option.kind == "menu" && !place || ["button", "checkbox", "switch", "menu button", "pop-up button", "radio button"].contains(option.detail),
           let what = notCovered(w, label.union(appWords), own: undoes ? [] : own) {
            guard alone, !doubt else { return .pass("“\(option.text)” leaves out “\(what)”") }
            doubt = true
        }

        // Something that only goes to a place ("Go › Documents", a row in the sidebar) is the whole job
        // only when going there is all that was asked, not in "move these files to documents".
        // It has to be asked for ("go to", "open"): "lock my screen" is not System Settings' page of that name.
        if place || option.kind == "element" && (["row", "link", "tab"].contains(option.detail) || settings && option.detail == "button") {
            let extra = set.subtracting(label).subtracting(openWords).subtracting(goWords)
            // (A button there can also be a choice: "change the accent color to purple".)
            if !extra.isEmpty && option.detail != "button" || extra.isEmpty && set.isDisjoint(with: ["open", "go", "show", "take", "switch", "click", "select", "choose", "press", "tap", "pick", "jump", "bring", "pull", "see"]) { return .pass("more than going to “\(option.kind == "menu" ? option.text : "that \(option.detail)")”") }
        }

        let last = option.text.components(separatedBy: " > ").last ?? option.text
        let l = last.lowercased()
        if option.kind == "menu" {
            // Kinglet and this rule read English menus only.
            // (Italian Macs have a "File" too, Dutch ones a "Help".)
            let titles = Set(s.options.filter { $0.kind == "menu" }.map { $0.text.components(separatedBy: " > ")[0] })
            if titles.intersection(["Edit", "View", "Window"]).count < 2 { return .pass("the menus aren't in English") }
            // "Close Other Tabs", "Delete All": more than was said.
            if !own.intersection(["all", "every", "other", "others"]).subtracting(set).isEmpty, set.isDisjoint(with: ["everything", "whole", "rest"]) { return .pass("“\(last)” does more than that") }
            // By its keys too, whatever its name is ("Move to Bin", a mail app's Send).
            if let k = keys(option.detail), Safety.check(.key(k), snapshot: s.snapshot, fromUser: false, confirmRisky: true) != .allow { return .pass("“\(last)” needs care") }
            // "Page Setup…" only opens a dialog: fine when that is all that was asked ("print this", "find
            // and replace"), else ("go to page three") the rest of the job is the big model's.
            if last.hasSuffix("…") || last.hasSuffix("..."), !exact {
                return .pass("“\(last)” only opens a dialog")
            }
            if option.text.contains(" > Share > ") { return .pass("sharing with somebody") }
            if l.hasPrefix("quit") || l.hasPrefix("force quit") || l.contains("close all") { return .pass("quitting") }
            if l.hasPrefix("close"), !set.contains("close") { return .pass("closing something nobody asked to close") }
            // Window › Fill, Center, Left …: everyday words ("fill in this form").
            if option.text.hasPrefix("Window > "), windowPlaces.contains(l) || option.text.contains("Move & Resize"),
               set.isDisjoint(with: ["window", "windows", "screen", "side", "half"]) { return .pass("not about the window") }
        }
        if option.kind == "element" {
            if ["text field", "text area", "search field", "combo box", "password field", "slider"].contains(option.detail) { return .pass("needs words typed or a value") }
        }
        if option.kind != "system" {
            // Without the menu's own title: "Format" there is not formatting a disk. Edit › Find › Replace
            // only shows the search bar.
            if !(option.text.contains(" > Find > ") && last.hasSuffix("…")), Safety.isRisky(last) || Safety.isRisky(option.text.components(separatedBy: " > ").dropFirst().joined(separator: " ")) { return .pass("“\(last)” needs care") }
            if careWords.contains(where: { (" " + words(last).joined(separator: " ") + " ").contains(" \($0) ") }) { return .pass("“\(last)” needs care") }
            if case .press = option.action, Safety.check(option.action, snapshot: s.snapshot, fromUser: false, confirmRisky: true) != .allow { return .pass("“\(last)” needs care") }
            // Eight products, eight "Add to cart": which one is a question for someone who sees them.
            if option.several { return .pass("several links are called “\(PlannerPrompt.clip(last, 40))”") }
            if case .press(let n) = option.action, option.detail != "link", let e = s.snapshot.element(n),
               s.snapshot.elements.filter({ $0.enabled && $0.role == e.role && $0.title.lowercased() == e.title.lowercased() }).count > 1 {
                return .pass("several controls are called “\(PlannerPrompt.clip(last, 40))”")
            }
            // Pressing something that is on turns it off, and the other way round.
            // (Without the command's own words: "Turn off … automatically" is a switch's name.)
            let off = !set.subtracting(label).isDisjoint(with: offWords)
            if option.isOn == true, !off, option.detail != "radio button", option.detail != "tab" { return .pass("“\(last)” is on already") }
            if option.isOn == false, off, option.detail != "radio button", option.detail != "tab" { return .pass("“\(last)” is off already") }
        }
        return doubt ? .ask(shortcutFor(option, s), sure) : .act(shortcutFor(option, s), sure)
    }

    /// Shortcut first: a button that is also a menu command with a shortcut is done with the shortcut.
    /// Not in a web page: the page's "Bold" isn't the browser's.
    private static func shortcutFor(_ o: QuickOption, _ s: QuickScreen) -> QuickOption {
        guard o.kind == "element", !["row", "link", "tab"].contains(o.detail) || s.options.contains(where: { $0.kind == "menu" && showsPlace($0) && ($0.text.components(separatedBy: " > ").last ?? "").lowercased() == o.text.lowercased() }), !InstantPhrases.browsers.contains((s.snapshot.bundleID ?? "").lowercased()) else { return o }
        let name = o.text.lowercased()
        let same = s.options.filter { $0.kind == "menu" && !aboutTheFile($0) && ($0.text.components(separatedBy: " > ").last ?? "").lowercased() == name }
        return same.count == 1 && same[0].hasShortcut ? same[0] : o
    }

    /// A command that shows a place or a view: the same thing as a row, link or tab of that name.
    /// Any other isn't (the mailbox Archive and Message > Archive).
    private static func showsPlace(_ o: QuickOption) -> Bool {
        return ["Go", "View", "Window"].contains(o.text.components(separatedBy: " > ")[0])
    }

    /// File › Close, Save, Open …: about the whole document, not what a button of that name in a panel is about.
    private static func aboutTheFile(_ o: QuickOption) -> Bool {
        return o.text.hasPrefix("File > ") && !o.text.hasPrefix("File > New ")
    }

    /// The first word that says which thing is meant and isn't in the command's name, nil when there is none.
    private static func notCovered(_ w: [String], _ label: Set<String>, own: Set<String>) -> String? {
        // "Archive Sarah's email".
        if let x = w.first(where: { $0.hasSuffix("'s") && !label.contains($0) && !label.contains(String($0.dropLast(2))) && !["it's", "that's", "let's", "mac's"].contains($0) }) { return x }
        // All of the command's own words were said ("archive", "copy"): what else was said must be
        // about nothing in particular, or "this email": the selected one. (Not for a command said in
        // other words: "read this out loud to me".)
        let named = own.subtracting(smallWords)
        if !named.isEmpty, named.isSubset(of: Set(w)),
           let x = w.indices.filter({ $0 == 0 || !["this", "that", "selected", "current"].contains(w[$0 - 1]) }).map({ w[$0] }).first(where: { !label.contains($0) && !openWords.contains($0) && !smallWords.contains($0) && !offWords.contains($0) && !onWords.contains($0)
               && (!anyThing.contains($0) || $0 == "everything") && !(named == ["select", "all"] && $0.hasSuffix("s") && anyThing.contains(String($0.dropLast())))
               && !["make", "turn", "put", "these", "half", "of", "click", "press", "button", "select", "set"].contains($0) }) { return x }
        for (i, x) in w.enumerated() where i + 1 < w.count {
            var j = i + 1
            if ["from", "about", "called", "named", "with", "by", "for", "into", "to", "in", "on"].contains(x) {
                while j < w.count, smallWords.contains(w[j]) { j += 1 }
            } else if !["the", "my", "all"].contains(x) { continue }
            guard j < w.count else { continue }
            if own.contains("reply"), w[j - 1] == "this", ["email", "mail", "message"].contains(w[j]) { continue }     // the open one
            let y = w[j], one = y.hasSuffix("s") ? String(y.dropLast()) : y + "s"
            if !label.contains(y), !label.contains(one), !anyThing.contains(y), !anyThing.contains(one), !openWords.contains(y) { return y }
        }
        return nil
    }

    /// The shortcut as Safety reads it ("cmd-shift-D" → "cmd+shift+d").
    static func keys(_ detail: String) -> String? {
        guard !detail.isEmpty else { return nil }
        var parts = detail.hasSuffix("--") ? detail.dropLast(2).components(separatedBy: "-") + ["-"] : detail.components(separatedBy: "-")
        if parts.count >= 2, parts[parts.count - 2] == "forward" { parts.removeLast(2); parts.append("forwarddelete") }
        return KeyCombo.parse(parts.map { $0 == "opt" ? "option" : $0.lowercased() }.joined(separator: "+"))
    }

    private static let smallWords: Set<String> = ["the", "a", "an", "to", "of", "in", "on", "as", "at", "by", "for", "and", "with", "this", "that", "it", "my", "your", "current",
                                                  "selected", "selection", "s"]
    /// Things every command is about, and words that say how: they name nothing the command leaves out.
    private static let anyThing: Set<String> = ["text", "letter", "word", "selection", "page", "window", "screen", "everything", "tab", "note", "document", "file", "font", "app", "this",
                                                "that", "it", "one", "item", "view", "whole", "thing", "size", "line", "paragraph", "middle", "center", "side", "left",
                                                "right", "clipboard", "computer", "mac", "bit", "little", "big", "small", "bigger", "smaller", "larger",
                                                "capital", "uppercase", "lowercase", "upper", "lower", "case", "bold", "italic", "italics", "way", "front", "back", "new", "current",
                                                "selected", "full", "normal", "original", "actual", "mode", "list", "grid", "icon", "column", "website", "site", "picture", "image", "photo",
                                                "calendar", "sound", "volume", "display", "menu", "bar", "here", "me", "now", "again", "up", "down", "more", "less", "much"]
    private static let offWords: Set<String> = ["off", "disable", "remove", "hide", "undo", "stop", "uncheck", "untick", "unbold", "exit", "deactivate", "mute", "leave", "collapse", "pause", "close"]
    private static let onWords: Set<String> = ["on", "enable", "show", "unhide", "unmute", "start", "enter", "expand", "resume", "activate"]
    /// Labels that begin with one of these take something away.
    private static let turnsOff: Set<String> = ["hide", "exit", "disable", "stop", "mute", "pause", "collapse", "leave"]
    /// Besides Safety's risky words, only for the quick way.
    private static let careWords: Set<String> = ["bin", "restart", "shut down", "power off", "eject", "disconnect", "turn off"]

    /// "View > as List" and the button "List View". Never two menu commands ("Sort By > Title" and
    /// "Format > Title" are different things), nor a button whose name several commands have.
    private static func sameThing(_ a: QuickOption, _ b: QuickOption, _ s: QuickScreen) -> Bool {
        guard Set([a.kind, b.kind]) == ["menu", "element"] else { return false }
        func core(_ o: QuickOption) -> Set<String> {
            Set(words(o.text.components(separatedBy: " > ").last ?? o.text)).subtracting(["as", "by", "view", "show", "the", "go", "to", "a", "this"])
        }
        let c = core(a), menu = a.kind == "menu" ? a : b, control = a.kind == "menu" ? b : a
        if ["row", "link", "tab"].contains(control.detail), !showsPlace(menu) || aboutTheFile(menu) { return false }
        return !c.isEmpty && c == core(b) && s.options.filter { $0.kind == "menu" && core($0) == c }.count == 1
    }

    /// How hiding, minimizing or filling the screen is said, besides the command's own words.
    private static let windowWords: Set<String> = ["hide", "minimize", "minimise", "make", "put", "turn", "this", "it", "that", "window", "screen", "full", "fullscreen",
                                                   "enter", "exit", "leave", "into", "in", "on", "off", "of", "out", "mode", "down", "away", "dock", "zoom", "current", "whole", "maximize",
                                                   "maximise"]
    private static let windowPlaces: Set<String> = ["fill", "center", "centre", "left", "right", "top", "bottom", "zoom", "bring all to front"]
    /// Apps whose names are everyday words for things in other apps.
    private static let commonNames: Set<String> = ["home", "preview", "tips", "clock", "books", "news", "stocks", "games", "shortcuts", "dictionary", "music",
                                                   "screenshot", "terminal", "console", "automator", "passwords", "weather", "find my", "image playground"]
    private static let digits: [String: String] = ["one": "1", "two": "2", "three": "3", "four": "4", "five": "5", "six": "6", "seven": "7", "eight": "8",
                                                   "nine": "9", "ten": "10", "zero": "0"]
    private static func isNumber(_ w: String) -> Bool {
        return digits[w] != nil && w != "one" || w.allSatisfy { $0.isNumber } || ["percent", "twenty", "thirty", "forty", "fifty", "hundred", "double", "twice", "both",
                                                                                        "first", "second", "third", "fourth", "fifth", "last", "couple", "few"].contains(w)
    }

    /// Nothing but opening it: what is left after the app's name and the usual words around it.
    private static let openWords: Set<String> = ["open", "launch", "start", "run", "show", "bring", "pull", "up", "switch", "to", "go", "take", "me", "the", "my", "app",
                                                 "application", "please", "can", "could", "you", "will", "would", "a", "for", "now", "over", "back", "hey", "just", "i", "want", "need", "get"]
    private static let goWords: Set<String> = ["folder", "folders", "section", "page", "tab", "one", "view", "settings", "pane", "click", "select", "choose", "press", "tap", "on",
                                               "pick", "jump", "directory", "level", "parent", "in", "of", "at", "is", "that", "this", "link", "today", "day"]
    private static func opensOnly(_ w: [String], _ o: QuickOption) -> Bool {
        let name = Set(words(o.text))
        return !Set(w).isDisjoint(with: name) && Set(w).subtracting(name).subtracting(openWords).isEmpty
    }

    private static let mediaWords: Set<String> = ["play", "pause", "resume", "stop", "unpause", "skip", "next", "previous", "last", "back", "go", "to", "the", "my", "a", "this", "music",
                                                  "song", "songs", "track", "playing", "playback", "audio", "media", "please", "it", "now", "one", "continue"]
    private static let scrollWords: Set<String> = ["scroll", "scrolling", "keep", "move", "page", "down", "up", "bit", "little", "slightly", "tad", "lot", "more", "further", "way",
                                                   "this", "that", "here", "it", "window", "screen", "of", "on", "in", "document"]
    private static let volumeWords: Set<String> = ["volume", "sound", "sounds", "audio", "music", "song", "video", "it", "it's", "this", "that", "turn", "make", "crank", "bump",
                                                   "raise", "increase", "decrease", "reduce", "lower", "higher", "down", "louder", "loud", "quieter", "quiet", "softer", "too", "bit",
                                                   "little", "slightly", "tad", "notch", "more", "of", "on", "computer", "mac", "mac's", "speaker", "speakers", "low", "high", "is"]
    /// OpenDive's system lines that VeloDive does itself, none of which can lose anything.
    private static func system(_ id: String, _ w: Set<String>) -> QuickOption? {
        func o(_ text: String, _ a: Action) -> QuickOption { QuickOption(id: id, kind: "system", text: text, app: "", detail: "", action: a) }
        let little = !w.isDisjoint(with: ["bit", "little", "slightly", "tad"]), lots = !w.isDisjoint(with: ["lot", "page", "more", "further", "way"])
        let extreme = !w.isDisjoint(with: ["max", "maximum", "full", "minimum", "all", "half", "loudest"])
        switch id.replacingOccurrences(of: "sys:", with: "") {
        // The Mac's own volume by one step: not a microphone's, a phone's or a tab's, and not "a lot".
        case "volume_up", "volume_down":
            guard !extreme, w.subtracting(openWords).isSubset(of: volumeWords) else { return nil }
            return id.hasSuffix("up") ? o("Volume up", .system(.volumeUp)) : o("Volume down", .system(.volumeDown))
        // The Mac's sound, not a microphone, a chat or a tab.
        case "mute":
            guard w.subtracting(openWords).isSubset(of: ["mute", "unmute", "sound", "sounds", "volume", "audio", "computer", "mac", "mac's", "speaker", "speakers", "it", "this",
                                                         "everything", "off", "on", "turn", "all", "music", "silence", "of"]) else { return nil }
            // "Mute me" is a microphone. "On my Mac" isn't "on", "turn off mute" isn't off: when the
            // words pull both ways the big model reads them.
            if !w.isDisjoint(with: ["me", "myself", "us"]) { return nil }
            let on = o("Sound on", .system(.soundOn)), off = o("Mute", .system(.soundOff))
            if w.contains("unmute") { return w.isDisjoint(with: ["off", "mute"]) ? on : nil }
            if !w.isDisjoint(with: ["mute", "silence"]) { return w.isDisjoint(with: ["off", "back", "turn", "take", "switch"]) ? off : nil }
            if w.contains("off") { return off }
            return w.contains("on") && !w.isDisjoint(with: ["turn", "switch"]) ? on : nil
        // The media keys play whatever played last: right for "pause the music", not for "play the video".
        case "play_pause":
            guard w.subtracting(mediaWords).isEmpty else { return nil }
            return w.isDisjoint(with: ["pause", "stop"]) ? o("Play or pause", .system(.playPause)) : o("Pause", .system(.pause))
        case "next_track": return w.subtracting(mediaWords).isEmpty ? o("Next track", .system(.nextTrack)) : nil
        case "previous_track": return w.subtracting(mediaWords).isEmpty ? o("Previous track", .system(.previousTrack)) : nil
        case "screenshot_screen", "screenshot_full", "screenshot": return o("Screenshot", .system(.screenshot))
        case "mission_control": return o("Mission Control", .system(.missionControl))
        // "Clear up my desktop" is a job with files, not this.
        case "show_desktop": return w.contains("show") || w.contains("see") ? o("Show desktop", .system(.showDesktop)) : nil
        case "system_settings", "open_system_settings": return w.isSubset(of: openWords.union(["system", "settings", "preferences", "mac", "mac's"])) ? o("System Settings", .open("System Settings")) : nil
        // "Scroll down in the sidebar" and "scroll down to the comments" are more than this.
        case "scroll_down", "scroll_up", "scroll_top", "scroll_to_top", "scroll_bottom", "scroll_to_bottom":
            let edge = id.contains("top") || id.contains("bottom")
            guard w.subtracting(openWords).subtracting(scrollWords).subtracting(edge ? ["top", "bottom", "end", "beginning", "very", "all"] : []).isEmpty else { return nil }
            if edge { return id.contains("top") ? o("Scroll to the top", .key("home")) : o("Scroll to the bottom", .key("end")) }
            if id.hasSuffix("up") { return o("Scroll up", .scroll(.up, little ? 4 : lots ? 20 : 10, nil)) }
            return o("Scroll down", .scroll(.down, little ? 4 : lots ? 20 : 10, nil))
        case "minimize_window": return o("Minimize", .key("cmd+m"))
        case "hide_app": return o("Hide the app", .key("cmd+h"))
        case "hide_others", "hide_other_apps": return o("Hide the other apps", .key("cmd+option+h"))
        case "full_screen": return o("Full screen", .key("ctrl+cmd+f"))
        default: return nil          // dark mode, Wi-Fi, lock, sleep, restart, Trash …: the big model
        }
    }
}

// MARK: - The helper

/// Kinglet's helper process (Resources/LocalModels/kinglet): started with VeloDive when its files are on this Mac,
/// gone when VeloDive quits. Main queue only.
final class QuickPicker {
    static let shared = QuickPicker()
    static let port = 9933
    /// From the end of the words to the pick; past it the big model starts at once.
    static let limit: TimeInterval = 1.6     // an app's first list takes 0.8 s; the big model costs 12
    /// Reads the app in front (set from main.swift: ControlModule.quickScreen).
    static var screenProvider: ((pid_t, @escaping (QuickScreen?) -> Void) -> Void)?

    private let session = Loopback.session(requestTimeout: 5)
    private var helper: Process?
    private var launchedAt: Double = -1e12
    private var wanted = false
    /// The app runs the helper (velodive-cli's tests start one by hand).
    private var managing = false
    /// The helper stopped by itself (the AI Model page says so); false again at its next answer.
    private var failed = false {
        didSet { if failed != oldValue { BrainModule.quickPicksFailed?(failed) } }
    }
    /// How often it stopped by itself since its last answer. It is started again after the first three.
    private var stops = 0
    /// What to say when Kinglet, the only model, didn't answer.
    static var missingMessage: String {
        shared.failed ? "Kinglet isn't running. Open Settings › AI Model, then turn it off and on."
                      : "Kinglet is starting. Say it again in a moment."
    }
    private func answered() { stops = 0; failed = false }
    /// The big model in use is Muse Glimmer: both fit only on a Mac with 48 GB.
    private static var besideGlimmer = LocalModel.glimmer.isInstalled

    /// Its files are on this Mac, it is switched on and there is memory for it (else every request goes
    /// to the big model at once).
    static var usable: Bool {
        Settings.shared.quickPicks && LocalModel.kinglet.isInstalled
            && LocalModel.kinglet.missingMemory(besideGlimmer: besideGlimmer) == nil
    }

    /// Starts the helper (it loads in about 9 s; about 4 GB). Without its files nothing happens.
    func start() {
        managing = true
        refresh()
    }

    /// Settings, its files or the big model changed: the helper runs exactly when it can be used.
    func refresh(bigModel: LLMModelInfo? = nil) {
        // Glimmer chosen and still starting: another model stands in for it for a moment.
        let glimmerComing = LocalModel.glimmer.isInstalled && Settings.shared.plannerModelID?.lowercased().contains("glimmer") == true
        if let m = bigModel { QuickPicker.besideGlimmer = m.isMuseGlimmer || glimmerComing }
        guard managing else { return }
        if QuickPicker.usable {
            wanted = true
            launch()
        } else if wanted {
            stop()
        }
    }

    private func launch() {
        guard wanted, helper?.isRunning != true, nowMillis() - launchedAt > 60_000 else { return }
        let script = LocalModel.kinglet.script
        launchedAt = nowMillis()
        // One may be there already (velodive-cli's tests start it by hand).
        post("GET", "/health", nil, within: 1) { [weak self] r in
            guard let self = self, r == nil else { return }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            p.arguments = ["-f", script]        // without the person's own ~/.zshenv
            var env = ProcessInfo.processInfo.environment
            for k in ["PYTHONPATH", "PYTHONHOME"] { env[k] = nil }
            env["VELODIVE_PID"] = String(getpid())
            env["VELODIVE_KINGLET_PORT"] = String(QuickPicker.port)
            p.environment = env
            let log = Paths.logs.appendingPathComponent("kinglet-server.log")
            // Kept from the last start, so why it stopped can still be read.
            let size = (try? FileManager.default.attributesOfItem(atPath: log.path)[.size] as? Int) ?? nil
            if size == nil || size! > 1_000_000 { FileManager.default.createFile(atPath: log.path, contents: nil) }
            if let h = try? FileHandle(forWritingTo: log) {
                h.seekToEndOfFile()
                p.standardOutput = h; p.standardError = h
            }
            p.terminationHandler = { [weak self] p in
                DispatchQueue.main.async {
                    guard let self = self, self.helper === p else { return }     // stop() ended it
                    self.helper = nil
                    self.stops += 1
                    if self.stops > 3 { self.failed = true } else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + (self.stops == 1 ? 1 : 20)) {
                            guard self.helper == nil else { return }
                            self.launchedAt = -1e12
                            self.launch()
                        }
                    }
                    Log.error("quick: Kinglet's helper stopped (\(p.terminationStatus)); see ~/Library/Logs/VeloDive/kinglet-server.log", "brain")
                }
            }
            p.standardInput = FileHandle.nullDevice
            do {
                self.helper = p
                try p.run()
                Log.info("quick: started Kinglet's helper (pid \(p.processIdentifier))", "brain")
            } catch {
                self.helper = nil
                self.failed = true
                Log.error("quick: couldn't start Kinglet's helper: \(error.localizedDescription)", "brain")
            }
        }
    }

    func stop() {
        wanted = false
        launchedAt = -1e12      // switched on again: at once
        let h = helper
        helper = nil
        h?.terminate()
        answered()
    }

    /// The person started talking: read the app and let Kinglet's gate read the list, so both are
    /// ready when the words are.
    func prepare() {
        launch()
        guard QuickPicker.usable, let pid = QuickPicker.frontPID() else { return }
        QuickPicker.screenProvider?(pid) { [weak self] s in
            guard let self = self, let s = s else { return }
            self.post("POST", "/warm", QuickPicker.body(s), within: 3) { r in if r != nil { self.answered() } }
        }
    }

    static func frontPID() -> pid_t? {
        guard let f = NSWorkspace.shared.frontmostApplication, f.processIdentifier != getpid() else { return nil }
        return f.processIdentifier
    }

    static func body(_ s: QuickScreen) -> [String: Any] {
        return ["front_app": s.snapshot.appName, "window_title": s.snapshot.windowTitle ?? "", "focused": s.focused,
                "candidates": s.options.map { [$0.id, $0.kind, $0.text, $0.app, $0.detail, tier($0)] }]
    }

    private static let finalWords = Rx(#"(?<![a-z])(send|delete|erase|empty trash|pay|post|publish|end meeting|purchase|place order)(?![a-z])"#)
    private static func tier(_ o: QuickOption) -> String {
        return o.kind == "app" ? "look" : finalWords.matches(o.text.lowercased()) ? "final" : "change"
    }

    func pick(_ text: String, _ s: QuickScreen, _ done: @escaping (QuickAnswer?) -> Void) {
        var b = QuickPicker.body(s)
        b["text"] = text
        let t = nowMillis()
        post("POST", "/pick", b, within: QuickPicker.limit) { r in
            guard let r = r, let best = r["best"] as? String, let p = (r["p"] as? NSNumber)?.doubleValue else { self.launch(); done(nil); return }
            self.answered()
            let fixed = (r["fixed"] as? [String: Any] ?? [:]).compactMapValues { ($0 as? NSNumber)?.doubleValue }
            done(QuickAnswer(best: best, raw: p, fixed: fixed, takesText: r["slots"] as? Bool ?? true,
                             top: (r["top"] as? [[Any]] ?? []).compactMap { t in
                                 t.count == 2 ? (t[0] as? String).flatMap { id in (t[1] as? NSNumber).map { (id, $0.doubleValue) } } : nil
                             }, millis: nowMillis() - t))
        }
    }

    private func post(_ method: String, _ path: String, _ json: [String: Any]?, within: TimeInterval, _ done: @escaping ([String: Any]?) -> Void) {
        guard let url = Loopback.url("http://127.0.0.1:\(QuickPicker.port)", path) else { done(nil); return }
        session.dataTask(with: Loopback.request(url, method: method, json: json, timeout: within)) { data, resp, _ in
            let ok = (resp as? HTTPURLResponse)?.statusCode == 200
            let o = ok ? data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } : nil
            DispatchQueue.main.async { done(o) }
        }.resume()
    }

    /// Reads the app, asks Kinglet and applies the rule. Always answers, within about a second.
    func consider(_ text: String, pid: pid_t, screen given: QuickScreen? = nil, alone: Bool = false,
                  _ done: @escaping (QuickVerdict, QuickScreen?, QuickAnswer?) -> Void) {
        let text = SpeechText.withoutHesitations(text)
        if let why = QuickGate.skip(text) { done(.pass(why), nil, nil); return }
        guard let provider = QuickPicker.screenProvider else { done(.pass("no screen list"), nil, nil); return }
        AgentRun.once(within: QuickPicker.limit + 0.2, fallback: (QuickVerdict.pass("no answer in time"), nil, nil), { finish in
            let ask: (QuickScreen?) -> Void = { s in
                guard let s = s else { finish((.pass("couldn't read the app"), nil, nil)); return }
                if !s.complete { finish((.pass("the app's list was cut short"), s, nil)); return }
                if s.secureFocus { finish((.pass("a password field has the cursor"), s, nil)); return }
                self.pick(text, s) { a in
                    guard let a = a else { finish((.pass("Kinglet isn't there"), s, nil)); return }
                    let app = NSRunningApplication(processIdentifier: s.snapshot.pid)
                    let names = [s.snapshot.appName, app?.localizedName, app?.bundleURL?.deletingPathExtension().lastPathComponent].compactMap { $0?.lowercased() }
                    finish((QuickGate.decide(text, a, s, frontNames: Set(names), alone: alone), s, a))
                }
            }
            if let g = given { ask(g) } else { provider(pid, ask) }
        }) { (r: (QuickVerdict, QuickScreen?, QuickAnswer?)) in done(r.0, r.1, r.2) }
    }
}

// MARK: - The run

extension AgentRun {
    /// Tries the quick way; `slow` starts the big model with the whole request.
    func quickFirst(_ slow: @escaping () -> Void) {
        guard QuickPicker.usable, let pid = QuickPicker.frontPID() else { slow(); return }
        let t = nowMillis()
        QuickPicker.shared.consider(config.text, pid: pid, alone: config.planner == nil) { [weak self] verdict, screen, answer in
            guard let self = self, !self.finished else { return }
            let ms = Int(nowMillis() - t)
            self.kingletMissing = screen != nil && answer == nil && screen?.complete == true && screen?.secureFocus == false
            if case .ask(let option, let sure) = verdict, let s = screen {
                let name = option.text.replacingOccurrences(of: " > ", with: " › ")
                Log.info("quick: \(option.id) \(sure) in \(ms) ms, asking first (no big model)", "brain")
                if self.config.dryRun { self.finish(true, "Dry run: would ask “Do \(name)?”"); return }
                self.askUser("Do you mean “\(name)”?") { [weak self] yes, timedOut in
                    guard let self = self, !self.finished else { return }
                    // "No": then it is a job for a model that sees, and there is none.
                    guard yes else { self.finish(false, timedOut ? "Nobody answered, so I did nothing." : AgentRun.noBrainMessage); return }
                    self.quickDo(option, s, slow)
                }
                return
            }
            guard case .act(let option, let sure) = verdict, let s = screen else {
                if case .pass(let why) = verdict { Log.info("quick: to the big model, \(why) (\(ms) ms)", "brain") }
                slow()
                return
            }
            // The person moved to another app in that moment: the list is not this app's.
            guard QuickPicker.frontPID() == pid else {
                Log.info("quick: to the big model, another app came to the front", "brain")
                slow()
                return
            }
            Log.info("quick: \(option.id) \(sure) in \(ms) ms (list \(Int(s.millis)) ms, pick \(Int(answer?.millis ?? 0)) ms)", "brain")
            self.emit(.timing("quick pick", nowMillis() - t))
            self.emit(.instant(option.kind == "app" ? "Open \(option.text)" : option.text.replacingOccurrences(of: " > ", with: " › ")))
            self.quickDo(option, s, slow)
        }
    }

    private func quickDo(_ option: QuickOption, _ s: QuickScreen, _ slow: @escaping () -> Void) {
        let action = option.action
        perform(action, line: AgentRun.commandLine(action), fromUser: true, snapshot: s.snapshot, screenshot: nil) { [weak self] r in
            guard let self = self, !self.finished else { return }
            guard r.ok else {
                self.quickHandOver(AgentRun.isTimeout(r) ? "“\(option.text)” got no answer from the app; it may still have worked" : "“\(option.text)” didn't work (\(r.message))",
                                   sent: AgentRun.isTimeout(r), slow)
                return
            }
            // "Sent" isn't "worked": an app that was busy, or a dialog that stayed open, gets a look.
            if r.verified == false {
                self.quickHandOver("“\(option.text)” was sent, but nothing confirms it (\(r.message))", sent: true, slow)
                return
            }
            guard case .press = action, !self.config.dryRun else { self.quickDone(option); return }
            // A control that took the press and shows nothing: the pointer clicks it, when that can't do
            // it twice. Either twice is the same as once (a row, a tab, a choice), or the press surely
            // did nothing: a Mac app's button flashes at least, so not one spot of the screen moved for
            // a second. A web page's "Follow" or "Add to cart" may just be slow: there the big model
            // looks at the screen first. (A control that can't be pressed was clicked already: Executor.press.)
            let pressed = nowMillis()
            self.quickChanged(s) { changed in
                guard !self.finished else { return }
                if changed == true { self.quickDone(option); return }
                guard changed == false else {
                    self.quickHandOver("“\(option.text)” was pressed; VeloDive couldn't check whether it worked", sent: true, slow)
                    return
                }
                let same = ["row", "tab", "radio button"].contains(option.detail)
                let late = r.late || InstantPhrases.browsers.contains((s.snapshot.bundleID ?? "").lowercased())
                let wait = same || late ? 0 : max(0, 1150 - (nowMillis() - pressed))
                DispatchQueue.main.asyncAfter(deadline: .now() + wait / 1000) {
                    guard !self.finished else { return }
                    guard !late, same || self.config.changes?.nothingMoved(for: 1000) == true else {
                        self.quickHandOver("“\(option.text)” was pressed; no change to see yet. If the screen shows it did nothing, click it with the mouse", sent: true, slow)
                        return
                    }
                    self.quickClick(option, s, slow)
                }
            }
        }
    }

    /// The last resort: the real pointer, once, on the control as it is now.
    private func quickClick(_ option: QuickOption, _ s: QuickScreen, _ slow: @escaping () -> Void) {
        Log.info("quick: pressing it changed nothing; clicking it with the pointer", "brain")
        clickForReal = true
        perform(option.action, line: "click “\(option.text)”", fromUser: true, snapshot: s.snapshot, screenshot: nil) { [weak self] r in
            guard let self = self, !self.finished else { return }
            guard r.ok else { self.quickHandOver("pressing and clicking “\(option.text)” didn't work (\(r.message))", sent: true, slow); return }
            self.quickChanged(s) { changed in
                guard !self.finished else { return }
                if changed == true { self.quickDone(option) } else { self.quickHandOver("“\(option.text)” was pressed and clicked; nothing on the screen changed", sent: true, slow) }
            }
        }
    }

    private func quickDone(_ option: QuickOption) {
        let action = option.action
        // "Again" after "Undo Typing": the next one is called "Undo Bold", but its keys stay the same.
        let name = QuickGate.words(option.text.components(separatedBy: " > ").last ?? "").first ?? ""
        let k = option.kind == "menu" && ["undo", "redo"].contains(name) ? QuickGate.keys(option.detail) : nil
        instantRan = [k.map { .key($0) } ?? action]
        let summary = doneParts.first ?? AgentRun.summary(of: [action])
        finish(true, config.dryRun ? "Dry run: " + summary : summary)
    }

    /// `sent`: something went out, so it may have worked although nothing shows it.
    private func quickHandOver(_ what: String, sent: Bool = false, _ slow: @escaping () -> Void) {
        Log.info("quick: to the big model, \(what)", "brain")
        if sent {
            quickTried = true
            // Without a model the plain phrases would only press the same thing again.
            if config.planner == nil { finish(false, "I tried that, but I couldn't see it work."); return }
        }
        feedback.append("Tried already for this request: \(what). Look at the screen first: if it is done, write done. Don't do the same thing again.")
        slow()
    }

    /// Whether anything is different after the press: the live view of the screen first, then the list
    /// of controls read again. Only when both say nothing changed is it false (a second press of
    /// something that did work would undo it). Without a live view the list alone decides; nil = can't tell.
    private func quickChanged(_ s: QuickScreen, _ done: @escaping (Bool?) -> Void) {
        let since = nowMillis()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self = self, !self.finished else { return }
            if self.config.changes?.screenChanged(since: since, region: s.snapshot.screenFrame) == true || QuickPicker.frontPID() != s.snapshot.pid { done(true); return }
            guard let provider = QuickPicker.screenProvider else { done(nil); return }
            AgentRun.once(within: 1.5, fallback: nil, { finish in provider(s.snapshot.pid) { finish($0) } }) { (now: QuickScreen?) in
                guard let n = now else { done(nil); return }
                func look(_ q: QuickScreen) -> [String] {
                    return [q.snapshot.windowTitle ?? ""] + q.snapshot.elements.map { "\($0.role)|\($0.title)|\($0.value ?? "")|\($0.focused)|\($0.enabled)" }
                }
                done(look(n) != look(s))
            }
        }
    }
}
