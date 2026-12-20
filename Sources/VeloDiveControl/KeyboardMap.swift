// Key names and combos -> virtual key codes, following the user's keyboard layout.
//
// Virtual key codes are positions, not letters: on AZERTY code 0 is "q", so "cmd+a"
// must not blindly send code 0 (that would be cmd+q). Character keys go through a
// table built with UCKeyTranslate over the plain/Shift/Option layers of the active
// layout (ASCII-capable layout merged in, so cmd+c works on Cyrillic). Carbon's TIS
// calls must run on the main thread, so the table is built there (at warm-up and on
// kTISNotifySelectedKeyboardInputSourceChanged) and read under a lock from any
// thread. Until it is built, a US ANSI table is used (never main.sync: that is the
// deadlock Freefall's KeyboardLayout risked).

import AppKit
import Carbon
import CoreGraphics
import VeloDiveShared

struct KeyStroke: Equatable {
    let code: CGKeyCode
    let flags: CGEventFlags
}

/// A parsed combo such as "cmd+shift+t": modifiers in press order plus at most one key.
struct KeyCombo {
    enum Modifier: String {
        case control, option, shift, command, fn

        var code: CGKeyCode {
            switch self {
            case .command: return 55
            case .shift: return 56
            case .option: return 58
            case .control: return 59
            case .fn: return 63
            }
        }
        var flag: CGEventFlags {
            switch self {
            case .command: return .maskCommand
            case .shift: return .maskShift
            case .option: return .maskAlternate
            case .control: return .maskControl
            case .fn: return .maskSecondaryFn
            }
        }
        var symbol: String {
            switch self {
            case .control: return "⌃"
            case .option: return "⌥"
            case .shift: return "⇧"
            case .command: return "⌘"
            case .fn: return "fn "
            }
        }
    }

    var modifiers: [Modifier]
    var keyName: String?          // "t", "return", "f5", "+", ... nil for a lone modifier
    var stroke: KeyStroke?        // resolved main key (code + flags it needs, e.g. ⇧ for "?")

    func has(_ m: Modifier) -> Bool { modifiers.contains(m) }

    /// Flags for the main key: explicit modifiers + what the key itself needs.
    var flags: CGEventFlags {
        var f = CGEventFlags()
        for m in modifiers { f.insert(m.flag) }
        if let s = stroke { f.insert(s.flags) }
        return f
    }

    var isPlain: Bool { modifiers.isEmpty }
    var isReturn: Bool { isPlain && keyName == "return" }
    var isEscape: Bool { isPlain && keyName == "escape" }

    /// "⌘⇧T", "↩", "⌥⌘⎋".
    var display: String {
        let order: [Modifier] = [.fn, .control, .option, .shift, .command]
        var s = order.filter(has).map { $0.symbol }.joined()
        if let k = keyName { s += KeyboardMap.displayName(k) }
        return s
    }
}

final class KeyboardMap {
    static let shared = KeyboardMap()

    private let lock = NSLock()
    private var table: [String: KeyStroke] = [:]
    private var layoutID = ""
    private var built = false
    private var observer: NSObjectProtocol?

