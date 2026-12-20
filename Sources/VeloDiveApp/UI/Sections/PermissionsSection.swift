// Microphone, Accessibility, Screen Recording (optional) and — for Apple's built-in voice
// model — Speech Recognition, each with why VeloDive needs it, said in context
// (privacy.md › "Write copy that clearly describes how your app uses the ability").
// Live status, polled every second while visible and on returning from System Settings.

import AppKit
import VeloDiveShared

final class PermissionsSection: SectionView {
    /// Show the Speech Recognition row even when Apple's model isn't in use (Settings).
    var alwaysShowSpeech = false

    override init(model: AppModel, width: CGFloat) {
        super.init(model: model, width: width)
        pollsPermissions = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private var permissionsShown: [Permission] {
        var list: [Permission] = [.microphone, .accessibility, .screenRecording]
        if alwaysShowSpeech || model.store.activeSpeech?.format == .appleBuiltIn { list.append(.speechRecognition) }
        return list
    }

    override func signature() -> String {
        permissionsShown.map { "\($0.rawValue)=\(model.permissions.state($0).rawValue)" }.joined(separator: ",")
    }

    override func build() -> [NSView] {
        let group = GroupBox()
        group.setRows(permissionsShown.map { row(for: $0) })
        var views: [NSView] = [group]
        let axMissing = model.permissions.state(.accessibility) != .granted
        let screenMissing = model.permissions.state(.screenRecording) != .granted
        if axMissing || screenMissing {
            let tip = UI.wrapping("Turned on but still not working? In \(UI.systemSettingsName), remove VeloDive from the list with −, then add it again with +.",
                                  .tertiary, width: width)
            views.append(tip)
        }
        return views
    }

    private func row(for p: Permission) -> NSView {
        let state = model.permissions.state(p)
        let accessory: NSView
        if state == .granted {
            accessory = Rows.status("Allowed")
        } else {
            let title: String
            if state == .denied && (p == .microphone || p == .speechRecognition) {
                title = "Open \(UI.systemSettingsName)"
            } else {
                title = "Allow \(PermissionsSection.name(p))"
            }
            let b = ClosureButton(title: title) { [weak self] in self?.model.requestPermission(p) }
            b.setAccessibilityLabel(title)
            accessory = b
        }
        let tag = p == .screenRecording ? Rows.tag("Optional") : nil
        return Rows.make(icon: UI.symbol(PermissionsSection.glyph(p), size: 18, tint: .secondaryLabelColor),
                         title: PermissionsSection.name(p), tag: tag,
                         subtitle: PermissionsSection.why(p, denied: state == .denied),
                         accessory: accessory, textWidth: rowTextWidth(accessoryWidth: 190))
    }

    static func name(_ p: Permission) -> String {
        switch p {
        case .microphone: return "Microphone"
        case .accessibility: return "Accessibility"
        case .screenRecording: return "Screen Recording"
        case .speechRecognition: return "Speech Recognition"
        }
    }

    static func glyph(_ p: Permission) -> Glyph {
        switch p {
        case .microphone: return .mic
        case .accessibility: return .hand
        case .screenRecording: return .eye
        case .speechRecognition: return .waveform
        }
    }

    static func why(_ p: Permission, denied: Bool) -> String {
        switch p {
        case .microphone:
            return denied ? "Turned off. VeloDive can't hear you until you turn it on in \(UI.systemSettingsName)."
                          : "VeloDive listens only while you hold the talk key. Audio never leaves this Mac."
        case .accessibility:
            return "Lets VeloDive press buttons, type and read what's on screen in other apps."
        case .screenRecording:
            return "Lets VeloDive look at apps that don't describe their buttons, like games and design tools."
        case .speechRecognition:
            return "Needed only for Apple's built-in voice model. It runs on this Mac."
        }
    }
}
