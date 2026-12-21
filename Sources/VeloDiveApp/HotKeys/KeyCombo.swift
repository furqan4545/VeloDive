// A key + Carbon modifiers, how to show it ("⌃⌥Space"), and whether macOS itself uses it.
// A combo can also be modifier keys alone, held together ("fn + ⌃", the talk default since
// 21 Dec 2026): keyCode is then KeyCombo.noKey and fn is KeyCombo.fnMask. Those can't be Carbon
// hot keys; ModifierChordMonitor watches them instead.

import AppKit
import Carbon

struct KeyCombo: Equatable {
    var keyCode: UInt32
    var carbonModifiers: UInt32

    /// "No key": the combo is its modifiers alone.
    static let noKey: UInt32 = 0xFFFF
    /// fn (Globe) in Carbon's modifier layout (kEventKeyModifierFnMask).
    static let fnMask: UInt32 = 0x20000

    /// Hold fn and Control together.
    static let talkDefault = KeyCombo(keyCode: noKey, carbonModifiers: fnMask | UInt32(controlKey))
    static let commandPanel = KeyCombo(keyCode: UInt32(kVK_ANSI_K), carbonModifiers: UInt32(controlKey | optionKey))
    /// Turns hands-free listening on and off.
    static let handsFree = KeyCombo(keyCode: UInt32(kVK_ANSI_H), carbonModifiers: UInt32(controlKey | optionKey))

    var isModifierOnly: Bool { keyCode == KeyCombo.noKey }

    /// The modifiers in Apple's order, as symbols: ["fn", "⌃", "⌥"].
    private var modifierSymbols: [String] {
        var parts: [String] = []
        if carbonModifiers & KeyCombo.fnMask != 0 { parts.append("fn") }
        if carbonModifiers & UInt32(controlKey) != 0 { parts.append("⌃") }
        if carbonModifiers & UInt32(optionKey) != 0 { parts.append("⌥") }
        if carbonModifiers & UInt32(shiftKey) != 0 { parts.append("⇧") }
        if carbonModifiers & UInt32(cmdKey) != 0 { parts.append("⌘") }
        return parts
    }

    /// "⌃⌥Space" in Apple's modifier order (⌃ ⌥ ⇧ ⌘); modifiers alone read "fn + ⌃".
    var display: String {
        if isModifierOnly { return modifierSymbols.joined(separator: " + ") }
        var s = ""
        if carbonModifiers & UInt32(controlKey) != 0 { s += "⌃" }
        if carbonModifiers & UInt32(optionKey) != 0 { s += "⌥" }
        if carbonModifiers & UInt32(shiftKey) != 0 { s += "⇧" }
        if carbonModifiers & UInt32(cmdKey) != 0 { s += "⌘" }
        return s + KeyCombo.keyName(keyCode)
    }

    /// Spoken form for VoiceOver: "Control Option Space".
    var spoken: String {
        var parts: [String] = []
        if carbonModifiers & KeyCombo.fnMask != 0 { parts.append("fn") }
        if carbonModifiers & UInt32(controlKey) != 0 { parts.append("Control") }
        if carbonModifiers & UInt32(optionKey) != 0 { parts.append("Option") }
        if carbonModifiers & UInt32(shiftKey) != 0 { parts.append("Shift") }
        if carbonModifiers & UInt32(cmdKey) != 0 { parts.append("Command") }
        if !isModifierOnly { parts.append(KeyCombo.keyName(keyCode)) }
        return parts.joined(separator: " ")
    }

