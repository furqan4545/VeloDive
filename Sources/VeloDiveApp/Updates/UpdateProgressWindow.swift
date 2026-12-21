// The small window the updater shows while it works for the person: "Checking for Updates…" after Check for
// Updates…, "Downloading VeloDive 1.0.1…" with the bytes so far after Install Update, then "Installing…" and
// "Restarting VeloDive…". One progress bar throughout (progress-indicators.md: never switch between the bar and
// the spinner), determinate while the download's size is known, with a Cancel button while stopping costs
// nothing (the check, the download). Nothing here appears by itself: only after the person asked.

import AppKit

final class UpdateProgressWindow: NSObject {
    static let shared = UpdateProgressWindow()

    private var window: NSWindow?
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let bar = NSProgressIndicator()
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private var onCancel: (() -> Void)?
    private var closeTimer: Timer?

    /// Shows (or updates) the window: `fraction` nil keeps the bar moving without a figure; `onCancel` adds Cancel.
    func show(_ title: String, fraction: Double?, detail: String?, onCancel: (() -> Void)?) {
        closeTimer?.invalidate()
        closeTimer = nil
        let w = window ?? makeWindow()
        titleLabel.stringValue = title
        detailLabel.stringValue = detail ?? ""
        detailLabel.isHidden = detail == nil
        if let f = fraction {
            if bar.isIndeterminate {
                bar.stopAnimation(nil)
                bar.isIndeterminate = false
            }
            bar.doubleValue = max(0, min(1, f))
        } else {
            if !bar.isIndeterminate { bar.isIndeterminate = true }
            bar.startAnimation(nil)
        }
        bar.setAccessibilityLabel(title)
        self.onCancel = onCancel
        cancelButton.isHidden = onCancel == nil
        cancelButton.isEnabled = onCancel != nil
        if !w.isVisible {
            w.center()
            NSApp.activate(ignoringOtherApps: true)
            w.makeKeyAndOrderFront(nil)
        }
    }

    /// Ends the progress: with `text`, says it for a moment first ("Restarting VeloDive…").
    func finish(_ text: String?) {
        onCancel = nil
        guard let w = window, w.isVisible else { return }
        guard let text = text else { close(); return }
        titleLabel.stringValue = text
        detailLabel.isHidden = true
        cancelButton.isHidden = true
        bar.stopAnimation(nil)
        bar.isIndeterminate = false
        bar.doubleValue = 1
        closeTimer?.invalidate()
        closeTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in self?.close() }
    }

    private func close() {
        closeTimer?.invalidate()
        closeTimer = nil
        bar.stopAnimation(nil)
        window?.orderOut(nil)
    }

    @objc private func cancelPressed() {
        let cancel = onCancel
        onCancel = nil
        cancelButton.isEnabled = false
        cancel?()
    }

    private func makeWindow() -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 120), styleMask: [.titled],
                         backing: .buffered, defer: true)
        w.title = "VeloDive Update"
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.moveToActiveSpace]

        let icon = NSImageView(image: NSApp.applicationIconImage ?? NSImage())
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityElement(false)

        titleLabel.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        detailLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail
        bar.style = .bar
        bar.minValue = 0
        bar.maxValue = 1
        bar.isIndeterminate = true
        bar.usesThreadedAnimation = true
        cancelButton.target = self
        cancelButton.action = #selector(cancelPressed)
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"

        let content = NSView()
        for v in [icon, titleLabel, bar, detailLabel, cancelButton] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            icon.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            icon.widthAnchor.constraint(equalToConstant: 48),
            icon.heightAnchor.constraint(equalToConstant: 48),
            titleLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 14),
            titleLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            titleLabel.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            bar.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            bar.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 8),
            detailLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            detailLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            detailLabel.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 4),
            cancelButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            cancelButton.topAnchor.constraint(equalTo: detailLabel.bottomAnchor, constant: 10),
            cancelButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            content.widthAnchor.constraint(equalToConstant: 400),
        ])
        w.contentView = content
        window = w
        return w
    }
}
