// Shortcut -> menu item. In background mode a posted ⌘T is often ignored by an app
// that is not active, but pressing the menu item that owns ⌘T through Accessibility
// always works and never touches the pointer or the front app. The app's menus are
// read once (one batched IPC per item, one submenu level, never the Apple menu or
// menus built on demand such as Open Recent) and cached for a few seconds.

import ApplicationServices
import Foundation
import VeloDiveShared

enum MenuShortcuts {
    struct Item {
        let element: AXUIElement
        let path: String           // "File › New Tab"
        let char: String?          // AXMenuItemCmdChar, lowercased
        let virtualKey: Int?       // AXMenuItemCmdVirtualKey
        let modifiers: Int         // AXMenuItemCmdModifiers bits: 1 shift, 2 option, 4 control, 8 no command
        let enabled: Bool
        var leaf = true            // a command, not the heading of a submenu
        var ticked = false         // a tick or dash in front of it
    }

    private static let lock = NSLock()
    private static var cache: [pid_t: (at: Double, items: [Item], whole: Bool)] = [:]

    /// The menu item whose shortcut is `combo`, or nil.
    static func find(_ combo: KeyCombo, pid: pid_t) -> Item? {
        guard let key = combo.keyName else { return nil }
        return items(pid).first { matches($0, combo, key) }
    }

    private static func matches(_ item: Item, _ c: KeyCombo, _ key: String) -> Bool {
        let wantCommand = item.modifiers & 8 == 0
        guard wantCommand == c.has(.command), (item.modifiers & 2 != 0) == c.has(.option),
              (item.modifiers & 4 != 0) == c.has(.control) else { return false }
        let itemShift = item.modifiers & 1 != 0
        if let ch = item.char, !ch.isEmpty {
            // Finder's ⌘↑ is stored as the character U+F700, not as "up".
            if ch == key || keyChars[ch] == key { return itemShift == c.has(.shift) }
            // "⌘?" is stored as "?" with no shift bit; the user may say cmd+shift+/.
            if let st = KeyboardMap.shared.stroke(for: ch), st.flags.contains(.maskShift), let cs = c.stroke,
               st.code == cs.code, c.has(.shift) || cs.flags.contains(.maskShift) {
                return true
            }
            return false
        }
        if let vk = item.virtualKey, let code = KeyboardMap.named[key] {
            return vk == Int(code) && itemShift == c.has(.shift)
        }
        return false
    }

    private static var warming: Set<pid_t> = []
    private static let warmQueue = DispatchQueue(label: "velodive.menu-warm", qos: .utility)

    /// Reads the app's menus in the background (after a snapshot) so the first shortcut
    /// does not pay for the walk (~80-100 ms for a typical app).
    static func prewarm(_ pid: pid_t) {
        lock.lock()
        let fresh = cache[pid].map { nowMillis() - $0.at < 6000 } ?? false
        let busy = warming.contains(pid)
        if !fresh && !busy { warming.insert(pid) }
        lock.unlock()
        guard !fresh, !busy else { return }
        warmQueue.async {
            _ = items(pid)
            lock.lock(); warming.remove(pid); lock.unlock()
        }
    }

    static func items(_ pid: pid_t) -> [Item] {
        let now = nowMillis()
        lock.lock()
        if let c = cache[pid], now - c.at < 8000 { lock.unlock(); return c.items }
        lock.unlock()
        return read(pid, within: 300).items
    }

    private static func read(_ pid: pid_t, within millis: Double) -> (items: [Item], whole: Bool) {
        let end = nowMillis() + millis
        var failed = false
        let read = readMenus(pid, deadline: end, failed: &failed)
        let inTime = nowMillis() <= end
        // A part the app didn't answer for is a hole in the list, not an empty menu.
        let whole = inTime && !failed
        lock.lock()
        if !inTime, millis >= 700 { huge[pid] = nowMillis() } else if whole { huge[pid] = nil }
        cache[pid] = (nowMillis(), read, whole)
        if cache.count > 16 { cache = cache.filter { nowMillis() - $0.value.at < 8000 } }
        lock.unlock()
        return (read, whole)
    }

    // MARK: Commands by name (the quick path)