    /// NSMenuItem modifier mask for showing the combo in a menu.
    var menuModifiers: NSEvent.ModifierFlags {
        var f: NSEvent.ModifierFlags = []
        if carbonModifiers & UInt32(controlKey) != 0 { f.insert(.control) }
        if carbonModifiers & UInt32(optionKey) != 0 { f.insert(.option) }
        if carbonModifiers & UInt32(shiftKey) != 0 { f.insert(.shift) }
        if carbonModifiers & UInt32(cmdKey) != 0 { f.insert(.command) }
        return f
    }

    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var m: UInt32 = 0
        if flags.contains(.function) { m |= fnMask }
        if flags.contains(.control) { m |= UInt32(controlKey) }
        if flags.contains(.option) { m |= UInt32(optionKey) }
        if flags.contains(.shift) { m |= UInt32(shiftKey) }
        if flags.contains(.command) { m |= UInt32(cmdKey) }
        return m
    }

    private static let special: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Escape: "⎋", kVK_Delete: "⌫",
        kVK_ForwardDelete: "⌦", kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑",
        kVK_DownArrow: "↓", kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
        kVK_ANSI_KeypadEnter: "⌤",
    ]

    /// The character a key code types on the current keyboard layout ("K" for kVK_ANSI_K on QWERTY).
    static func keyName(_ keyCode: UInt32) -> String {
        if let s = special[Int(keyCode)] { return s }
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return "Key \(keyCode)"
        }
        let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
        var deadKeys: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var length = 0
        let status = data.withUnsafeBytes { raw -> OSStatus in
            guard let layout = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return -1 }
            return UCKeyTranslate(layout, UInt16(keyCode), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                  OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeys, chars.count, &length, &chars)
        }
        guard status == noErr, length > 0 else { return "Key \(keyCode)" }
        return String(utf16CodeUnits: chars, count: length).uppercased()
    }

    /// Shortcuts the recorder refuses: macOS or every app already uses them.
    var isReserved: Bool {
        if isModifierOnly { return false }
        let cmd = UInt32(cmdKey), shift = UInt32(shiftKey), ctrl = UInt32(controlKey), opt = UInt32(optionKey)
        let reserved: [(Int, UInt32)] = [
            (kVK_ANSI_Q, cmd), (kVK_ANSI_W, cmd), (kVK_ANSI_H, cmd), (kVK_ANSI_M, cmd), (kVK_Tab, cmd),
            (kVK_Space, cmd), (kVK_Space, cmd | opt), (kVK_ANSI_Q, ctrl | cmd), (kVK_ANSI_Q, shift | cmd),
            (kVK_Escape, opt | cmd), (kVK_ANSI_3, shift | cmd), (kVK_ANSI_4, shift | cmd), (kVK_ANSI_5, shift | cmd),
            (kVK_ANSI_C, cmd), (kVK_ANSI_V, cmd), (kVK_ANSI_X, cmd), (kVK_ANSI_Z, cmd), (kVK_ANSI_A, cmd),
            (kVK_ANSI_Comma, cmd), (kVK_Space, ctrl | cmd), (kVK_ANSI_K, ctrl | opt), (kVK_ANSI_H, ctrl | opt),
        ]
        return reserved.contains { $0.0 == Int(keyCode) && $0.1 == carbonModifiers }
    }

    /// Needs ⌃ or ⌘. Option-only and Option+Shift-only combos are reported to be refused by
    /// RegisterEventHotKey on macOS 15+ (study app-shell.json), and they clash with typing
    /// special characters anyway.
    var hasUsableModifiers: Bool {
        return carbonModifiers & UInt32(controlKey) != 0 || carbonModifiers & UInt32(cmdKey) != 0
    }

    /// True when macOS uses this combo to switch keyboard input sources (symbolic hot keys
    /// 60 "previous source" = ⌃Space and 61 "next source" = ⌃⌥Space), which only matters
    /// with two or more keyboard input sources enabled.
    // Adapted from Freefall (MIT): app/Sources/FreefallCore/Shortcuts.swift:128-169 (also checks 61).
    var isUsedForInputSources: Bool {
        if isModifierOnly { return false }
        let sources = UserDefaults(suiteName: "com.apple.HIToolbox")?
            .array(forKey: "AppleEnabledInputSources") as? [[String: Any]] ?? []
        let keyboards = sources.filter { ($0["InputSourceKind"] as? String) != "Non Keyboard Input Method" }.count
        guard keyboards > 1 else { return false }
        let table = UserDefaults(suiteName: "com.apple.symbolichotkeys")?.dictionary(forKey: "AppleSymbolicHotKeys")
        // Symbolic hot key modifier flags use the NSEvent bit layout.
        let ctrl = 0x40000, opt = 0x80000, shift = 0x20000, cmd = 0x100000
        var mine = 0
        if carbonModifiers & UInt32(controlKey) != 0 { mine |= ctrl }
        if carbonModifiers & UInt32(optionKey) != 0 { mine |= opt }
        if carbonModifiers & UInt32(shiftKey) != 0 { mine |= shift }
        if carbonModifiers & UInt32(cmdKey) != 0 { mine |= cmd }
        let defaults: [String: (Int, Int)] = ["60": (kVK_Space, ctrl), "61": (kVK_Space, ctrl | opt)]
        for (id, def) in defaults {
            var key = def.0, mods = def.1
            if let entry = table?[id] as? [String: Any] {
                guard (entry["enabled"] as? NSNumber)?.boolValue == true else { continue }
                let p = ((entry["value"] as? [String: Any])?["parameters"] as? [NSNumber]) ?? []
                if p.count >= 3 { key = p[1].intValue; mods = p[2].intValue & (ctrl | opt | shift | cmd) }
            }
            if key == Int(keyCode) && mods == mine { return true }
        }
        return false
    }
}
