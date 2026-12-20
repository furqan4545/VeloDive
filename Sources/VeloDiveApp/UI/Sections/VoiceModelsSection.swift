// Voice models: what VeloDive found on this Mac (with where and how big), which one is in use,
// and the download menu. A download never blocks anything — you can continue and type
// commands meanwhile (onboarding.md › "Don't let large downloads hinder onboarding").

import AppKit
import VeloDiveShared

final class VoiceModelsSection: SectionView {

    override func signature() -> String {
        let s = model.store
        let models = s.speechModels.map { "\($0.id)\($0.runnable)" }.joined(separator: "|")
        let dl = s.download.map { "\($0.option.id):\(Int($0.fraction * 100))" } ?? "-"
        let loadError = s.speechLoadError.map { "\($0.id):\($0.message)" } ?? ""
        return "\(s.speechScan)#\(models)#\(s.appleModel?.id ?? "")#\(s.activeSpeech?.id ?? "")#\(s.engineState)#\(dl)#\(s.downloadError?.id ?? "")#\(loadError)#\(s.speechEngineAvailable)"
    }

    override func build() -> [NSView] {
        let s = model.store
        var views: [NSView] = []

        // Found on this Mac
        var rows: [NSView] = []
        if s.speechScan != .done && s.speechModels.isEmpty {
            rows.append(paddedRow(Rows.busy("Looking for voice models on this Mac…")))
        } else {
            var found = s.speechModels.filter { $0.runnable }
            if let apple = s.appleModel { found.append(apple) }
            let notRunnable = s.speechModels.filter { !$0.runnable }
            for m in found { rows.append(foundRow(m)) }
            for m in notRunnable { rows.append(foundRow(m)) }
            if found.isEmpty && notRunnable.isEmpty {
                rows.append(Rows.make(title: "No voice models on this Mac yet",
                                      subtitle: s.speechEngineAvailable ? "Download one below. It takes a minute or two."
                                                                        : VoiceModelsSection.noEngineFix(apple: false),
                                      textWidth: width - Space.xl))
            }
        }
        let foundGroup = GroupBox()
        foundGroup.setRows(rows)
        let rescan = ClosureButton(title: "Look Again") { [weak self] in self?.model.rescanSpeechModels() }
        rescan.isEnabled = s.speechScan != .scanning
        rescan.controlSize = .small
        rescan.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        views.append(UI.hstack([Rows.heading("On This Mac"), UI.spacer(), rescan]))
        views.append(foundGroup)

        // Download menu — only where a downloaded model can run. On macOS 10.15 (or with the
        // engine's files missing) a download would finish and then never be usable.
        let hasRunnable = s.speechModels.contains { $0.runnable } || s.appleModel != nil
        views.append(gap(Space.s))
        guard s.speechEngineAvailable else {
            views.append(Rows.heading("Download a Voice Model"))
            let box = GroupBox()
            box.setRows([Rows.make(icon: UI.symbol(.warning, size: 16, tint: Palette.warning, label: nil),
                                   title: VoiceModelsSection.noEngineTitle,
                                   subtitle: VoiceModelsSection.noEngineFix(apple: s.appleModel != nil),
                                   textWidth: rowTextWidth(accessoryWidth: 0))])
            views.append(box)
            return views
        }
        views.append(Rows.heading(hasRunnable ? "Download Another Model" : "Download a Voice Model"))
        let dlGroup = GroupBox()
        dlGroup.setRows(s.catalog.map { downloadRow($0) })
        views.append(dlGroup)
        let note = s.download != nil
            ? "You can keep going while it downloads — type commands with ⌃⌥K meanwhile."
            : "Downloads come from Hugging Face and are checked before VeloDive uses them."
        views.append(UI.wrapping(note, .tertiary, width: width))
        return views
    }