    private init() {
        let name = Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String)
        observer = DistributedNotificationCenter.default().addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            self?.rebuildOnMain(force: true)
        }
    }

    /// Builds the layout table on the main thread (now if called there, else soon).
    func warmUp() {
        if Thread.isMainThread { rebuildOnMain(force: false) }
        else { DispatchQueue.main.async { self.rebuildOnMain(force: false) } }
    }

    var isBuilt: Bool { lock.lock(); defer { lock.unlock() }; return built }
    var currentLayoutID: String { lock.lock(); defer { lock.unlock() }; return layoutID }

    /// The stroke that types `char` on the current layout (any thread).
    func stroke(for char: String) -> KeyStroke? {
        let c = char.lowercased()
        lock.lock()
        let hit = built ? table[c] : nil
        let isBuilt = built
        lock.unlock()
        if let h = hit { return h }
        if !isBuilt { warmUp() }
        return KeyboardMap.ansi[c]
    }

    // MARK: Parsing

    /// Parses "cmd+shift+t", "⌘T", "cmd-t", "enter", "page down". nil + reason when unknown.
    func parse(_ text: String) -> (combo: KeyCombo?, error: String?) {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        s = s.replacingOccurrences(of: "–", with: "-").replacingOccurrences(of: "—", with: "-")
        guard !s.isEmpty else { return (nil, "No key was given.") }
        var mods: [KeyCombo.Modifier] = []
        func addMod(_ m: KeyCombo.Modifier) { if !mods.contains(m) { mods.append(m) } }

        // Leading symbols: "⌘⇧t".
        while let f = s.first, let m = KeyboardMap.symbolModifiers[f], s.count > 1 {
            addMod(m)
            s.removeFirst()
            s = s.trimmingCharacters(in: CharacterSet(charactersIn: " +-"))
        }

        var tokens: [String]
        if s.count == 1 {
            tokens = [s]
        } else if s.contains("+") {
            tokens = s.components(separatedBy: "+").map { $0.trimmingCharacters(in: .whitespaces) }
            if s.hasSuffix("++") || s.hasSuffix("+ +") { tokens = tokens.filter { !$0.isEmpty } + ["+"] }
            else if tokens.last == "" { return (nil, "The combo “\(text)” has no key after the last +.") }
            tokens = tokens.filter { !$0.isEmpty }
        } else {
            tokens = [s]
            for sep in ["-", " "] where s.contains(sep) {
                let parts = s.components(separatedBy: sep).filter { !$0.isEmpty }
                if s.hasSuffix("--") && sep == "-" {
                    let head = parts
                    if head.allSatisfy({ KeyboardMap.modifierNames[$0] != nil }) { tokens = head + ["-"]; break }
                }
                if parts.count > 1, parts.dropLast().allSatisfy({ KeyboardMap.modifierNames[$0] != nil }) {
                    tokens = parts
                    break
                }
            }
        }

        var keyTokens: [String] = []
        for t in tokens {
            if let m = KeyboardMap.modifierNames[t] { addMod(m) } else { keyTokens.append(t) }
        }
        var keyName: String? = nil
        if !keyTokens.isEmpty {
            let joined = keyTokens.joined(separator: keyTokens.count > 1 ? " " : "")
            guard let k = KeyboardMap.normalize(joined) ?? KeyboardMap.normalize(keyTokens.joined()) else {
                if let unknown = keyTokens.first(where: { KeyboardMap.normalize($0) == nil }) {
                    return (nil, "I don't know the key “\(unknown)”.")
                }
                return (nil, "Press one key at a time (got “\(text)”).")
            }
            keyName = k
        }
        guard keyName != nil || !mods.isEmpty else { return (nil, "I don't know the key “\(text)”.") }

        var stroke: KeyStroke? = nil
        if let k = keyName, !KeyboardMap.refusedKeys.contains(k) {
            if let code = KeyboardMap.named[k] {
                stroke = KeyStroke(code: code, flags: KeyboardMap.implicitFlags(k))
            } else if k.count == 1, let st = self.stroke(for: k) {
                stroke = st
            } else {
                return (nil, "The key “\(k)” isn't on this keyboard layout.")
            }
        }
        return (KeyCombo(modifiers: mods, keyName: keyName, stroke: stroke), nil)
    }

    /// "Keys" that are system controls rather than key codes: the volume and mute keys
    /// (CoreAudio) and Caps Lock (a lock state, which a posted key event does not change).
    enum SystemKey: Equatable {
        case volumeUp, volumeDown, mute, capsLock
        case withModifiers(String)      // one of them with modifiers: not supported
    }

    /// The system key `text` names ("mute", "volume up", "volumeup", "caps lock"), or nil.
    static func systemKey(_ text: String) -> SystemKey? {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let parts = lower.components(separatedBy: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let last = parts.last else { return nil }
        let squeezed = last.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
        let key: SystemKey
        let name: String
        switch squeezed {
        case "volumeup", "soundup", "volup": key = .volumeUp; name = "the volume up key"
        case "volumedown", "sounddown", "voldown": key = .volumeDown; name = "the volume down key"
        case "mute", "volumemute": key = .mute; name = "the mute key"
        case "capslock", "caps", "⇪": key = .capsLock; name = "Caps Lock"
        default: return nil
        }
        return parts.count > 1 ? .withModifiers(name) : key
    }

    /// Chords VeloDive never sends, in any mode, to any target. Returns why, or nil.
    static func refusal(_ c: KeyCombo) -> String? {
        if let k = c.keyName, refusedKeys.contains(k) {
            return "VeloDive never sends the power or eject key (they sleep, restart or shut down the Mac)."
        }
        if c.keyName == "q", c.has(.command), c.has(.control) {
            return "VeloDive never sends \(c.display): it locks the Mac."
        }
        if c.keyName == "q", c.has(.command), c.has(.shift) {
            return "VeloDive never sends \(c.display): it logs you out."
        }
        if c.keyName == "escape", c.has(.command), c.has(.option) {
            return "VeloDive never sends \(c.display): it opens Force Quit."
        }
        return nil
    }

    // MARK: Tables

    /// Fixed codes for named keys (position independent of layout).
    static let named: [String: CGKeyCode] = [
        "return": 36, "keypadenter": 76, "tab": 48, "space": 49, "delete": 51, "forwarddelete": 117, "escape": 53,
        "left": 123, "right": 124, "down": 125, "up": 126, "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        "help": 114,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109,
        "f11": 103, "f12": 111, "f13": 105, "f14": 107, "f15": 113, "f16": 106, "f17": 64, "f18": 79, "f19": 80, "f20": 90,
    ]

    /// Real keyboards set these flags on navigation and function keys; some apps check them.
    static func implicitFlags(_ k: String) -> CGEventFlags {
        switch k {
        case "left", "right", "up", "down": return [.maskNumericPad, .maskSecondaryFn]
        case "home", "end", "pageup", "pagedown", "forwarddelete", "help": return .maskSecondaryFn
        default:
            if k.count >= 2, k.hasPrefix("f"), Int(k.dropFirst()) != nil { return .maskSecondaryFn }
            return []
        }
    }

    static let refusedKeys: Set<String> = ["power", "eject"]

    static let modifierNames: [String: KeyCombo.Modifier] = [
        "cmd": .command, "command": .command, "⌘": .command, "meta": .command, "super": .command, "win": .command,
        "windows": .command,
        "opt": .option, "option": .option, "alt": .option, "⌥": .option,
        "ctrl": .control, "control": .control, "ctl": .control, "⌃": .control,
        "shift": .shift, "⇧": .shift,
        "fn": .fn, "function": .fn, "globe": .fn,
    ]

    static let symbolModifiers: [Character: KeyCombo.Modifier] = [
        "⌘": .command, "⌥": .option, "⌃": .control, "⇧": .shift,
    ]

    static let aliases: [String: String] = [
        "enter": "return", "ret": "return", "↩": "return", "⏎": "return", "newline": "return",
        "esc": "escape", "⎋": "escape",
        "backspace": "delete", "bksp": "delete", "⌫": "delete", "back space": "delete",
        "del": "forwarddelete", "⌦": "forwarddelete", "forward delete": "forwarddelete", "fwddelete": "forwarddelete",
        "pgup": "pageup", "page up": "pageup", "pgdn": "pagedown", "pgdown": "pagedown", "page down": "pagedown",
        "arrowup": "up", "uparrow": "up", "up arrow": "up", "↑": "up",
        "arrowdown": "down", "downarrow": "down", "down arrow": "down", "↓": "down",
        "arrowleft": "left", "leftarrow": "left", "left arrow": "left", "←": "left",
        "arrowright": "right", "rightarrow": "right", "right arrow": "right", "→": "right",
        "spacebar": "space", "space bar": "space", "␣": "space",
        "plus": "+", "minus": "-", "dash": "-", "hyphen": "-", "comma": ",", "period": ".", "dot": ".", "slash": "/",
        "backslash": "\\", "semicolon": ";", "quote": "'", "apostrophe": "'", "backtick": "`", "grave": "`",
        "equal": "=", "equals": "=", "leftbracket": "[", "bracketleft": "[", "rightbracket": "]", "bracketright": "]",
        "question": "?", "questionmark": "?",
        "⏏": "eject", "media eject": "eject", "power button": "power",
        "keypad enter": "keypadenter", "numpad enter": "keypadenter",
    ]

    /// Lowercased canonical key name, or nil.
    static func normalize(_ raw: String) -> String? {
        let k = raw.trimmingCharacters(in: .whitespaces).lowercased()
        guard !k.isEmpty else { return nil }
        if let a = aliases[k] { return a }
        if named[k] != nil || refusedKeys.contains(k) { return k }
        if k.count == 1 { return k }
        return nil
    }

    static func displayName(_ k: String) -> String {
        switch k {
        case "return": return "↩"
        case "keypadenter": return "⌤"
        case "escape": return "⎋"
        case "tab": return "⇥"
        case "space": return "Space"
        case "delete": return "⌫"
        case "forwarddelete": return "⌦"
        case "left": return "←"
        case "right": return "→"
        case "up": return "↑"
        case "down": return "↓"
        case "pageup": return "PageUp"
        case "pagedown": return "PageDown"
        case "home": return "Home"
        case "end": return "End"
        default: return k.count <= 3 ? k.uppercased() : k.capitalized
        }
    }

    /// US ANSI positions: used only until the real layout table is built.
    static let ansi: [String: KeyStroke] = {
        let codes: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
            "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25,
            "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38,
            "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50, " ": 49,
        ]
        var t: [String: KeyStroke] = [:]
        for (k, c) in codes { t[k] = KeyStroke(code: c, flags: []) }
        let shifted: [String: String] = ["!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8",
                                         "(": "9", ")": "0", "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\",
                                         ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`"]
        for (k, base) in shifted { if let c = codes[base] { t[k] = KeyStroke(code: c, flags: .maskShift) } }
        return t
    }()

    // MARK: Layout table (main thread only)

    private func rebuildOnMain(force: Bool) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else {
            lock.lock(); built = true; lock.unlock()
            return
        }
        let id = TISGetInputSourceProperty(source, kTISPropertyInputSourceID)
            .map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String } ?? ""
        lock.lock()
        let unchanged = built && !force && id == layoutID && !table.isEmpty
        lock.unlock()
        if unchanged { return }
        let kbdType = UInt32(LMGetKbdType())
        var next = KeyboardMap.table(for: source, kbdType: kbdType)
        if let ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue() {
            for (k, v) in KeyboardMap.table(for: ascii, kbdType: kbdType) where next[k] == nil { next[k] = v }
        }
        if next.isEmpty { next = KeyboardMap.ansi }
        lock.lock()
        table = next
        layoutID = id
        built = true
        lock.unlock()
        Log.debug("keyboard layout \(id): \(next.count) keys", "control")
    }

    // Adapted from Freefall (MIT): app/Sources/FreefallClient/KeyboardLayout.swift:135-180
    private static func table(for source: TISInputSource, kbdType: UInt32) -> [String: KeyStroke] {
        guard let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return [:] }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        let shiftMod = UInt32((shiftKey >> 8) & 0xff)
        let optionMod = UInt32((optionKey >> 8) & 0xff)
        let layers: [(UInt32, CGEventFlags)] = [
            (0, []), (shiftMod, .maskShift), (optionMod, .maskAlternate), (shiftMod | optionMod, [.maskShift, .maskAlternate]),
        ]
        // Main keys before keypad codes, so a keypad key never shadows punctuation.
        let groups: [[UInt16]] = [Array(0...50) + [93, 94], Array(65..<128)]
        var out: [String: KeyStroke] = [:]
        data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            guard let layout = buf.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return }
            for codes in groups {
                for (mod, flags) in layers {
                    for code in codes {
                        var dead: UInt32 = 0
                        var len = 0
                        var chars = [UniChar](repeating: 0, count: 4)
                        let err = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), mod, kbdType,
                                                 OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, chars.count, &len, &chars)
                        guard err == noErr, len == 1, chars[0] >= 0x20 else { continue }
                        let s = String(utf16CodeUnits: chars, count: 1).lowercased()
                        guard s.count == 1, out[s] == nil else { continue }
                        out[s] = KeyStroke(code: CGKeyCode(code), flags: flags)
                    }
                }
            }
        }
        return out
    }
}
