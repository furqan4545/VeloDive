// The menu bar extra. A menu, not a popover (the-menu-bar.md › "Display a menu — not a
// popover — when people click your menu bar extra"), and always the same items: anything
// unusable right now is disabled, never hidden ("Always show the same set of menu items").

import AppKit
import VeloDiveShared

final class StatusMenuController: NSObject, NSMenuDelegate {
    private weak var controller: VeloDiveAppController?
    private let item: NSStatusItem
    private let menu = NSMenu()

    private let statusItem = NSMenuItem(title: "Starting…", action: nil, keyEquivalent: "")
    private let hintItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let problemItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    /// "Downloading Qwen3.5-4B — 45%": only while a model download is running or just ended.
    private let downloadItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    /// "Planner: qwen4 ▸" and "Clicker: Qwen3.5-4B ▸": which model does which job, one click
    /// to switch either.
    private let plannerItem = NSMenuItem(title: "Planner", action: nil, keyEquivalent: "")
    private let clickerItem = NSMenuItem(title: "Clicker", action: nil, keyEquivalent: "")
    private let plannerMenu = NSMenu(title: "Planner")
    private let clickerMenu = NSMenu(title: "Clicker")
    /// What the role submenus were last built from (rebuilt only when it changes).
    private var modelMenuSignature = ""
    /// The submenus' own copies of the download line, updated in place.
    private var modelMenuDownloadItems: [NSMenuItem] = []
    private let handsFreeItem = NSMenuItem(title: "Hands-Free Listening", action: #selector(toggleHandsFree), keyEquivalent: "")
    private let commandItem = NSMenuItem(title: "Type a Command…", action: #selector(typeCommand), keyEquivalent: "")
    private let stopItem = NSMenuItem(title: "Stop", action: #selector(stop), keyEquivalent: "")
    private let backgroundItem = NSMenuItem(title: "Act in the Background", action: #selector(setBackground), keyEquivalent: "")
    private let foregroundItem = NSMenuItem(title: "Act in the Foreground", action: #selector(setForeground), keyEquivalent: "")
    private let confirmItem = NSMenuItem(title: "Ask Before Risky Actions", action: #selector(toggleConfirm), keyEquivalent: "")
    private let guideItem = NSMenuItem(title: "Setup Guide…", action: #selector(showGuide), keyEquivalent: "")
    private let settingsItem = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
    private let quitItem = NSMenuItem(title: "Quit VeloDive", action: #selector(quit), keyEquivalent: "q")
    private var busy = false
    private var handsFreeShown = false

    init(controller: VeloDiveAppController) {
        self.controller = controller
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        if let button = item.button {
            button.image = Symbols.statusIcon(active: false)
            button.setAccessibilityLabel("VeloDive")
            button.toolTip = "VeloDive"
        }
        build()
        item.menu = menu
        refresh()
    }

    private func build() {
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.isEnabled = false
        hintItem.isEnabled = false
        problemItem.isEnabled = false
        downloadItem.isEnabled = false
        downloadItem.isHidden = true
        plannerMenu.autoenablesItems = false
        clickerMenu.autoenablesItems = false
        plannerItem.submenu = plannerMenu
        clickerItem.submenu = clickerMenu
        plannerItem.toolTip = ModelRole.planner.blurb
        clickerItem.toolTip = ModelRole.clicker.blurb

        commandItem.keyEquivalent = "k"
        commandItem.keyEquivalentModifierMask = [.control, .option]
        // Shown for discovery; the global ⌃⌥H hot key does the work from any app.
        handsFreeItem.keyEquivalent = "h"
        handsFreeItem.keyEquivalentModifierMask = KeyCombo.handsFree.menuModifiers
        handsFreeItem.toolTip = "The mic stays on: say what you want, no key to hold. Say “stop listening” to turn it off."
        for i in [handsFreeItem, commandItem, stopItem, backgroundItem, foregroundItem, confirmItem, guideItem, settingsItem, quitItem] {
            i.target = self
        }
        backgroundItem.toolTip = "Uses accessibility actions; your pointer never moves."
        foregroundItem.toolTip = "Uses the real mouse and keyboard; apps come to the front."

        menu.addItem(statusItem)
        menu.addItem(hintItem)
        menu.addItem(problemItem)
        menu.addItem(downloadItem)
        menu.addItem(.separator())
        menu.addItem(handsFreeItem)
        menu.addItem(commandItem)
        menu.addItem(stopItem)
        menu.addItem(.separator())
        menu.addItem(backgroundItem)
        menu.addItem(foregroundItem)
        menu.addItem(confirmItem)
        menu.addItem(plannerItem)
        menu.addItem(clickerItem)
        menu.addItem(.separator())
        menu.addItem(guideItem)
        menu.addItem(settingsItem)
        menu.addItem(.separator())
        menu.addItem(quitItem)
    }

    func menuWillOpen(_ menu: NSMenu) { refresh() }

    /// Re-reads state into the fixed items.
    func refresh() {
        guard let c = controller else { return }
        let store = c.store
        statusItem.attributedTitle = NSAttributedString(string: store.statusLine, attributes: [
            .font: NSFont.menuFont(ofSize: 0).withWeight(.semibold),
            .foregroundColor: NSColor.labelColor,
        ])
        hintItem.title = store.talkHint
        let problem = store.hotKeyProblems.first
        problemItem.title = problem.map { StatusMenuController.shortProblem($0) } ?? "Talk keys are working"
        problemItem.toolTip = problem
        problemItem.isHidden = problem == nil   // the one item that only exists while something is wrong

        stopItem.isEnabled = busy
        let mode = c.settings.actMode
        backgroundItem.state = mode == .background ? .on : .off
        foregroundItem.state = mode == .foreground ? .on : .off
        confirmItem.state = c.settings.confirmRisky ? .on : .off
        // Checked = the mic is actually open, not just wished for (it may be waiting for access).
        handsFreeItem.state = store.handsFreeListening ? .on : .off
        handsFreeItem.isEnabled = store.handsFreeAvailable
        updateIcon(handsFree: store.handsFreeListening)
        let download = StatusMenuController.downloadLine(store.pull)
        downloadItem.title = download ?? ""
        downloadItem.isHidden = download == nil
        refreshModelMenu(store)
        var value = store.handsFreeListening ? "\(store.statusLine), hands-free listening on" : store.statusLine
        if let d = download { value += ", \(d)" }
        item.button?.setAccessibilityValue(value)
        var tip = store.handsFreeListening ? "VeloDive — hands-free listening is on (\(KeyCombo.handsFree.display) turns it off)" : "VeloDive"
        if let d = download { tip += " — \(d)" }
        item.button?.toolTip = tip
    }

    /// "Downloading Qwen3.5-4B — 45%", "Switching to Qwen3.5-4B…", "Qwen3.5-4B didn't download".
    static func downloadLine(_ pull: ModelStore.Pull?) -> String? {
        guard let p = pull else { return nil }
        if let _ = p.error { return "\(p.name) didn't download" }
        if p.finished { return "Switching to \(p.name)…" }
        let pct = Int((max(0, min(1, p.fraction)) * 100).rounded(.down))
        return "Downloading \(p.name) — \(pct)%"
    }

    /// Planner ▸ / Clicker ▸: installed models (✓ on the one doing that job), the download
    /// line, Get More Models…. Rebuilt only when the list or a choice changes; the percentage
    /// updates in place.
    private func refreshModelMenu(_ store: ModelStore) {
        let catalog = store.modelCatalog
        let download = StatusMenuController.downloadLine(store.pull)
        func label(_ role: ModelRole) -> String {
            let name = store.model(for: role).map { ModelRoles.name($0, catalog: catalog) } ?? "None"
            return "\(role.title): \(name)"
        }
        plannerItem.title = label(.planner)
        clickerItem.title = label(.clicker)
        let sig = "\(store.llmScan)|" + (store.llmReport?.models.map { $0.id + ($0.vision ? "v" : "") }.joined(separator: ",") ?? "")
            + "|\(store.planner?.id ?? "")|\(store.vision?.id ?? "")|\(download != nil)|\(catalog.map { $0.id }.joined())"
        if sig == modelMenuSignature {
            modelMenuDownloadItems.forEach { $0.title = download ?? "" }
            return
        }
        modelMenuSignature = sig
        modelMenuDownloadItems = []
        fill(plannerMenu, role: .planner, store: store, download: download)
        fill(clickerMenu, role: .clicker, store: store, download: download)
    }

    /// One role's submenu: catalog models in catalog order first, then the rest as listed.
    private func fill(_ menu: NSMenu, role: ModelRole, store: ModelStore, download: String?) {
        let catalog = store.modelCatalog
        let candidates = store.candidates(for: role)
        let known = catalog.compactMap { c in candidates.first { c.matches($0) } }
        let ordered = known + candidates.filter { m in !known.contains { $0.id == m.id } }
        menu.removeAllItems()
        if ordered.isEmpty {
            let empty = NSMenuItem(title: store.llmScan == .done ? "No Models Yet" : "Looking for Models…", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }
        let current = store.model(for: role)?.id
        for m in ordered {
            let i = NSMenuItem(title: ModelNames.display(m, catalog: catalog), action: #selector(chooseModel(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = [role.rawValue, m.id]
            i.state = m.id == current ? .on : .off
            if ModelRoles.goodFor(m) != role {
                i.toolTip = role == .planner ? "Small and fast: best for clicking. It can still plan." : "Big: best for planning. It can still click, more slowly."
            }
            if !m.vision { i.toolTip = "Can't see the screen: plans from the app's accessibility list only." }
            menu.addItem(i)
        }
        if let d = download {
            let i = NSMenuItem(title: d, action: nil, keyEquivalent: "")
            i.isEnabled = false
            menu.addItem(i)
            modelMenuDownloadItems.append(i)
        }
        menu.addItem(.separator())
        let more = NSMenuItem(title: "Get More Models…", action: #selector(showModels), keyEquivalent: "")
        more.target = self
        menu.addItem(more)
    }

    func setBusy(_ isBusy: Bool) {
        guard isBusy != busy else { return }
        busy = isBusy
        item.button?.image = Symbols.statusIcon(active: isBusy, handsFree: handsFreeShown)
        stopItem.isEnabled = isBusy
    }

    /// The icon shows the open mic (a ring around the bars) while hands-free listening is on.
    private func updateIcon(handsFree: Bool) {
        guard handsFree != handsFreeShown else { return }
        handsFreeShown = handsFree
        item.button?.image = Symbols.statusIcon(active: busy, handsFree: handsFree)
    }

    /// First sentence only — the full text is in the tooltip and in Settings › General.
    private static func shortProblem(_ s: String) -> String {
        let first = s.components(separatedBy: ". ").first ?? s
        return first.hasSuffix(".") ? first : first + "."
    }

    @objc private func typeCommand() { controller?.showCommandPanel() }
    @objc private func toggleHandsFree() { controller?.toggleHandsFree(source: "menu") }
    @objc private func stop() { controller?.stopEverything(reason: "Stopped") }
    @objc private func setBackground() { controller?.settings.actMode = .background; refresh() }
    @objc private func setForeground() { controller?.settings.actMode = .foreground; refresh() }
    @objc private func toggleConfirm() {
        guard let s = controller?.settings else { return }
        s.confirmRisky.toggle()
        refresh()
    }
    @objc private func chooseModel(_ sender: NSMenuItem) {
        guard let c = controller, let pair = sender.representedObject as? [String], pair.count == 2,
              let role = ModelRole(rawValue: pair[0]),
              let m = c.store.llmReport?.models.first(where: { $0.id == pair[1] }) else { return }
        c.useModelFromMenu(m, for: role)
    }
    @objc private func showModels() { controller?.showSettings(pane: .brain) }
    @objc private func showGuide() { controller?.showOnboarding() }
    @objc private func showSettings() { controller?.showSettings(pane: nil) }
    @objc private func quit() { NSApp.terminate(nil) }
}

extension NSFont {
    func withWeight(_ weight: NSFont.Weight) -> NSFont {
        .systemFont(ofSize: pointSize, weight: weight)
    }
}
