// PermissionChecking: microphone, accessibility, screen recording, speech recognition.
// state() never prompts and is cheap enough for the main thread. openSettings() uses
// the x-apple.systempreferences Privacy_* anchors, which System Settings still honours
// on macOS 13 through 27 (via the legacy pane id com.apple.preference.security) and
// System Preferences did on 10.15-12.

import AppKit
import ApplicationServices
import AVFoundation
import Speech
import VeloDiveShared

final class Permissions: PermissionChecking {
    /// Accessibility and Screen Recording can't tell "never asked" from "denied", so we
    /// remember whether VeloDive has asked before.
    private let asked = Paths.sharedDefaults
    private static func askedKey(_ p: Permission) -> String { "control.asked.\(p.rawValue)" }

    func state(_ p: Permission) -> PermissionState {
        switch p {
        case .microphone:
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: return .granted
            case .notDetermined: return .notDetermined
            default: return .denied
            }
        case .accessibility:
            if AXIsProcessTrusted() { return .granted }
            return asked.bool(forKey: Permissions.askedKey(p)) ? .denied : .notDetermined
        case .screenRecording:
            if CGPreflightScreenCaptureAccess() { return .granted }
            return asked.bool(forKey: Permissions.askedKey(p)) ? .denied : .notDetermined
        case .speechRecognition:
            switch SFSpeechRecognizer.authorizationStatus() {
            case .authorized: return .granted
            case .notDetermined: return .notDetermined
            default: return .denied
            }
        }
    }

    func request(_ p: Permission, completion: @escaping (PermissionState) -> Void) {
        let done: (PermissionState) -> Void = { s in DispatchQueue.main.async { completion(s) } }
        switch p {
        case .microphone:
            // Needs NSMicrophoneUsageDescription in the app's Info.plist.
            AVCaptureDevice.requestAccess(for: .audio) { _ in done(self.state(.microphone)) }
        case .accessibility:
            asked.set(true, forKey: Permissions.askedKey(p))
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            let trusted = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
            done(trusted ? .granted : .denied)
        case .screenRecording:
            asked.set(true, forKey: Permissions.askedKey(p))
            // Shows the system prompt the first time; later it only reports.
            let ok = CGRequestScreenCaptureAccess()
            done(ok ? .granted : .denied)
        case .speechRecognition:
            // Needs NSSpeechRecognitionUsageDescription in the app's Info.plist.
            SFSpeechRecognizer.requestAuthorization { _ in done(self.state(.speechRecognition)) }
        }
    }

    func openSettings(for p: Permission) {
        guard let url = Permissions.settingsURL(for: p) else { return }
        let open = { _ = NSWorkspace.shared.open(url) }
        if Thread.isMainThread { open() } else { DispatchQueue.main.async(execute: open) }
    }

    static func settingsURL(for p: Permission) -> URL? {
        let anchor: String
        switch p {
        case .microphone: anchor = "Privacy_Microphone"
        case .accessibility: anchor = "Privacy_Accessibility"
        case .screenRecording: anchor = "Privacy_ScreenCapture"
        case .speechRecognition: anchor = "Privacy_SpeechRecognition"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")
    }

    /// Input Monitoring (for the stop switch's event tap). Not in the shared Permission
    /// enum; exposed for the app's settings screen through ControlModule.
    static var inputMonitoringGranted: Bool { CGPreflightListenEventAccess() }
    static let inputMonitoringSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")
}
