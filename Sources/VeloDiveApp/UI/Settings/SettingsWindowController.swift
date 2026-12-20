// "VeloDive Settings": a fixed toolbar of panes — General · Voice · Brain · Permissions —
// minimize and zoom dimmed, and it reopens on the last pane used (settings.md › Desktop).

import AppKit
import VeloDiveShared

final class SettingsWindowController: NSWindowController {
    private static let paneKey = "ui.settingsPane"
    static let paneWidth: CGFloat = 600
    private unowned let model: AppModel
    private let tabs = SettingsTabViewController()

    init(model: AppModel) {
        self.model = model
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: SettingsWindowController.paneWidth, height: 400),
                              styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        super.init(window: window)

        tabs.tabStyle = .toolbar
        tabs.canPropagateSelectedChildViewControllerTitle = false
        for pane in SettingsPane.allCases {
            let vc = SettingsPaneViewController(pane: pane, model: model)
            let item = NSTabViewItem(viewController: vc)
            item.label = pane.title
            item.image = SettingsWindowController.icon(for: pane)
            item.identifier = pane.rawValue
            tabs.addTabViewItem(item)
        }
        // Read the last pane before anything selects one: setting contentViewController loads
        // the tab view, which selects General and would overwrite the saved pane through onSelect.
        let last = model.settings.defaults.string(forKey: SettingsWindowController.paneKey).flatMap { SettingsPane(rawValue: $0) }
        window.contentViewController = tabs
        window.title = "VeloDive Settings"
        if #available(macOS 11.0, *) { window.toolbarStyle = .preference }
        select(last ?? .general)
        // Only now remember choices: from here on every selection is the user's.
        tabs.onSelect = { [weak self] pane in
            guard let self = self else { return }
            self.model.settings.defaults.set(pane.rawValue, forKey: SettingsWindowController.paneKey)
            self.window?.title = "VeloDive Settings"
        }
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func show(pane: SettingsPane?) {
        if let p = pane { select(p) }
        guard let w = window else { return }
        if !w.isVisible { w.center() }
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    func select(_ pane: SettingsPane) {
        guard let i = SettingsPane.allCases.firstIndex(of: pane) else { return }
        tabs.selectedTabViewItemIndex = i
        window?.title = "VeloDive Settings"
    }

    static func icon(for pane: SettingsPane) -> NSImage? {
        switch pane {
        case .general:
            if #available(macOS 11.0, *) { return Symbols.image(.gear, pointSize: 18) }
            return NSImage(named: NSImage.preferencesGeneralName)
        case .voice: return Symbols.image(.waveform, pointSize: 18)
        case .brain: return Symbols.image(.brain, pointSize: 18)
        case .permissions:
            if #available(macOS 11.0, *) { return Symbols.image(.hand, pointSize: 18) }
            return NSImage(named: NSImage.lockLockedTemplateName)
        }
    }
}

final class SettingsTabViewController: NSTabViewController {
    var onSelect: ((SettingsPane) -> Void)?

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        if let id = tabViewItem?.identifier as? String, let pane = SettingsPane(rawValue: id) { onSelect?(pane) }
    }
}

/// One pane: a SectionView in a fixed-size view (scrolls when the list is long).
final class SettingsPaneViewController: NSViewController {
    let pane: SettingsPane
    private unowned let model: AppModel

    init(pane: SettingsPane, model: AppModel) {
        self.pane = pane
        self.model = model
        super.init(nibName: nil, bundle: nil)
        title = pane.title
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    static func height(for pane: SettingsPane) -> CGFloat {
        switch pane {
        case .general: return 660
        case .voice: return 540
        case .brain: return 700
        case .permissions: return 420
        }
    }

    override func loadView() {
        let width = SettingsWindowController.paneWidth
        let height = SettingsPaneViewController.height(for: pane)
        let root = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        let inner = width - Space.xxl * 2
        let section: SectionView
        var intro: String?
        switch pane {
        case .general:
            section = GeneralPane(model: model, width: inner)
        case .voice:
            section = VoiceModelsSection(model: model, width: inner)
            intro = "VeloDive turns your voice into text on this Mac. Nothing you say is sent anywhere."
        case .brain:
            let b = BrainModelsSection(model: model, width: inner)
            b.showVisionSwitch = true
            b.showRoles = true
            section = b
            intro = "The model understands every request, looks at the screen before each step, and stops as soon as the job is done. Switch models to compare them on your own requests."
        case .permissions:
            let p = PermissionsSection(model: model, width: inner)
            p.alwaysShowSpeech = true
            section = p
        }
        var top: NSLayoutYAxisAnchor = root.topAnchor
        var topGap = Space.xl
        if let text = intro {
            let l = UI.wrapping(text, .secondary, width: inner)
            root.addSubview(l)
            l.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                l.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Space.xxl),
                l.topAnchor.constraint(equalTo: root.topAnchor, constant: Space.l),
            ])
            top = l.bottomAnchor
            topGap = Space.l
        }
        let scroll = makeScrollContainer(section, width: inner)
        root.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Space.xxl),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Space.xxl),
            scroll.topAnchor.constraint(equalTo: top, constant: topGap),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -Space.l),
            root.widthAnchor.constraint(equalToConstant: width),
            root.heightAnchor.constraint(equalToConstant: height),
        ])
        section.refresh(force: true)
        if pane == .brain || pane == .voice {
            // Fresh numbers when the pane is opened (cheap: loopback probes / a folder scan).
            if pane == .brain, model.store.llmScan == .done { model.rescanLLMs() }
        }
        view = root
        preferredContentSize = NSSize(width: width, height: height)
    }
}
