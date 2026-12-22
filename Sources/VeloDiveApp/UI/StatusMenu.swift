// The menu bar extra. A menu, not a popover (the-menu-bar.md › "Display a menu — not a
// popover — when people click your menu bar extra"), and always the same items: anything
// unusable right now is disabled, never hidden ("Always show the same set of menu items").
// No status line, Stop or model choice (the user, 21 Dec 2026): the HUD pill shows what VeloDive
// is doing and stops it, and Settings › AI Model picks the model.
// Updates (Updates/Updater.swift): "Update to VeloDive 1.0.1…" heads the menu while one is known
// (like the problem line, it only exists while there is something to say), and "Check for
// Updates…" sits just above Settings…. Rows never come or go while the menu is open.

import AppKit
import VeloDiveShared

final class StatusMenuController: NSObject, NSMenuDelegate {
    private weak var controller: VeloDiveAppController?
    private let item: NSStatusItem
    private let menu = NSMenu()

    private let hintItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let problemItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    /// "Downloading Qwen3.5-4B — 45%": only while a model download is running or just ended.
    private let downloadItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let handsFreeItem = NSMenuItem(title: "Hands-Free Listening", action: #selector(toggleHandsFree), keyEquivalent: "")
    private let commandItem = NSMenuItem(title: "Type a Command…", action: #selector(typeCommand), keyEquivalent: "")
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
        hintItem.isEnabled = false
        problemItem.isEnabled = false
        downloadItem.isEnabled = false
        downloadItem.isHidden = true

        commandItem.keyEquivalent = "k"
        commandItem.keyEquivalentModifierMask = [.control, .option]
        // Shown for discovery; the global ⌃⌥H hot key does the work from any app.
        handsFreeItem.keyEquivalent = "h"
        handsFreeItem.keyEquivalentModifierMask = KeyCombo.handsFree.menuModifiers
        handsFreeItem.toolTip = "The mic stays on: say what you want, no key to hold. Say “stop listening” to turn it off."
        for i in [handsFreeItem, commandItem, backgroundItem, foregroundItem, confirmItem, guideItem, settingsItem, quitItem] {
            i.target = self
        }
        backgroundItem.toolTip = "Uses accessibility actions; your pointer never moves."
        foregroundItem.toolTip = "Uses the real mouse and keyboard; apps come to the front."

        UpdateMenu.topItems().forEach(menu.addItem)
        menu.addItem(hintItem)
        menu.addItem(problemItem)
        menu.addItem(downloadItem)
        menu.addItem(.separator())
        menu.addItem(handsFreeItem)
        menu.addItem(commandItem)
        menu.addItem(.separator())
        menu.addItem(backgroundItem)
        menu.addItem(foregroundItem)
        menu.addItem(confirmItem)
        menu.addItem(.separator())
        menu.addItem(guideItem)
        menu.addItem(UpdateMenu.checkItem())
        menu.addItem(settingsItem)
        menu.addItem(.separator())
        menu.addItem(quitItem)
    }

    func menuWillOpen(_ menu: NSMenu) {
        UpdateMenu.willOpen(menu)   // first: no update row comes or goes from here until it closes
        refresh()
    }

    /// An update found while the menu was open gets its row now.
    func menuDidClose(_ menu: NSMenu) { UpdateMenu.didClose(menu) }

    /// Re-reads state into the fixed items.
    func refresh() {
        guard let c = controller else { return }
        let store = c.store
        hintItem.title = store.talkHint
        let problem = store.hotKeyProblems.first
        problemItem.title = problem.map { StatusMenuController.shortProblem($0) } ?? "Talk keys are working"
        problemItem.toolTip = problem
        problemItem.isHidden = problem == nil   // the one item that only exists while something is wrong

        let mode = c.settings.actMode
        backgroundItem.state = mode == .background ? .on : .off
        foregroundItem.state = mode == .foreground ? .on : .off
        confirmItem.state = c.settings.confirmRisky ? .on : .off
        // Checked = the mic is actually open, not just wished for (it may be waiting for access).
        handsFreeItem.state = store.handsFreeListening ? .on : .off
        handsFreeItem.isEnabled = store.handsFreeAvailable
        updateIcon(handsFree: store.handsFreeListening)
        let download = StatusMenuController.downloadLine(store.pull) ?? StatusMenuController.downloadLine(store.modelInstalls, starting: store.startingGlimmer)
        downloadItem.title = download ?? ""
        downloadItem.isHidden = download == nil
        var value = store.handsFreeListening ? "\(store.statusLine), hands-free listening on" : store.statusLine
        if let d = download { value += ", \(d)" }
        item.button?.setAccessibilityValue(value)
        var tip = store.handsFreeListening ? "VeloDive — hands-free listening is on (\(KeyCombo.handsFree.display) turns it off)" : "VeloDive"
        if let d = download { tip += " — \(d)" }
        if let update = UpdateMenuTarget.shared.updater.menuUpdate { tip += " — VeloDive \(update.version) is available" }
        item.button?.toolTip = tip
        UpdateMenu.follow(menu)
    }

    /// "Downloading Qwen3.5-4B — 45%", "Switching to Qwen3.5-4B…", "Qwen3.5-4B didn't download".
    static func downloadLine(_ pull: ModelStore.Pull?) -> String? {
        guard let p = pull else { return nil }
        if let _ = p.error { return "\(p.name) didn't download" }
        if p.finished { return "Switching to \(p.name)…" }
        let pct = Int((max(0, min(1, p.fraction)) * 100).rounded(.down))
        return "Downloading \(p.name) — \(pct)%"
    }

    /// Muse Glimmer, Kinglet and the voice: "Downloading Muse Glimmer 1.5 — 42%", "Can't reach huggingface.co. Trying
    /// again…", "Muse Glimmer 1.5 didn't download", "Starting Muse Glimmer 1.5…".
    static func downloadLine(_ installs: [LocalModel: ModelStore.ModelInstall], starting: Bool) -> String? {
        let running = LocalModel.allCases.first { installs[$0]?.active == true }
        guard let m = running ?? LocalModel.allCases.first(where: { installs[$0] != nil }), let i = installs[m] else {
            return starting ? "Starting \(LocalModel.glimmer.name)…" : nil
        }
        if i.error != nil { return "\(m.name) didn't download" }
        if i.waitingFor != nil { return i.caption }
        return "Downloading \(m.name)" + (i.fraction.map { " — \(Int($0 * 100))%" } ?? "…")
    }

    func setBusy(_ isBusy: Bool) {
        guard isBusy != busy else { return }
        busy = isBusy
        item.button?.image = Symbols.statusIcon(active: isBusy, handsFree: handsFreeShown)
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
    @objc private func setBackground() { controller?.settings.actMode = .background; refresh() }
    @objc private func setForeground() { controller?.settings.actMode = .foreground; refresh() }
    @objc private func toggleConfirm() {
        guard let s = controller?.settings else { return }
        s.confirmRisky.toggle()
        refresh()
    }
    @objc private func showGuide() { controller?.showOnboarding() }
    @objc private func showSettings() { controller?.showSettings(pane: nil) }
    @objc private func quit() { NSApp.terminate(nil) }
}

extension NSFont {
    func withWeight(_ weight: NSFont.Weight) -> NSFont {
        .systemFont(ofSize: pointSize, weight: weight)
    }
}