    static var noEngineTitle: String {
        ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 11, minorVersion: 0, patchVersion: 0))
            ? "VeloDive's speech engine didn't load"
            : "Downloaded voice models need macOS 11 or later"
    }

    /// What to do instead, in plain words.
    static func noEngineFix(apple: Bool) -> String {
        let modern = ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 11, minorVersion: 0, patchVersion: 0))
        if modern {
            return "Its files are missing from the app, so a downloaded model couldn't run. Reinstall VeloDive to fix it."
                + (apple ? " Until then VeloDive uses Apple's built-in speech." : "")
        }
        if apple { return "On this Mac, VeloDive uses Apple's built-in speech recognition instead." }
        return "To talk to VeloDive on this Mac, turn on Dictation with “Use Enhanced Dictation” in \(UI.systemSettingsName) › Keyboard › Dictation, then click Look Again. You can type commands with ⌃⌥K meanwhile."
    }

    private func foundRow(_ m: SpeechModelInfo) -> NSView {
        let s = model.store
        let isActive = s.activeSpeech?.id == m.id
        var details: [String] = [m.source]
        if m.format == .appleBuiltIn { details = ["Built into macOS", "No download"] }
        else if m.sizeBytes > 0 { details.append(formatBytes(m.sizeBytes)) }
        if m.englishOnly == true { details.append("English") }

        let accessory: NSView?
        if !m.runnable {
            accessory = nil
        } else if isActive {
            switch s.engineState {
            case .loading: accessory = Rows.busy("Loading…")
            case .failed: accessory = Rows.status("Didn't load", glyph: .warning, tint: Palette.warning)
            default: accessory = Rows.status("In Use")
            }
        } else {
            let b = ClosureButton(title: "Use This Model") { [weak self] in self?.model.useSpeechModel(m) }
            b.setAccessibilityLabel("Use \(m.name)")
            accessory = b
        }
        var note: String? = nil
        if !m.runnable {
            note = m.note ?? "VeloDive can't run this kind of model yet."
        } else if isActive, case .failed(let msg) = s.engineState {
            note = msg
        } else if !isActive, let err = s.speechLoadError, err.id == m.id {
            note = "Didn't load, so VeloDive kept the model in use: \(err.message)"
        }
        return Rows.make(icon: UI.symbol(.waveform, size: 16, tint: m.runnable ? .secondaryLabelColor : .tertiaryLabelColor),
                         title: m.name, subtitle: details.joined(separator: " · "), note: note,
                         accessory: accessory, dimmed: !m.runnable,
                         textWidth: rowTextWidth(accessoryWidth: 140))
    }

    private func downloadRow(_ o: SpeechDownloadOption) -> NSView {
        let s = model.store
        let have = s.speechModels.contains { ($0.path as NSString).lastPathComponent == o.fileName }
        let mentionsRecommended = (o.name + o.blurb).lowercased().contains("recommend")
        let tag = o.recommended && !mentionsRecommended ? Rows.tag("Recommended") : nil
        let textWidth = rowTextWidth(accessoryWidth: 110)

        var extra: NSView? = nil
        let accessory: NSView?
        var note: String? = nil
        if let d = s.download, d.option.id == o.id {
            let caption = "\(formatBytes(d.received)) of \(formatBytes(d.total))"
            extra = Rows.progress(fraction: d.fraction, caption: caption, width: textWidth)
            let cancel = ClosureButton(title: "Cancel") { [weak self] in self?.model.cancelDownload() }
            cancel.setAccessibilityLabel("Cancel downloading \(o.name)")
            accessory = cancel
        } else if have {
            accessory = Rows.status("Downloaded")
            if let err = s.downloadError, err.id == o.id { note = err.message }
        } else {
            let b = ClosureButton(title: "Download") { [weak self] in self?.model.startDownload(o) }
            b.isEnabled = s.download == nil
            b.setAccessibilityLabel("Download \(o.name), \(formatBytes(o.sizeBytes))")
            accessory = b
            if let err = s.downloadError, err.id == o.id {
                note = "Download didn't finish: \(err.message) Try again."
            }
        }
        return Rows.make(icon: UI.symbol(.download, size: 16, tint: .secondaryLabelColor),
                         title: o.name, tag: tag, subtitle: "\(o.blurb) · \(formatBytes(o.sizeBytes))",
                         note: note, extra: extra, accessory: accessory, textWidth: textWidth)
    }
}
