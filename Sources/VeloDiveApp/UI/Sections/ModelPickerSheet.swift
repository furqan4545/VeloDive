// "Choose Model…" for OpenRouter and DeepSeek: a sheet with a search field and a list of every
// model the account offers (OpenRouter has hundreds), each marked "Sees the screen" or "Plans
// only". Double-click or Use Model picks one. Esc / Cancel closes it.

import AppKit
import VeloDiveShared

final class ModelPickerSheet: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private static var open: ModelPickerSheet?   // keeps the sheet's controller alive while shown

    private let entries: [CloudModelEntry]
    private var shown: [CloudModelEntry]
    private let onPick: (String) -> Void
    private let panel: NSPanel
    private let table = NSTableView()
    private let search = NSSearchField()
    private let useButton = NSButton(title: "Use Model", target: nil, action: nil)
    private let count = NSTextField(labelWithString: "")
    private let seesOnly = NSButton(checkboxWithTitle: "Only models that see the screen", target: nil, action: nil)

    static func present(title: String, entries: [CloudModelEntry], selected: String?, onPick: @escaping (String) -> Void) {
        let sheet = ModelPickerSheet(title: title, entries: entries, selected: selected, onPick: onPick)
        open = sheet
        if let w = NSApp.keyWindow, w.isVisible, w.attachedSheet == nil {
            w.beginSheet(sheet.panel) { _ in open = nil }
        } else {
            sheet.panel.center()
            NSApp.activate(ignoringOtherApps: true)
            sheet.panel.makeKeyAndOrderFront(nil)
        }
        sheet.panel.makeFirstResponder(sheet.search)
    }

    private init(title: String, entries: [CloudModelEntry], selected: String?, onPick: @escaping (String) -> Void) {
        self.entries = entries
        self.shown = entries
        self.onPick = onPick
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 520),
                        styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
        super.init()
        panel.title = title
        panel.minSize = NSSize(width: 460, height: 380)

        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: 15, weight: .semibold)
        let note = NSTextField(wrappingLabelWithString: "A model that sees the screen can plan and click. A model that can't see plans from the app's list of buttons, and another model clicks.")
        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        note.textColor = .secondaryLabelColor

        search.placeholderString = "Search \(entries.count) models (deepseek, claude, gemini…)"
        search.delegate = self
        search.sendsSearchStringImmediately = true
        search.setAccessibilityLabel("Search models")

        seesOnly.target = self
        seesOnly.action = #selector(filterChanged)

        let nameCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        nameCol.title = "Model"
        nameCol.width = 330
        let seeCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("sees"))
        seeCol.title = "Screen"
        seeCol.width = 140
        table.addTableColumn(nameCol)
        table.addTableColumn(seeCol)
        table.dataSource = self
        table.delegate = self
        table.usesAlternatingRowBackgroundColors = true
        table.allowsEmptySelection = true
        table.target = self
        table.doubleAction = #selector(useSelected)
        table.setAccessibilityLabel("Models")
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        count.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        count.textColor = .secondaryLabelColor
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(close))
        cancel.keyEquivalent = "\u{1b}"
        useButton.target = self
        useButton.action = #selector(useSelected)
        useButton.keyEquivalent = "\r"
        useButton.isEnabled = false

        let buttons = NSStackView(views: [count, NSView(), cancel, useButton])
        buttons.orientation = .horizontal
        let stack = NSStackView(views: [heading, note, search, seesOnly, scroll, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView = NSView()
        panel.contentView!.addSubview(stack)
        for v in [note, search, scroll, buttons] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true
        }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: panel.contentView!.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: panel.contentView!.trailingAnchor),
            stack.topAnchor.constraint(equalTo: panel.contentView!.topAnchor),
            stack.bottomAnchor.constraint(equalTo: panel.contentView!.bottomAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 220),
        ])
        refilter()
        if let sel = selected, let i = shown.firstIndex(where: { $0.id == sel }) {
            table.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
            table.scrollRowToVisible(i)
        }
    }

    // MARK: - Filtering

    func controlTextDidChange(_ obj: Notification) { refilter() }
    @objc private func filterChanged() { refilter() }

    private func refilter() {
        let row = table.selectedRow
        let keep = row >= 0 && row < shown.count ? shown[row].id : nil
        let words = search.stringValue.lowercased().split(separator: " ").map(String.init)
        shown = entries.filter { e in
            if seesOnly.state == .on && !e.vision { return false }
            let hay = (e.name + " " + e.id).lowercased()
            return words.allSatisfy { hay.contains($0) }
        }
        table.reloadData()
        // The same model stays selected (not the same row number); gone from the list: nothing.
        if let id = keep, let i = shown.firstIndex(where: { $0.id == id }) {
            table.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
            table.scrollRowToVisible(i)
        } else {
            table.deselectAll(nil)
        }
        count.stringValue = shown.count == entries.count ? "\(entries.count) models" : "\(shown.count) of \(entries.count)"
        useButton.isEnabled = table.selectedRow >= 0
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let e = shown[row]
        let id = tableColumn?.identifier.rawValue ?? "name"
        let cell = NSTextField(labelWithString: "")
        cell.lineBreakMode = .byTruncatingTail
        if id == "name" {
            cell.stringValue = e.name == e.id ? e.id : "\(e.name)  ·  \(e.id)"
            cell.toolTip = e.id
        } else {
            cell.stringValue = e.vision ? "Sees the screen" : "Plans only"
            cell.textColor = e.vision ? .labelColor : .secondaryLabelColor
        }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        useButton.isEnabled = table.selectedRow >= 0
    }

    // MARK: - Done

    @objc private func useSelected() {
        let row = table.selectedRow
        guard row >= 0, row < shown.count else { return }
        let id = shown[row].id
        close()
        onPick(id)
    }

    @objc private func close() {
        if let parent = panel.sheetParent { parent.endSheet(panel) } else { panel.orderOut(nil) }
        ModelPickerSheet.open = nil
    }
}
