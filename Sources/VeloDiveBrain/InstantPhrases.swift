// Single instant commands: fixed phrases, keys, scrolling, web searches, opening apps and
// sites, typing, tabs and "click <label>". Each matcher returns nil when it isn't sure.

import Foundation
import AppKit
import CoreGraphics
import VeloDiveShared

enum InstantPhrases {
    static func single(_ cmd: SpokenCommand, _ ctx: InstantContext) -> [InstantStep]? {
        let l = cmd.lower
        guard !l.isEmpty else { return nil }
        if let a = fixed[l] { return a.map { .action($0) } }
        if isBrowserLike(ctx.frontBundleID), let a = browserFixed[l] { return a.map { .action($0) } }
        if let s = clock(l) { return s }
        if let s = pointerClick(l, ctx) { return s }
        if let s = media(l) { return s }
        if let s = scroll(cmd) { return s }
        if let s = tab(l) { return s }
        if let s = key(cmd) { return s }
        if let s = inBrowser(cmd) { return s }
        if let s = search(cmd) { return s }
        if let s = openOrSwitch(cmd) { return s }
        if let s = type(cmd) { return s }
        if let s = clickLabel(cmd) { return s }
        return nil
    }

    // MARK: - Fixed phrases

    private static func table(_ pairs: [([String], [Action])]) -> [String: [Action]] {
        var m: [String: [Action]] = [:]
        for (keys, actions) in pairs { for k in keys { m[k] = actions } }
        return m
    }

    static let fixed: [String: [Action]] = table([
        (["new tab", "open a new tab", "open new tab", "open another tab", "a new tab", "make a new tab"], [.key("cmd+t")]),
        (["new window", "open a new window", "open new window", "open another window"], [.key("cmd+n")]),
        (["new private window", "new incognito window", "open a private window", "open an incognito window",
          "open a new private window", "open a new incognito window", "private window", "incognito window"],
         [.key("cmd+shift+n")]),
        (["close tab", "close this tab", "close the tab", "close current tab", "close the current tab",
          "close window", "close this window", "close the window", "close it", "close this", "close that"],
         [.key("cmd+w")]),
        (["reopen tab", "reopen closed tab", "reopen the closed tab", "reopen the last tab", "reopen last tab",
          "undo close tab", "restore tab", "restore the tab", "bring back the tab", "reopen that tab"],
         [.key("cmd+shift+t")]),
        (["next tab", "go to the next tab", "switch to the next tab", "the next tab", "tab right"], [.key("ctrl+tab")]),
        (["previous tab", "go to the previous tab", "switch to the previous tab", "the previous tab", "tab left"],
         [.key("ctrl+shift+tab")]),
        (["zoom in", "make it bigger", "make the text bigger", "make text bigger", "bigger text"], [.key("cmd+=")]),
        (["zoom out", "make it smaller", "make the text smaller", "make text smaller", "smaller text"], [.key("cmd+-")]),
        (["actual size", "reset zoom", "reset the zoom", "zoom reset", "zoom to actual size"], [.key("cmd+0")]),
        (["copy", "copy that", "copy this", "copy it", "copy the selection", "copy selection", "copy the text"],
         [.key("cmd+c")]),
        (["paste", "paste it", "paste that", "paste this", "paste here", "paste it here"], [.key("cmd+v")]),
        (["cut", "cut that", "cut this", "cut it"], [.key("cmd+x")]),
        (["undo", "undo that", "undo it", "undo the last thing", "undo last", "undo the last change"], [.key("cmd+z")]),
        (["redo", "redo that", "redo it"], [.key("cmd+shift+z")]),
        (["select all", "select everything", "select all text", "select all the text"], [.key("cmd+a")]),
        (["save", "save it", "save this", "save the file", "save file", "save document", "save the document",
          "save my work", "save changes"], [.key("cmd+s")]),
        (["print", "print this", "print it", "print the page"], [.key("cmd+p")]),
        (["find", "find on page", "find in page", "find on this page", "find in this page", "search this page",
          "search the page", "search on this page", "search in this page"], [.key("cmd+f")]),
        (["minimize", "minimise", "minimize this", "minimize it", "minimize the window", "minimize this window",
          "minimise the window", "minimise this window"], [.key("cmd+m")]),
        (["hide this app", "hide this", "hide it", "hide the app", "hide app", "hide this window"], [.key("cmd+h")]),
        (["full screen", "fullscreen", "go full screen", "enter full screen", "exit full screen", "leave full screen",
          "make it full screen", "toggle full screen", "make this full screen"], [.key("cmd+ctrl+f")]),
        (["quit", "quit this", "quit it", "quit this app", "quit the app", "quit app", "quit the current app",
          "quit this application", "close this app", "close the app"], [.key("cmd+q")]),
        (["page down", "next page", "scroll a page", "scroll one page", "scroll down a page", "scroll down one page"],
         [.scroll(.down, 15, nil)]),
        (["page up", "scroll up a page", "scroll up one page"], [.scroll(.up, 15, nil)]),
        (["scroll to the top", "go to the top", "top of the page", "back to the top", "scroll to top", "go to top",
          "scroll all the way up", "go to the top of the page", "scroll to the top of the page"], [.key("cmd+up")]),
        (["scroll to the bottom", "go to the bottom", "bottom of the page", "scroll to bottom", "go to bottom",
          "scroll all the way down", "go to the bottom of the page", "scroll to the bottom of the page"],
         [.key("cmd+down")]),
        (["take a screenshot", "screenshot", "take screenshot", "capture the screen", "take a screen shot",
          "screen shot", "grab a screenshot", "take a picture of the screen", "screenshot the screen"],
         [.system(.screenshot)]),
        (["show desktop", "show the desktop", "show me the desktop", "go to the desktop", "go to desktop"],
         [.system(.showDesktop)]),
        (["mission control", "open mission control", "show all windows", "show me all windows", "show mission control"],
         [.system(.missionControl)]),
        (["mute", "unmute", "mute the sound", "mute the volume", "mute the audio", "mute it", "unmute it",
          "mute sound", "silence", "turn off the sound", "turn the sound off", "turn on the sound", "sound off",
          "sound on", "unmute the sound"], [.system(.mute)]),
        (["play", "pause", "resume", "play pause", "play or pause", "pause it", "play it", "pause the music",
          "play the music", "play music", "pause music", "resume the music", "resume playback", "pause the video",
          "play the video", "resume the video", "stop the music", "pause playback", "unpause"], [.system(.playPause)]),
        (["next song", "next track", "skip song", "skip this song", "skip track", "skip this track", "skip",
          "play the next song", "play next song", "next song please"], [.system(.nextTrack)]),
        (["previous song", "previous track", "last song", "last track", "go back a song", "go back a track",
          "play the previous song", "play the last song", "play previous song"], [.system(.previousTrack)]),
    ])

