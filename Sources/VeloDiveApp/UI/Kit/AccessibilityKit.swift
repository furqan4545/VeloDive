// System accessibility preferences and VoiceOver announcements.
// accessibility.md › Vision / Cognitive: respond to Reduce Motion, Reduce Transparency and
// Increase Contrast; describe the interface for VoiceOver.

import AppKit

enum A11y {
    static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    static var reduceTransparency: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }
    static var increaseContrast: Bool { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }

    /// Posted when any of the display options above change.
    static var displayOptionsChanged: Notification.Name {
        NSWorkspace.accessibilityDisplayOptionsDidChangeNotification
    }

    /// Speaks `text` with VoiceOver (no effect when VoiceOver is off).
    static func announce(_ text: String, high: Bool = false) {
        guard !text.isEmpty else { return }
        let element: Any = NSApp.windows.first(where: { $0.isVisible }) ?? NSApp as Any
        NSAccessibility.post(element: element, notification: .announcementRequested, userInfo: [
            .announcement: text,
            .priority: (high ? NSAccessibilityPriorityLevel.high : NSAccessibilityPriorityLevel.medium).rawValue,
        ])
    }
}
