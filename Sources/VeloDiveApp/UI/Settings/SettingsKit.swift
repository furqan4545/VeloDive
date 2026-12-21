// Settings' building blocks, in the setup window's look (GlassKit): a brand switch, a row of
// choice chips, and groups (a heading over a frosted panel of rows).
//
// Decisions (21 Dec 2026, the user: "no segregation, everything in one place… no theme"):
// - One topic per page, grouped into a few cards with headings (settings.md: group related
//   settings; layout.md: grouping and alignment show how things relate).
// - On/off is a switch (toggles.md › macOS: a switch for a setting in a grouped form), two or
//   three choices are chips, and only the chosen option's explanation shows, not every one.
// - Brand colour only where something is on or picked: the switch track and the picked chip are
//   sky with navy ink (white on sky is 2.2:1, ink is 6.8:1); text keeps the system label colours.
// - The switch slides in 0.16 s with a strong ease-out; Reduce Motion: it changes in place.

import AppKit
import QuartzCore
import VeloDiveShared

// MARK: - Switch

/// An on/off switch in the brand's colours: sky track when on, a white knob. Click, Space (with
/// Full Keyboard Access) or VoiceOver's press toggles it; it reads as a switch to VoiceOver.
final class BrandSwitch: NSControl {
    var isOn: Bool { didSet { if isOn != oldValue { update(animated: window != nil) } } }
    var onChange: ((Bool) -> Void)?

    private let track = CAGradientLayer()
    private let knob = CALayer()
    private let size = NSSize(width: 38, height: 22)
    private var pressing = false

    init(isOn: Bool, label: String, onChange: ((Bool) -> Void)? = nil) {
        self.isOn = isOn
        self.onChange = onChange
        super.init(frame: NSRect(origin: .zero, size: NSSize(width: 38, height: 22)))
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: size.width).isActive = true
        heightAnchor.constraint(equalToConstant: size.height).isActive = true
        wantsLayer = true
        track.cornerRadius = size.height / 2
        track.borderWidth = 1
        knob.cornerRadius = (size.height - 4) / 2
        knob.backgroundColor = NSColor.white.cgColor
        knob.shadowColor = NSColor.black.cgColor
        knob.shadowOpacity = 0.22
        knob.shadowRadius = 1.5
        knob.shadowOffset = CGSize(width: 0, height: -0.5)
        layer?.addSublayer(track)
        layer?.addSublayer(knob)
        setAccessibilityElement(true)
        setAccessibilityRole(.checkBox)
        setAccessibilitySubrole(.switch)
        setAccessibilityLabel(label)
        update(animated: false)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isEnabled: Bool { didSet { alphaValue = isEnabled ? 1 : 0.45 } }
    override var intrinsicContentSize: NSSize { size }
    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        update(animated: false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        update(animated: false)
    }

    private func update(animated: Bool) {
        let dark = Brand.isDark(effectiveAppearance)
        let animate = animated && !Brand.reduceMotion
        CATransaction.begin()
        CATransaction.setDisableActions(!animate)
        CATransaction.setAnimationDuration(0.16)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1))
        track.frame = bounds
        if isOn {
            track.colors = [Brand.sky.cgColor, Brand.skyDeep.cgColor]
            track.borderColor = (Brand.increaseContrast ? Brand.rgb(0x2F6FAE) : Brand.skyDeep).cgColor
        } else {
            let off = dark ? NSColor(white: 1, alpha: 0.16) : NSColor(white: 0, alpha: 0.12)
            track.colors = [off.cgColor, off.cgColor]
            track.borderColor = (Brand.increaseContrast ? NSColor(white: dark ? 1 : 0, alpha: 0.5)
                                                        : NSColor(white: dark ? 1 : 0, alpha: 0.08)).cgColor
        }
        let d = size.height - 4
        let w = pressing ? d + 4 : d            // the knob stretches a little while pressed
        let x = isOn ? size.width - 2 - w : 2
        knob.frame = CGRect(x: x, y: 2, width: w, height: d)
        CATransaction.commit()
        setAccessibilityValue(isOn ? 1 : 0)
    }

    private func toggle() {
        guard isEnabled else { return }
        isOn.toggle()
        onChange?(isOn)
        sendAction(action, to: target)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        pressing = true
        update(animated: true)
        // Track until release: toggle only if the mouse comes up inside.
        while let e = window?.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
            let inside = bounds.contains(convert(e.locationInWindow, from: nil))
            if e.type == .leftMouseUp {
                pressing = false
                if inside { toggle() } else { update(animated: true) }
                return
            }
            if pressing != inside { pressing = inside; update(animated: true) }
        }
    }

    // Keyboard: with Full Keyboard Access, Tab reaches it and Space toggles.
    override var acceptsFirstResponder: Bool { isEnabled && NSApp.isFullKeyboardAccessEnabled }
    override var canBecomeKeyView: Bool { acceptsFirstResponder }
    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " " { toggle() } else { super.keyDown(with: event) }
    }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: size.height / 2, yRadius: size.height / 2).fill()
    }
    override func accessibilityPerformPress() -> Bool { toggle(); return true }
}