    /// Shortcuts that only mean the right thing in a browser (or Finder, for back/forward).
    static let browserFixed: [String: [Action]] = table([
        (["go back", "back", "go back a page", "back a page", "previous page", "go to the previous page",
          "go back one page"], [.key("cmd+[")]),
        (["go forward", "forward", "go forward a page", "forward a page", "go forward one page"], [.key("cmd+]")]),
        (["reload", "refresh", "reload the page", "refresh the page", "reload page", "refresh page",
          "reload this page", "refresh this page", "reload it", "refresh it"], [.key("cmd+r")]),
        (["address bar", "go to the address bar", "focus the address bar", "select the address bar",
          "click the address bar", "click on the address bar"], [.key("cmd+l")]),
    ])

    static let browsers: Set<String> = [
        "com.apple.safari", "com.apple.safaritechnologypreview", "com.google.chrome", "com.google.chrome.canary",
        "com.google.chrome.beta", "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition",
        "company.thebrowser.browser", "company.thebrowser.dia", "com.microsoft.edgemac", "com.brave.browser",
        "com.operasoftware.opera", "com.vivaldi.vivaldi", "org.chromium.chromium", "app.zen-browser.zen",
        "com.kagi.kagimacos", "com.sigmaos.sigmaos.macos",
    ]

    static func isBrowserLike(_ bundleID: String?) -> Bool {
        guard let b = bundleID?.lowercased() else { return false }
        return browsers.contains(b) || b == "com.apple.finder"
    }

    // MARK: - Requests that belong to one app

