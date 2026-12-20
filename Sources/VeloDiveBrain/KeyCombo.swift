// Key combo names: one canonical spelling for every key the brain can ask the executor to press.
//
// Canonical form (what Action.key carries): modifiers first in the order cmd, shift, option,
// ctrl, fn, then exactly one key, joined with "+". Examples: "cmd+t", "cmd+shift+4", "enter",
// "esc", "ctrl+tab", "option+cmd+esc" is written "cmd+option+esc".
// Key names follow the brief's examples: "enter" is the Return key, "esc" is Escape,
// "delete" is Backspace, "forwarddelete" is Delete (⌦).
// Key alias table adapted from Freefall (MIT): src/freefall/act/keys.py

import Foundation
import VeloDiveShared

enum KeyCombo {
    /// Modifiers in canonical output order.
    static let modifierOrder = ["cmd", "shift", "option", "ctrl", "fn"]

    private static let modifierAliases: [String: String] = [
        "cmd": "cmd", "command": "cmd", "commandkey": "cmd", "⌘": "cmd", "meta": "cmd", "super": "cmd",
        "shift": "shift", "⇧": "shift",
        "option": "option", "opt": "option", "alt": "option", "⌥": "option",
        "ctrl": "ctrl", "control": "ctrl", "ctl": "ctrl", "⌃": "ctrl",
        "fn": "fn", "function": "fn",
    ]

    /// Every non-modifier key name we accept, mapped to its canonical name.
    private static let keyAliases: [String: String] = {
        var m: [String: String] = [
            "enter": "enter", "return": "enter", "ret": "enter", "↩": "enter", "⏎": "enter",
            "esc": "esc", "escape": "esc", "⎋": "esc",
            "tab": "tab", "⇥": "tab",
            "space": "space", "spacebar": "space",
            "delete": "delete", "backspace": "delete", "bksp": "delete", "⌫": "delete",
            "forwarddelete": "forwarddelete", "del": "forwarddelete", "⌦": "forwarddelete",
            "up": "up", "uparrow": "up", "arrowup": "up", "↑": "up",
            "down": "down", "downarrow": "down", "arrowdown": "down", "↓": "down",
            "left": "left", "leftarrow": "left", "arrowleft": "left", "←": "left",
            "right": "right", "rightarrow": "right", "arrowright": "right", "→": "right",
            "home": "home", "end": "end",
            "pageup": "pageup", "pgup": "pageup", "pagedown": "pagedown", "pgdn": "pagedown",
            "comma": ",", "period": ".", "dot": ".", "fullstop": ".", "slash": "/", "forwardslash": "/",
            "backslash": "\\", "semicolon": ";", "quote": "'", "apostrophe": "'",
            "minus": "-", "dash": "-", "hyphen": "-", "equals": "=", "equal": "=", "plus": "=",
            "leftbracket": "[", "openbracket": "[", "rightbracket": "]", "closebracket": "]",
            "backtick": "`", "grave": "`",
            "eject": "eject", "power": "power",
            "capslock": "capslock", "help": "help",
            "volumeup": "volumeup", "volumedown": "volumedown", "mute": "mute",
        ]
        for c in "abcdefghijklmnopqrstuvwxyz0123456789" { m[String(c)] = String(c) }
        for p in [",", ".", "/", "\\", ";", "'", "-", "=", "[", "]", "`"] { m[p] = p }
        m["+"] = "="     // the + key is shift+= ; cmd+plus means zoom in, which macOS maps to cmd+=
        for n in 1...20 { m["f\(n)"] = "f\(n)" }
        let words = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine"]
        for (i, w) in words.enumerated() { m[w] = String(i) }
        return m
    }()

    static func isModifier(_ token: String) -> Bool {
        return modifierAliases[token.lowercased()] != nil
    }

    /// Canonical key name for one token ("Return" -> "enter"), or nil if unknown.
    static func keyName(_ token: String) -> String? {
        let t = token.lowercased().replacingOccurrences(of: "_", with: "")
        return keyAliases[t]
    }

    /// Parses a combo written by a model or typed: "cmd+t", "Command+Shift+T", "ctrl-tab",
    /// "cmd t", "Return", "⌘⇧T". Returns the canonical string, or nil when any part is
    /// unknown, there is no main key, or there is more than one main key.
    static func parse(_ text: String) -> String? {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        // Symbol modifiers written without separators: ⌘⇧T
        for sym in ["⌘", "⇧", "⌥", "⌃"] { s = s.replacingOccurrences(of: sym, with: " \(sym) ") }
        // "cmd++" means cmd and the plus key.
        if s.hasSuffix("++") { s = String(s.dropLast(2)) + " plus" }
        else if s == "+" { s = "plus" }
        var tokens: [String] = []
        var current = ""
        for ch in s {
            if ch == "+" || ch == " " || ch == "\t" {
                if !current.isEmpty { tokens.append(current); current = "" }
            } else if ch == "-" && !current.isEmpty && isModifier(current) {
                // "ctrl-tab": a dash right after a modifier is a separator.
                tokens.append(current); current = ""
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return combo(fromTokens: tokens)
    }

    /// Builds a canonical combo from separate tokens (spoken words already split).
    /// Multi-word key names ("page down", "up arrow", "forward delete") are joined first.
    static func combo(fromTokens raw: [String]) -> String? {
        var tokens = raw.map { $0.lowercased() }.filter { !$0.isEmpty && $0 != "key" && $0 != "the" }
        // Join two-word key names.
        let pairs: [(String, String, String)] = [
            ("page", "up", "pageup"), ("page", "down", "pagedown"), ("forward", "delete", "forwarddelete"),
            ("space", "bar", "space"), ("back", "space", "delete"), ("up", "arrow", "up"),
            ("down", "arrow", "down"), ("left", "arrow", "left"), ("right", "arrow", "right"),
            ("arrow", "up", "up"), ("arrow", "down", "down"), ("arrow", "left", "left"),
            ("arrow", "right", "right"), ("left", "bracket", "["), ("right", "bracket", "]"),
            ("open", "bracket", "["), ("close", "bracket", "]"), ("full", "stop", "."),
            ("forward", "slash", "/"), ("caps", "lock", "capslock"), ("f", "1", "f1"),
        ]
        var i = 0
        var joined: [String] = []
        while i < tokens.count {
            if i + 1 < tokens.count {
                if let p = pairs.first(where: { $0.0 == tokens[i] && $0.1 == tokens[i + 1] }) {
                    joined.append(p.2); i += 2; continue
                }
                // "f 5" -> "f5"
                if tokens[i] == "f", let n = Int(tokens[i + 1]), (1...20).contains(n) {
                    joined.append("f\(n)"); i += 2; continue
                }
            }
            joined.append(tokens[i]); i += 1
        }
        tokens = joined
        // "plus" between two keys is a separator; at the end it is the plus key.
        tokens = tokens.enumerated().compactMap { idx, t in
            (t == "plus" && idx < tokens.count - 1) ? nil : t
        }
        var mods = Set<String>()
        var key: String?
        for t in tokens {
            if let m = modifierAliases[t] { mods.insert(m); continue }
            guard key == nil, let k = keyName(t) else { return nil }
            key = k
        }
        guard let k = key else { return nil }
        let ordered = modifierOrder.filter { mods.contains($0) }
        return (ordered + [k]).joined(separator: "+")
    }

    /// The set of key names in a canonical combo, for safety matching.
    static func parts(_ canonical: String) -> Set<String> {
        // Split on "+" but keep "=" etc. intact (canonical never contains a literal "+").
        return Set(canonical.lowercased().split(separator: "+").map(String.init))
    }
}
