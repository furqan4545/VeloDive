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
    }

    private static let lock = NSLock()
    private static var cache: [pid_t: (at: Double, items: [Item])] = [:]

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
            if ch == key { return itemShift == c.has(.shift) }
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
        let read = readMenus(pid, deadline: now + 300)
        lock.lock()
        cache[pid] = (nowMillis(), read)
        if cache.count > 16 { cache = cache.filter { nowMillis() - $0.value.at < 8000 } }
        lock.unlock()
        return read
    }

    private static let names: [String] = [
        kAXTitleAttribute, kAXMenuItemCmdCharAttribute, kAXMenuItemCmdVirtualKeyAttribute,
        kAXMenuItemCmdModifiersAttribute, kAXEnabledAttribute, kAXChildrenAttribute, kAXIdentifierAttribute,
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

    private static func readMenus(_ pid: pid_t, deadline: Double) -> [Item] {
        let app = AX.app(pid)
        guard let bar = AX.element(app, kAXMenuBarAttribute) else { return [] }
        var out: [Item] = []
        // Skip the Apple menu (index 0): it only holds system commands.
        for top in AX.elements(bar, kAXChildrenAttribute).dropFirst() {
            if nowMillis() > deadline { break }
            let title = AX.string(top, kAXTitleAttribute) ?? ""
            for menu in AX.elements(top, kAXChildrenAttribute) {
                collect(menu, path: title, depth: 0, deadline: deadline, into: &out)
            }
        }
        return out
    }

    private static func collect(_ menu: AXUIElement, path: String, depth: Int, deadline: Double, into out: inout [Item]) {
        for item in AX.elements(menu, kAXChildrenAttribute) {
            if nowMillis() > deadline { return }
            guard let v = AX.batch(item, names).values else { continue }
            let title = AX.stringValue(v[0]) ?? ""
            let here = path.isEmpty ? title : "\(path) › \(title)"
            let char = AX.stringValue(v[1])?.lowercased()
            let vkRaw = (v[2] as? NSNumber)?.intValue ?? 0
            let vk: Int? = vkRaw > 0 ? vkRaw : nil       // 0 = none (letter shortcuts use the char)
            if (char?.isEmpty == false) || vk != nil {
                out.append(Item(element: item, path: here, char: char, virtualKey: vk,
                                modifiers: (v[3] as? NSNumber)?.intValue ?? 0, enabled: (v[4] as? Bool) ?? true))
            }
            if depth < 1, !isDynamicSubmenu(title: title, identifier: AX.stringValue(v[6]) ?? "") {
                for sub in AX.asElements(v[5]) { collect(sub, path: here, depth: depth + 1, deadline: deadline, into: &out) }
            }
        }
    }
}