    /// "make a note that says …", "text mom I'm late", "turn on dark mode": requests whose app
    /// is clear from the words alone. InstantCommands.leadingOpen opens that app at once and the
    /// planner starts on its screen (no first turn spent on the app in front). nil when the
    /// request points at the screen ("make a note of this page") or names an app itself.
    private static let intents: [(Rx, [String])] = [
        (Rx(#"^(?:make|take|create|write|add|start|jot down)\s+(?:me\s+)?(?:a\s+|an\s+)?(?:new\s+|quick\s+)?note\b|^new note\b|^note (?:down|that)\b"#),
         ["Notes"]),
        (Rx(#"^(?:write|send|compose|draft|start)\s+(?:an?\s+)?(?:new\s+)?(?:e-?mail|mail)\b|^e-?mail\s+(?!me\b)\w+"#), ["@mail"]),
        (Rx(#"^(?:text|imessage)\s+(?!me\b|edit\b|editor\b|field\b|box\b|size\b)\w+|^send\s+(?:a\s+)?(?:text|imessage|text message)\b"#),
         ["Messages"]),
        (Rx(#"^remind me\b|^(?:add|create|set|make)\s+(?:a\s+|an\s+)?(?:new\s+)?reminder\b"#), ["Reminders"]),
        (Rx(#"^(?:add|create|schedule|make|put)\s+(?:an?\s+|my\s+)?(?:new\s+)?(?:event|meeting|appointment)\b|^what(?:'s| is) on my calendar\b|^what do i have (?:on |planned )?(?:today|tomorrow|this week)\b"#),
         ["Calendar"]),
        (Rx(#"^(?:turn|switch|toggle|put)\s+(?:on|off)\s+(?:the\s+)?(?:dark mode|light mode|night shift|bluetooth|wi-?fi|do not disturb|true tone|airdrop)\b|^(?:turn|switch|toggle)\s+(?:the\s+)?(?:dark mode|light mode|night shift|bluetooth|wi-?fi|do not disturb|true tone|airdrop)\s+(?:on|off)$|^(?:enable|disable)\s+(?:the\s+)?(?:dark mode|light mode|night shift|bluetooth|wi-?fi|do not disturb|true tone|airdrop)\b|^(?:turn up|turn down|increase|decrease|raise|lower|dim|reduce)\s+(?:the\s+)?(?:screen\s+|display\s+)?brightness\b|^(?:turn|make)\s+(?:the\s+)?(?:screen|display)\s+(?:brighter|dimmer|darker)\b|^(?:switch to|go to|use)\s+(?:dark|light) mode$|^(?:change|set)\s+(?:my\s+|the\s+)?(?:wallpaper|desktop background|desktop picture|screen saver)\b"#),
         ["settings"]),
    ]
    private static let intentScreenWords: Set<String> = ["this", "that", "these", "those", "it", "here", "page", "screen",
                                                         "selected", "selection", "copied", "clipboard", "above"]

    static func intentApp(_ cmd: SpokenCommand) -> String? {
        let words = Set(cmd.lower.split(whereSeparator: { !$0.isLetter && $0 != "'" }).map(String.init))
        // "note that …" is the text of a note, not a pointer at the screen.
        let pointing = words.subtracting(["that"]).intersection(intentScreenWords)
        guard pointing.isEmpty || cmd.lower.hasPrefix("note that") else { return nil }
        guard let apps = intents.first(where: { $0.0.matches(cmd.lower) })?.1 else { return nil }
        var app: String?
        for a in apps {
            app = a == "@mail" ? defaultMailApp() : AppIndex.shared.appName(for: a)
            if app != nil { break }
        }
        guard let found = app else { return nil }
        // "message john on slack": the app the user named wins (the first turn handles it).
        if let named = PlannerPrompt.namedOtherApp(cmd.text, shownApp: ""),
           AppIndex.normalize(named) != AppIndex.normalize(found) { return nil }
        return found
    }

    /// The app that handles mailto: links (Mail, Outlook, Spark…), unless it is a browser (a
    /// web mail handler: the planner decides).
    static func defaultMailApp() -> String? {
        guard let url = URL(string: "mailto:someone@example.com"),
              let app = NSWorkspace.shared.urlForApplication(toOpen: url),
              let bundle = Bundle(url: app)?.bundleIdentifier?.lowercased(), !browsers.contains(bundle) else { return nil }
        return AppIndex.shared.appName(for: app.deletingPathExtension().lastPathComponent)
    }

    /// "what's the weather like today", "is it going to rain tomorrow", "weather in Tokyo": a
    /// web search whose results page the planner reads out. nil for anything else.
    private static let weatherRx = Rx(#"^(?:what(?:'s| is) the weather(?: going to be)?(?: like)?|how(?:'s| is) the weather(?: looking)?|what(?:'s| is) the temperature|weather|the weather|is it (?:going to )?(?:rain|snow)(?:ing)?|will it (?:rain|snow))(?:\s+(?:today|tonight|tomorrow|now|right now|this week|this weekend|outside|(?:in|at|for)\s+[\w .'-]{2,40}))?$"#)

    static func weatherSearch(_ cmd: SpokenCommand) -> String? {
        guard weatherRx.matches(cmd.lower) else { return nil }
        var q = cmd.text
        if !cmd.lower.contains("weather") && !cmd.lower.contains("temperature") { q = "weather " + q }
        return KnownSites.searchURL(q, on: nil)
    }

    // MARK: - The time and the date (the model doesn't know them)

    private static let timeAsks: Set<String> = [
        "what time is it", "what time is it now", "what's the time", "whats the time", "what is the time",
        "what's the time now", "what is the time now", "what's the current time", "what is the current time",
        "tell me the time", "the time", "current time", "do you know what time it is", "time check",
    ]
    private static let dateAsks: Set<String> = [
        "what's the date", "whats the date", "what is the date", "what's the date today", "what is the date today",
        "what's today's date", "whats today's date", "what is today's date", "today's date", "todays date",
        "what date is it", "what date is it today", "what day is it", "what day is it today", "what day is today",
        "what's today", "what is today", "tell me the date",
    ]

    /// "what time is it" -> say "It's 11:42 PM." with this Mac's clock and format, no model.
    static func clock(_ l: String, now: Date = Date()) -> [InstantStep]? {
        let isTime = timeAsks.contains(l)
        guard isTime || dateAsks.contains(l) else { return nil }
        let f = DateFormatter()
        f.locale = Locale.autoupdatingCurrent
        f.dateStyle = isTime ? .none : .full
        f.timeStyle = isTime ? .short : .none
        return [.action(.say("It's \(f.string(from: now))."))]
    }

    // MARK: - Click at the user's pointer

    private static func pointerClick(_ l: String, _ ctx: InstantContext) -> [InstantStep]? {
        let left: Set<String> = ["click", "click here", "click it", "click that", "click this", "left click"]
        let double: Set<String> = ["double click", "double-click", "double click here", "double click it",
                                   "double click that", "double click this", "doubleclick"]
        let right: Set<String> = ["right click", "right-click", "right click here", "right click it",
                                  "right click that", "right click this", "rightclick"]
        let spec: (MouseButton, Int)?
        if left.contains(l) { spec = (.left, 1) }
        else if double.contains(l) { spec = (.left, 2) }
        else if right.contains(l) { spec = (.right, 1) }
        else { spec = nil }
        guard let s = spec, let p = ctx.pointer else { return nil }
        return [.action(.click(.global(Double(p.x), Double(p.y)), s.0, s.1))]
    }

    // MARK: - Volume with a count

    private static let volumeUp = ["volume up", "turn the volume up", "turn up the volume", "turn it up",
                                   "louder", "increase the volume", "increase volume", "raise the volume",
                                   "raise volume", "make it louder", "turn volume up"]
    private static let volumeDown = ["volume down", "turn the volume down", "turn down the volume", "turn it down",
                                     "quieter", "softer", "decrease the volume", "decrease volume", "lower the volume",
                                     "lower volume", "make it quieter", "turn volume down"]

    private static func media(_ said: String) -> [InstantStep]? {
        // "turn the volume up, a bit": the comma is a pause in speech.
        let l = said.replacingOccurrences(of: ",", with: "")
        for (phrases, action) in [(volumeUp, SystemAction.volumeUp), (volumeDown, SystemAction.volumeDown)] {
            for p in phrases {
                if l == p { return [.action(.system(action))] }
                if l.hasPrefix(p + " ") {
                    var rest = String(l.dropFirst(p.count + 1))
                    for w in ["by ", "a bit", "a little", "a lot"] where rest.hasPrefix(w) {
                        if w == "a lot" { return Array(repeating: .action(.system(action)), count: 4) }
                        if w.hasPrefix("a ") { return [.action(.system(action))] }
                        rest = String(rest.dropFirst(w.count))
                    }
                    guard let n = SpeechText.number(rest), n >= 1 else { return nil }
                    return Array(repeating: .action(.system(action)), count: min(n, 10))
                }
            }
        }
        return nil
    }

    // MARK: - Scrolling

    private static let scrollRx = Rx(#"^scroll(?: the page| this page| the window)?(?: (up|down|left|right))?(?: (.+))?$"#)

    private static func scroll(_ cmd: SpokenCommand) -> [InstantStep]? {
        guard let g = scrollRx.groups(cmd) else { return nil }
        var dir = ScrollDirection(rawValue: g[0].lowercased())
        var rest = g[1].lowercased()
        // "scroll way up", "scroll a lot up", "scroll back up": the direction comes last.
        if dir == nil {
            var words = rest.split(separator: " ").map(String.init)
            if let i = words.lastIndex(where: { ScrollDirection(rawValue: $0) != nil }) {
                dir = ScrollDirection(rawValue: words[i])
                words.remove(at: i)
                words.removeAll { $0 == "back" }
                rest = words.joined(separator: " ")
                if rest == "way" || rest == "way way" { rest = "a lot" }
            }
        }
        let d = dir ?? .down
        var amount = 5
        if !rest.isEmpty {
            switch rest {
            case "a bit", "a little", "a little bit", "slightly", "a tad", "a touch", "just a bit", "a little more",
                 "a bit more":
                amount = 2
            case "a lot", "way down", "way up", "a bunch", "lots", "far", "a lot more", "much more":
                amount = 15
            case "more", "some more", "again", "down", "up":
                amount = 5
            default:
                let pages = rest.hasSuffix(" pages") || rest.hasSuffix(" page")
                let numText = pages ? rest.replacingOccurrences(of: " pages", with: "").replacingOccurrences(of: " page", with: "") : rest
                guard let n = SpeechText.number(numText), n >= 1 else { return nil }
                amount = min(pages ? n * 15 : n * 5, 60)
            }
        }
        return [.action(.scroll(d, amount, nil))]
    }

    // MARK: - Tabs by number

    private static let tabRx = Rx(#"^(?:go to |switch to |open |show |show me |select )?(?:the )?(?:tab (?:number )?(\w+)|(\w+) tab)$"#)

    private static func tab(_ l: String) -> [InstantStep]? {
        guard let g = tabRx.groups(SpokenCommand(text: l)) else { return nil }
        let word = g[0].isEmpty ? g[1] : g[0]
        guard let n = SpeechText.ordinals[word] ?? SpeechText.number(word), (1...9).contains(n), word != "a",
              word != "an", word != "new", word != "this" else { return nil }
        return [.action(.key("cmd+\(n)"))]
    }

    // MARK: - Keys

    private static let keyPrefixes = ["press the ", "press ", "hit the ", "hit ", "push the ", "push ", "key ",
                                      "tap the ", "tap "]
    /// Bare utterances that are a key on their own ("escape", "command t").
    private static let bareSpecialKeys: Set<String> = [
        "enter", "esc", "tab", "space", "delete", "forwarddelete", "up", "down", "left", "right", "home", "end",
        "pageup", "pagedown",
    ]

    private static func key(_ cmd: SpokenCommand) -> [InstantStep]? {
        let l = cmd.lower
        for p in keyPrefixes where l.hasPrefix(p) {
            var rest = String(l.dropFirst(p.count))
            // "press the delete button" is a button on screen, not the Delete key.
            if rest.hasSuffix(" button") || rest.hasSuffix(" link") { return nil }
            for s in [" keys", " key"] where rest.hasSuffix(s) { rest = String(rest.dropLast(s.count)); break }
            if let combo = KeyCombo.parse(rest) { return [.action(.key(combo))] }
            if let n = repeatedKey(rest) { return n }
            return nil
        }
        guard let combo = KeyCombo.parse(l) else { return nil }
        let parts = KeyCombo.parts(combo)
        let hasModifier = parts.contains { KeyCombo.modifierOrder.contains($0) }
        let isFunctionKey = parts.count == 1 && combo.count >= 2 && combo.hasPrefix("f") && Int(combo.dropFirst()) != nil
        if hasModifier || isFunctionKey || (parts.count == 1 && bareSpecialKeys.contains(combo)) {
            return [.action(.key(combo))]
        }
        return nil
    }

    /// "down arrow three times", "tab twice" -> the key repeated (at most 20).
    private static func repeatedKey(_ rest: String) -> [InstantStep]? {
        let words = rest.split(separator: " ").map(String.init)
        guard words.count >= 2 else { return nil }
        for cut in stride(from: words.count - 1, through: 1, by: -1) {
            let keyPart = words[..<cut].joined(separator: " ")
            let countPart = words[cut...].joined(separator: " ")
            if let combo = KeyCombo.parse(keyPart), let n = SpeechText.number(countPart), n >= 1 {
                return Array(repeating: .action(.key(combo)), count: min(n, 20))
            }
        }
        return nil
    }

    // MARK: - Web searches

    private static let siteAlternation: String = {
        let names = KnownSites.all.filter { $0.search != nil }.flatMap { $0.names }
        return names.sorted { $0.count > $1.count }
            .map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
    }()
    private static let searchOnSiteFor = Rx(#"^(?:search|look) (?:on |in )?(?:the )?("# + siteAlternation + #") for (.+)$"#)
    private static let searchXOnSite = Rx(#"^(?:search(?: for)?|look up|lookup|look for|find|google|play|watch|show me) (.+?) (?:on|in|at|using|with) (?:the )?("# + siteAlternation + #")(?: website| app)?$"#)
    private static let directions = Rx(#"^(?:get |show me )?directions to (.+)$"#)
    private static let findOnPage = Rx(#"^(?:find|search for|look for) (.+?) (?:on|in) (?:this|the) page$|^search (?:this|the) page for (.+)$"#)
    private static let plainSearch = Rx(#"^(?:search for|search the web for|search online for|search google for|web search for|web search|search|google|look up|lookup|do a search for|do a google search for)\s+(.+)$"#)
    private static let searchTarget = Rx(#"^(.+) (?:in|on|into|inside|within|using) (?:the |this |my )?(.+)$"#)
    private static let searchTargetWords: Set<String> = [
        "field", "box", "bar", "app", "window", "sidebar", "inbox", "folder", "list", "tab", "panel",
    ]
    private static let placeFor = Rx(#"^(.+?) for (.+)$"#)
    private static let localPlaceWords: Set<String> = [
        "files", "file", "documents", "docs", "messages", "mail", "email", "emails", "notes", "photos",
        "contacts", "calendar", "downloads", "desktop", "drive", "computer", "mac", "reminders", "chats",
    ]
    private static let browserSuffix = Rx(#"^(.+?) (?:on|in|using) (?:safari|chrome|google chrome|firefox|arc|edge|brave|the browser|my browser)$"#)

    private static func search(_ cmd: SpokenCommand) -> [InstantStep]? {
        // "search for lofi music and play the first video": a step after the search is the planner's
        // (live: the whole tail became the YouTube query and nothing was played).
        if hasFollowUp(cmd.lower) { return nil }
        if let g = findOnPage.groups(cmd) {
            let q = g[0].isEmpty ? g[1] : g[0]
            guard !q.isEmpty else { return nil }
            return [.action(.key("cmd+f")), .action(.type(q))]
        }
        if let g = searchOnSiteFor.groups(cmd) { return open(searchFor: g[1], site: KnownSites.site(named: g[0])) }
        if let g = searchXOnSite.groups(cmd) {
            // "play lofi on youtube": a results page doesn't play anything. The search opens and
            // the planner plays a result (InstantCommands.leadingOpen, playOnSite). "play the
            // first video on youtube" names something on screen: the planner's job.
            let playing = cmd.lower.hasPrefix("play ") || cmd.lower.hasPrefix("watch ")
            if playing && (playOnSite(cmd) != nil || vagueQuery(g[0])) { return nil }
            return open(searchFor: g[0], site: KnownSites.site(named: g[1]))
        }
        if let g = directions.groups(cmd) {
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: "-._~")
            guard let q = g[0].addingPercentEncoding(withAllowedCharacters: allowed), !q.isEmpty else { return nil }
            return [.action(.open("https://www.google.com/maps/dir/?api=1&destination=\(q)"))]
        }
        if let g = plainSearch.groups(cmd) {
            var q = g[0]
            // "search for cats in Safari" -> search "cats" (the browser is the default one).
            if let b = browserSuffix.groups(SpokenCommand(text: q)) { q = b[0] }
            // "search for cats in Finder" / "… in the search field" names a place on screen or
            // another app: that is the planner's job, not a Google search.
            if let t = searchTarget.groups(SpokenCommand(text: q)) {
                let place = t[1].lowercased()
                let last = place.split(separator: " ").last.map(String.init) ?? place
                if searchTargetWords.contains(last) || AppIndex.shared.appName(for: place) != nil { return nil }
            }
            // "search slack for the budget report", "search my documents for the contract":
            // a local place first, then the query. Never send that to the web.
            if let t = placeFor.groups(SpokenCommand(text: q)) {
                let place = t[0].lowercased()
                let last = place.split(separator: " ").last.map(String.init) ?? place
                // The bare verb ("search X for Y", not "search for …" / "google …") names the
                // place to search in; a known website was already handled above.
                let bareSearch = cmd.lower.hasPrefix("search ")
                    && !["search for ", "search the web ", "search online ", "search google "].contains { cmd.lower.hasPrefix($0) }
                if bareSearch || place.hasPrefix("my ") || searchTargetWords.contains(last) || localPlaceWords.contains(last)
                    || folderPath(place) != nil || AppIndex.shared.appName(for: place) != nil { return nil }
            }
            // "search for youtube" means open the site's search page? No: just search it.
            return open(searchFor: q, site: nil)
        }
        return nil
    }

    /// "search cats in Safari", "open youtube in Chrome", "go to apple.com on Edge": the web
    /// part opened in that browser. The browser is opened first, so the run's target app is
    /// the browser and the URL goes to it (not to the default browser).
    private static let inBrowserRx = Rx(#"^(.+?) (?:in|on|using|with|via) (?:the )?(safari|google chrome|chrome|firefox|arc|microsoft edge|edge|brave|opera|vivaldi)(?: browser| app)?$"#)
    private static let browserApps: [String: String] = [
        "safari": "Safari", "chrome": "Google Chrome", "google chrome": "Google Chrome", "firefox": "Firefox",
        "arc": "Arc", "edge": "Microsoft Edge", "microsoft edge": "Microsoft Edge", "brave": "Brave Browser",
        "opera": "Opera", "vivaldi": "Vivaldi",
    ]

    private static func inBrowser(_ cmd: SpokenCommand) -> [InstantStep]? {
        guard let g = inBrowserRx.groups(cmd), let wanted = browserApps[g[1].lowercased()],
              let app = AppIndex.shared.appName(for: wanted) else { return nil }
        let rest = SpokenCommand(text: g[0])
        guard let steps = search(rest) ?? openOrSwitch(rest), steps.count == 1,
              case .action(.open(let url)) = steps[0], url.hasPrefix("http") else { return nil }
        return [.action(.open(app)), .action(.open(url))]
    }

    /// "go to youtube.com and search for lo-fi", "open amazon then look up headphones": the
    /// site named first is where the search goes (not Google). `play`: "open youtube and play
    /// lofi" - the site's search opens and a result still has to be played.
    private static let siteThenVerb = Rx(#"^(open|go to|goto|go on|visit|navigate to|pull up|bring up|load|launch)\s+(?:up\s+)?(.+?)\s*(?:,?\s+and\s+then\s+|,?\s+and\s+|,?\s+then\s+|,\s+|\s+)(search for|search|look up|look for|find|play|watch|listen to)\s+(.+)$"#)

    static func siteSearch(_ cmd: SpokenCommand) -> (url: String, play: Bool, query: String)? {
        guard let g = siteThenVerb.groups(cmd), let site = siteNamed(g[1]), site.search != nil else { return nil }
        // "open maps and search for coffee": "open" + an app's name means the app (as in
        // openOrSwitch); "go to maps" means the site.
        let opening = ["open", "launch", "load", "pull up", "bring up"].contains(g[0].lowercased())
        if opening && AppIndex.shared.exactAppName(for: g[1]) != nil { return nil }
        let verb = g[2].lowercased()
        var query = g[3]
        if hasFollowUp(query) { return nil }
        // "… and search for cats on it", "… and play lofi there"
        for tail in [" on it", " on there", " there", " on the site", " on youtube", " in it"] where query.lowercased().hasSuffix(tail) {
            query = String(query.dropLast(tail.count))
        }
        // "open youtube and play the first video": something on the page, not a search.
        guard !vagueQuery(query), let url = KnownSites.searchURL(query, on: site) else { return nil }
        return (url, ["play", "watch", "listen to"].contains(verb), query)
    }

    /// "play lofi on youtube", "watch the trailer on netflix": that site's search, to play from.
    static func playOnSite(_ cmd: SpokenCommand) -> (url: String, play: Bool, query: String)? {
        guard cmd.lower.hasPrefix("play ") || cmd.lower.hasPrefix("watch "), let g = searchXOnSite.groups(cmd),
              !vagueQuery(g[0]), let site = KnownSites.site(named: g[1]),
              let url = KnownSites.searchURL(g[0], on: site) else { return nil }
        return (url, true, g[0])
    }

    /// "lofi music and play the first video", "cats, then open the second result": a query followed by
    /// another step (a joiner, then an action verb). "salt and pepper", "tom and jerry" are plain queries.
    static func hasFollowUp(_ text: String) -> Bool {
        let l = " " + text.lowercased() + " "
        let verbs: Set<String> = ["play", "click", "open", "select", "watch", "pin", "save", "subscribe", "like", "download",
                                  "add", "send", "start", "pick", "choose", "tap", "press", "show", "tell", "copy", "share",
                                  "close", "delete", "make", "write", "type", "listen", "follow", "reply", "bookmark"]
        for join in [" and then ", " then ", " and ", ", "] {
            var from = l.startIndex
            while let r = l.range(of: join, range: from..<l.endIndex) {
                let next = l[r.upperBound...].split(separator: " ").first.map(String.init) ?? ""
                if verbs.contains(next) { return true }
                from = r.upperBound
            }
        }
        return false
    }

    /// "the first video", "the top result", "it", "something": what is on screen, not a query.
    static func vagueQuery(_ q: String) -> Bool {
        let w = q.lowercased().split(separator: " ").map(String.init)
        guard let first = w.first else { return true }
        let generic: Set<String> = ["it", "this", "that", "something", "anything", "one", "them", "these", "those"]
        if w.count == 1 && generic.contains(first) { return true }
        let positions: Set<String> = ["first", "second", "third", "fourth", "fifth", "last", "top", "next", "previous",
                                      "latest", "newest", "recent", "random", "same"]
        let lead: Set<String> = ["the", "a", "an", "this", "that", "my", "some", "any"]
        return lead.contains(first) && w.count <= 4 && w.dropFirst().contains { positions.contains($0) || generic.contains($0) }
            || ["a video", "the video", "a song", "the song", "some videos", "a random video", "something good"].contains(w.joined(separator: " "))
    }

    /// A known site by its spoken name ("youtube") or address ("youtube.com", "www.youtube.com").
    static func siteNamed(_ raw: String) -> KnownSites.Site? {
        if let s = KnownSites.site(named: raw) { return s }
        guard let u = SpeechText.webAddress(raw), let host = URL(string: u)?.host?.lowercased() else { return nil }
        let bare = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        return KnownSites.all.first { s in
            guard let h = URL(string: s.home)?.host?.lowercased() else { return false }
            return (h.hasPrefix("www.") ? String(h.dropFirst(4)) : h) == bare
        }
    }

    private static func open(searchFor query: String, site: KnownSites.Site?) -> [InstantStep]? {
        let q = query.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
        guard !q.isEmpty, let url = KnownSites.searchURL(q, on: site) else { return nil }
        return [.action(.open(url))]
    }

    // MARK: - Open, go to, switch to, quit

    private static let openRx = Rx(#"^(?:open|launch|start|run|fire up|bring up|load|start up|open up|boot up)\s+(?:up\s+)?(.+)$"#)
    private static let goRx = Rx(#"^(?:go to|goto|go on|visit|navigate to|take me to|head to|head over to|pull up|browse to)\s+(.+)$"#)
    private static let switchRx = Rx(#"^(?:switch to|switch over to|switch back to|change to|bring|focus on|focus|activate|show me|go back to)\s+(.+?)(?: to the front| to front| window)?$"#)
    private static let quitRx = Rx(#"^(?:quit|close|exit|kill|shut down|close out of|force close)\s+(.+)$"#)

    private static let folders: [String: String] = [
        "downloads": "Downloads", "documents": "Documents", "desktop": "Desktop", "pictures": "Pictures",
        "movies": "Movies", "music": "Music", "home": "", "applications": "/Applications",
        "public": "Public", "library": "Library", "trash": ".Trash", "trash can": ".Trash",
    ]

    /// "downloads", "my downloads folder", "the documents folder" -> an absolute path.
    static func folderPath(_ raw: String) -> String? {
        var n = raw.lowercased()
        for p in ["the ", "my "] where n.hasPrefix(p) { n = String(n.dropFirst(p.count)) }
        let explicit = n.hasSuffix(" folder") || n.hasSuffix(" directory")
        for s in [" folder", " directory"] where n.hasSuffix(s) { n = String(n.dropLast(s.count)) }
        // "down loads", "desk top": speech-to-text split the word.
        let joined = n.replacingOccurrences(of: " ", with: "")
        if folders[n] == nil, folders[joined] != nil { n = joined }
        // "music", "desktop", "home" alone mean apps or other things; require "folder" for those.
        if !explicit && ["music", "desktop", "home", "pictures", "movies", "public", "library"].contains(n) { return nil }
        guard let rel = folders[n] else { return nil }
        if rel.hasPrefix("/") { return rel }
        return rel.isEmpty ? NSHomeDirectory() : NSHomeDirectory() + "/" + rel
    }

    /// Words that mean the user is talking about something on screen, not an app or site.
    private static let screenWords: Set<String> = [
        "link", "links", "button", "tab", "file", "files", "folder", "document", "email", "message", "page",
        "it", "this", "that", "first", "second", "third", "fourth", "fifth", "last", "next", "previous",
        "new", "one", "item", "result", "results", "video", "image", "picture", "menu", "settings for",
    ]

    private static func mentionsScreen(_ s: String) -> Bool {
        let words = s.lowercased().split(separator: " ").map(String.init)
        return words.contains { screenWords.contains($0) }
    }

    private static func openOrSwitch(_ cmd: SpokenCommand) -> [InstantStep]? {
        if let g = openRx.groups(cmd) {
            let t = g[0]
            if let path = folderPath(t) { return [.action(.open(path))] }
            if let url = SpeechText.webAddress(t) { return [.action(.open(url))] }
            if let app = AppIndex.shared.appName(for: t) { return [.action(.open(app))] }
            if let site = KnownSites.site(named: t), !mentionsScreen(t) { return [.action(.open(site.home))] }
            return nil
        }
        if let g = goRx.groups(cmd) {
            let t = g[0]
            if let url = SpeechText.webAddress(t) { return [.action(.open(url))] }
            if let site = KnownSites.site(named: t), !mentionsScreen(t) { return [.action(.open(site.home))] }
            if let path = folderPath(t) { return [.action(.open(path))] }
            if let app = AppIndex.shared.appName(for: t) { return [.action(bringForward(app))] }
            return nil
        }
        if let g = switchRx.groups(cmd) {
            let t = g[0]
            if mentionsScreen(t) { return nil }
            if let app = AppIndex.shared.appName(for: t) { return [.action(bringForward(app))] }
            return nil
        }
        if let g = quitRx.groups(cmd) {
            let t = g[0]
            if mentionsScreen(t) { return nil }
            if let app = AppIndex.shared.appName(for: t) { return [.action(.quit(app))] }
            return nil
        }
        return nil
    }

    /// Switch to a running app; open it when it isn't running yet.
    private static func bringForward(_ app: String) -> Action {
        return AppIndex.isRunning(app) ? .switchTo(app) : .open(app)
    }

    // MARK: - Typing

    static let typeRx = Rx(#"^(?:type|type out|dictate)[:,]?\s+(.+)$"#)
    /// "… into the search field", "… in the chat box": the text names where it goes.
    private static let typeTargetTail = Rx(#"\s(?:in|into|on|inside)\s+(?:the\s+|this\s+|that\s+|my\s+)?(?:[\w'-]+\s+){0,3}(?:field|box|bar|area|input|window|chat|tab|textbox|form|editor|document|terminal)$"#)
    /// "… and send it", "… and press enter": more than typing.
    private static let typeSendTail = Rx(#"\band\s+(?:then\s+)?(?:send|submit|post|enter|press enter|hit enter|hit return|press return)(?:\s|$)"#)
    /// "a message to John saying …": a task, not the text itself.
    private static let typeComposeHead = Rx(#"^(?:a|an|the)\s+(?:message|email|e-mail|mail|text|reply|note|comment|tweet|post|dm)\s+(?:to|for|saying|that says)\b"#)

    private static func type(_ cmd: SpokenCommand) -> [InstantStep]? {
        // The text comes from what was heard (only the start cleaned), so trailing words and
        // ? or ! stay: "type see you now", "type are you coming?", "type thank you".
        let heard = cmd.raw.map { SpokenCommand(text: SpeechText.cleanLeading($0)) }
        guard let g = heard.flatMap({ typeRx.groups($0) }) ?? typeRx.groups(cmd) else { return nil }
        var text = g[0]
        // A full stop, comma or colon at the very end is speech-to-text punctuation.
        while let last = text.last, ".,;:…".contains(last) { text.removeLast() }
        text = text.trimmingCharacters(in: .whitespaces)
        let low = text.lowercased()
        // "type in the search box cats" names a target: let the planner find it.
        for p in ["in the ", "into the ", "in ", "into ", "on the ", "the word ", "the words "] where low.hasPrefix(p) {
            if p.hasPrefix("the word") { text = String(text.dropFirst(p.count)); break }
            return nil
        }
        // "type cats into the search field", "type hello and send it", "type a message to
        // John saying I'm late": a target or a second step - the planner's job.
        let lowTrimmed = low.trimmingCharacters(in: CharacterSet(charactersIn: "?!"))
        if typeTargetTail.matches(lowTrimmed) || typeSendTail.matches(low) || typeComposeHead.matches(low) { return nil }
        // Quoted text: type "hello world"
        if text.count >= 2, let f = text.first, let l = text.last, (f == "\"" && l == "\"") || (f == "'" && l == "'") {
            text = String(text.dropFirst().dropLast())
        }
        guard !text.isEmpty, text.count <= 2000 else { return nil }
        return [.action(.type(text))]
    }

    // MARK: - Click a labelled element

    private static let clickRx = Rx(#"^(double click|double-click|doubleclick|right click|right-click|rightclick|click|click on|tap|tap on|press|hit|push|left click)\s+(?:on\s+)?(?:the\s+)?(.+?)$"#)
    private static let calledRx = Rx(#"^(?:link|button|tab|item|option|checkbox|menu item|icon)?\s*(?:that says|called|named|labeled|labelled|titled|with the text|saying)\s+(.+)$"#)

    private static func clickLabel(_ cmd: SpokenCommand) -> [InstantStep]? {
        guard let g = clickRx.groups(cmd) else { return nil }
        let verb = g[0].lowercased()
        var label = g[1]
        if let c = calledRx.groups(SpokenCommand(text: label)) { label = c[0] }
        for s in [" button", " link", " tab", " menu item", " menu", " item", " option", " checkbox", " icon", " box"]
        where label.lowercased().hasSuffix(s) && label.count > s.count + 1 {
            label = String(label.dropLast(s.count))
        }
        label = label.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
        let words = label.lowercased().split(separator: " ").map(String.init)
        guard !label.isEmpty, words.count <= 6 else { return nil }
        // Positions, pronouns and descriptions need the planner.
        let vague: Set<String> = ["first", "second", "third", "fourth", "fifth", "last", "next", "previous", "it",
                                  "this", "that", "here", "there", "top", "bottom", "left", "right", "blue", "red",
                                  "green", "big", "small", "button", "link", "one", "thing", "and", "then"]
        if words.contains(where: { vague.contains($0) }) { return nil }
        let button: MouseButton = verb.hasPrefix("right") ? .right : .left
        let count = verb.hasPrefix("double") ? 2 : 1
        return [.clickLabel(label, button, count)]
    }
}