// MARK: - Chips

/// Two to four mutually exclusive choices as chips (a radio group): the picked one is sky.
func choiceChips(_ options: [(id: String, title: String)], selected: String, label: String,
                 enabled: Bool = true, onPick: @escaping (String) -> Void) -> NSView {
    var chips: [NSView] = []
    for o in options {
        let on = o.id == selected
        let chip = GlassButton(o.title, style: on ? .chosen : .secondary, small: true) { if !on { onPick(o.id) } }
        chip.isEnabled = enabled
        chip.setAccessibilityRole(.radioButton)
        chip.setAccessibilityValue(on ? 1 : 0)
        chip.setAccessibilityLabel(o.title)
        chips.append(chip)
    }
    let row = UI.hstack(chips + [UI.spacer()], spacing: Space.s)
    row.setAccessibilityElement(true)
    row.setAccessibilityRole(.radioGroup)
    row.setAccessibilityLabel(label)
    return row
}

// MARK: - Groups and rows

enum SettingsUI {
    /// A group's heading: 13 pt semibold, like the setup window's section headings.
    static func heading(_ text: String, trailing: NSView? = nil) -> NSView {
        let h = UI.label(text, .headline)
        h.font = .systemFont(ofSize: 13, weight: .semibold)
        h.setAccessibilityRole(.staticText)
        var items: [NSView] = [h, UI.spacer()]
        if let t = trailing { items.append(t) }
        return UI.hstack(items, spacing: Space.s)
    }

    /// A heading, a frosted panel of rows, and an optional note under it.
    static func group(_ title: String?, _ rows: [NSView], note: String? = nil, width: CGFloat,
                      trailing: NSView? = nil) -> [NSView] {
        var out: [NSView] = []
        if let t = title { out.append(heading(t, trailing: trailing)) }
        let panel = GlassPanel()
        panel.setRows(rows)
        out.append(panel)
        if let n = note {
            let l = UI.wrapping(n, .secondary, width: width - Space.s)
            l.font = .systemFont(ofSize: 12)
            out.append(UI.hstack([l, UI.spacer()]))
        }
        out.append(gap(Space.m))
        return out
    }

    /// A row with a switch on the right.
    static func switchRow(symbol: String, title: String, subtitle: String?, isOn: Bool, enabled: Bool = true,
                          lines: [NSView] = [], width: CGFloat, onChange: @escaping (Bool) -> Void) -> NSView {
        let sw = BrandSwitch(isOn: isOn, label: title, onChange: onChange)
        sw.isEnabled = enabled
        return Glass.row(symbol: symbol, title: title, subtitle: subtitle, lines: lines, accessory: sw, width: width)
    }

    /// A row whose choice is a row of chips under its title, with the picked option explained.
    static func choiceRow(symbol: String, title: String, options: [(id: String, title: String)], selected: String,
                          detail: String?, enabled: Bool = true, extra: [NSView] = [], width: CGFloat,
                          onPick: @escaping (String) -> Void) -> NSView {
        var lines: [NSView] = [gap(2), choiceChips(options, selected: selected, label: title, enabled: enabled, onPick: onPick)]
        if let d = detail {
            let textWidth = width - Space.l * 2 - 34 - Space.m
            let l = UI.wrapping(d, .secondary, width: textWidth)
            l.font = .systemFont(ofSize: 12)
            lines.append(l)
        }
        lines += extra
        return Glass.row(symbol: symbol, title: title, subtitle: nil, lines: lines, accessory: nil, width: width)
    }

    /// A small capsule button for a row's right side.
    static func button(_ title: String, prominent: Bool = false, enabled: Bool = true, action: @escaping () -> Void) -> GlassButton {
        let b = GlassButton(title, style: prominent ? .primary : .secondary, small: true, onPress: action)
        b.isEnabled = enabled
        return b
    }
}