    /// Apps whose menus took over 700 ms (a thousand bookmarks): not read for the quick path for five
    /// minutes, so their requests don't pay for a list that is cut short every time.
    private static var huge: [pid_t: Double] = [:]
    static func tooBig(_ pid: pid_t) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return huge[pid].map { nowMillis() - $0 < 300_000 } ?? false
    }

    /// Every command of the app's menus, with ticks and greyed-out state as they are now: read again
    /// when the last read is over 4 s old, VeloDive did something since, or it was cut short.
    static func commands(_ pid: pid_t) -> (items: [Item], whole: Bool) {
        lock.lock()
        let c = cache[pid]
        lock.unlock()
        var got = (items: [Item](), whole: false)
        if let c = c, c.whole, nowMillis() - c.at < 4000, c.at > ActionClock.lastAction { got = (c.items, true) }
        else {
            let t = nowMillis()
            got = read(pid, within: 700)
            // A part that didn't answer: Finder stalls half a second right after a folder changed (live
            // 22 Dec 2026, "make a new folder" took the slow way for it). The second read is quick.
            if !got.whole, !tooBig(pid), nowMillis() - t < 690 { got = read(pid, within: 400) }
        }
        return (got.items.filter { $0.leaf }, got.whole)
    }

    /// The command at `path` ("File › New Tab"), its state read again just now.
    static func command(_ path: String, pid: pid_t) -> Item? {
        func now(_ i: Item?) -> [CFTypeRef?]? {
            guard let i = i, let v = AX.batch(i.element, [kAXTitleAttribute, kAXEnabledAttribute]).values,
                  path.components(separatedBy: " › ").last == AX.stringValue(v[0]) else { return nil }
            return v
        }
        // The last list first, however old: the item itself is asked for its name and state here.
        lock.lock()
        var item = cache[pid]?.items.first { $0.leaf && $0.path == path }
        lock.unlock()
        var values = now(item)
        if values == nil {
            item = commands(pid).items.first { $0.path == path }
            values = now(item)
        }
        guard let i = item, let v = values else { return nil }
        return Item(element: i.element, path: i.path, char: i.char, virtualKey: i.virtualKey, modifiers: i.modifiers,
                    enabled: (v[1] as? Bool) ?? true, leaf: i.leaf, ticked: i.ticked)
    }

    /// The keys of a command's shortcut ("cmd+shift+t"), nil when it has none VeloDive can press.
    static func combo(_ item: Item) -> KeyCombo? {
        guard item.modifiers & ~15 == 0, let key = keyName(item) else { return nil }     // 16 = the fn / globe key
        var parts: [String] = []
        if item.modifiers & 4 != 0 { parts.append("ctrl") }
        if item.modifiers & 8 == 0 { parts.append("cmd") }
        if item.modifiers & 2 != 0 { parts.append("option") }
        if item.modifiers & 1 != 0 { parts.append("shift") }
        guard !parts.isEmpty, let c = KeyboardMap.shared.parse((parts + [key]).joined(separator: "+")).combo,
              KeyboardMap.refusal(c) == nil else { return nil }
        return c
    }

    private static let keyChars: [String: String] = [
        " ": "space", "\r": "return", "\t": "tab", "\u{1b}": "escape", "\u{7f}": "delete", "\u{8}": "delete",
        "\u{f700}": "up", "\u{f701}": "down", "\u{f702}": "left", "\u{f703}": "right", "\u{f728}": "forwarddelete",
        "\u{f729}": "home", "\u{f72b}": "end", "\u{f72c}": "pageup", "\u{f72d}": "pagedown",
        "←": "left", "→": "right", "↑": "up", "↓": "down",
    ]

    static func keyName(_ item: Item) -> String? {
        if let ch = item.char, !ch.isEmpty {
            if let k = keyChars[ch] { return k }
            if let u = ch.unicodeScalars.first, ch.count == 1, (0xF704...0xF717).contains(u.value) { return "f\(u.value - 0xF703)" }
            return ch.count == 1 && ch.unicodeScalars.allSatisfy({ $0.value > 32 && !(0xF700...0xF8FF).contains($0.value) }) ? ch : nil
        }
        return item.virtualKey.flatMap { vk in KeyboardMap.named.first { Int($0.value) == vk }?.key }
    }

    /// The shortcut as Kinglet learned to read it: "cmd-shift-N", "ctrl-cmd-F", "" for none.
    static func shortcutText(_ item: Item) -> String {
        guard let key = keyName(item) else { return "" }
        var parts: [String] = []
        if item.modifiers & 16 != 0 { parts.append("fn") }
        if item.modifiers & 4 != 0 { parts.append("ctrl") }
        if item.modifiers & 8 == 0 { parts.append("cmd") }
        if item.modifiers & 2 != 0 { parts.append("opt") }
        if item.modifiers & 1 != 0 { parts.append("shift") }
        let names = ["escape": "esc", "forwarddelete": "forward-delete"]
        let shown = names[key] ?? (key.count == 1 || (key.hasPrefix("f") && Int(key.dropFirst()) != nil) ? key.uppercased() : key)
        return (parts + [shown]).joined(separator: "-")
    }

    private static let names: [String] = [
        kAXTitleAttribute, kAXMenuItemCmdCharAttribute, kAXMenuItemCmdVirtualKeyAttribute,
        kAXMenuItemCmdModifiersAttribute, kAXEnabledAttribute, kAXChildrenAttribute, kAXIdentifierAttribute,
        kAXMenuItemMarkCharAttribute,
    ]

    /// Submenus that are built on demand when read (AppKit "opens" a menu to list its
    /// children), and whose building can block the app: Open Recent asks the file
    /// provider about each recent document synchronously. Measured on macOS 27 with an
    /// iCloud Desktop: reading TextEdit's File › Open Recent froze TextEdit for about a
    /// minute. They hold no shortcuts worth pressing, so they are never read.
    private static func isDynamicSubmenu(title: String, identifier: String) -> Bool {
        if identifier == "_NSMenuItemAutoFillIdentifier" { return true }
        let t = title.trimmingCharacters(in: .whitespaces).lowercased()
        if t.contains("recent") { return true }               // Open Recent, Recent Folders, Recent Items
        return ["services", "share", "autofill", "open with", "always open with"].contains(t)
    }

    /// The children of a menu; `failed` when the app didn't answer (it is busy).
    private static func children(_ e: AXUIElement, _ failed: inout Bool) -> [AXUIElement] {
        let r = AX.batch(e, [kAXChildrenAttribute])
        guard let v = r.values else { if r.error == .cannotComplete { failed = true }; return [] }
        return AX.asElements(v[0])
    }

    private static func readMenus(_ pid: pid_t, deadline: Double, failed: inout Bool) -> [Item] {
        let app = AX.app(pid)
        guard let bar = AX.element(app, kAXMenuBarAttribute) else { failed = true; return [] }
        var out: [Item] = []
        // Skip the Apple menu (index 0): it only holds system commands.
        for top in children(bar, &failed).dropFirst() {
            if nowMillis() > deadline { break }
            let title = AX.string(top, kAXTitleAttribute) ?? ""
            for menu in children(top, &failed) {
                collect(menu, path: title, depth: 0, deadline: deadline, failed: &failed, into: &out)
            }
        }
        return out
    }

    private static func collect(_ menu: AXUIElement, path: String, depth: Int, deadline: Double, failed: inout Bool, into out: inout [Item]) {
        for item in children(menu, &failed) {
            if nowMillis() > deadline { return }
            let r = AX.batch(item, names)
            guard let v = r.values else { if r.error == .cannotComplete { failed = true }; continue }
            let title = AX.stringValue(v[0]) ?? ""
            let here = path.isEmpty ? title : "\(path) › \(title)"
            let char = AX.stringValue(v[1])?.lowercased()
            let vkRaw = (v[2] as? NSNumber)?.intValue ?? 0
            let vk: Int? = vkRaw > 0 ? vkRaw : nil       // 0 = none (letter shortcuts use the char)
            let hasKeys = (char?.isEmpty == false) || vk != nil
            if hasKeys || !title.isEmpty {
                let dynamic = isDynamicSubmenu(title: title, identifier: AX.stringValue(v[6]) ?? "")
                out.append(Item(element: item, path: here, char: char, virtualKey: vk,
                                modifiers: (v[3] as? NSNumber)?.intValue ?? 0, enabled: (v[4] as? Bool) ?? true,
                                leaf: !title.isEmpty && AX.asElements(v[5]).isEmpty && !dynamic,
                                ticked: !(AX.stringValue(v[7]) ?? "").isEmpty))
            }
            if depth < 1, !isDynamicSubmenu(title: title, identifier: AX.stringValue(v[6]) ?? "") {
                for sub in AX.asElements(v[5]) { collect(sub, path: here, depth: depth + 1, deadline: deadline, failed: &failed, into: &out) }
            }
        }
    }
}
