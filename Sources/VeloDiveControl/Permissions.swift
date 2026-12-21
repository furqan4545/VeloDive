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
            // Needs NSMicrophoneUsageDescription in the app's Info.plist. Refused before: macOS never
            // asks again, so VeloDive's own answer is cleared first and the prompt comes back.
            let refused = AVCaptureDevice.authorizationStatus(for: .audio) == .denied
            DispatchQueue.global(qos: .userInitiated).async {
                if refused { Permissions.resetOwn("Microphone") }
                AVCaptureDevice.requestAccess(for: .audio) { _ in done(self.state(.microphone)) }
            }
        case .accessibility:
            asked.set(true, forKey: Permissions.askedKey(p))
            if AXIsProcessTrusted() { done(.granted); return }
            // Not trusted, even when System Settings shows VeloDive switched on: that switch can
            // belong to an earlier copy signed another way (a development build before the
            // Developer ID release, 22 Dec 2026: "on" in the list, refused in the app). Clearing
            // VeloDive's own entry first (tccutil, only this app's) lets macOS add this copy fresh.
            DispatchQueue.global(qos: .userInitiated).async {
                Permissions.resetOwn("Accessibility")
                DispatchQueue.main.async {
                    let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                    let trusted = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
                    done(trusted ? .granted : .denied)
                }
            }
        case .screenRecording:
            let askedBefore = asked.bool(forKey: Permissions.askedKey(p))
            asked.set(true, forKey: Permissions.askedKey(p))
            if CGPreflightScreenCaptureAccess() { done(.granted); return }
            // macOS shows its prompt only once per app: after a prompt that was closed or refused,
            // the request answers no without a prompt, and System Settings doesn't list VeloDive.
            // Clearing VeloDive's own answer first (tccutil, only this app's) brings both back.
            // And macOS shows it only once per running process too, even after that reset: a
            // repeat ask comes from a fresh copy of VeloDive (--ask-screen-recording).
            DispatchQueue.global(qos: .userInitiated).async {
                if askedBefore {
                    Permissions.resetScreenCapture()
                    if Permissions.askScreenRecordingInFreshProcess() { done(.denied); return }
                }
                DispatchQueue.main.async {
                    let ok = CGRequestScreenCaptureAccess()
                    done(ok ? .granted : .denied)
                }
            }
        case .speechRecognition:
            // Needs NSSpeechRecognitionUsageDescription in the app's Info.plist.
            SFSpeechRecognizer.requestAuthorization { _ in done(self.state(.speechRecognition)) }
        }
    }

    /// `tccutil reset ScreenCapture <this app>`: forgets VeloDive's Screen Recording answer (and
    /// any stale name macOS kept for it), so the next request shows the prompt again.
    static func resetScreenCapture() { resetOwn("ScreenCapture") }

    /// `tccutil reset <service> <this app>`: forgets VeloDive's own answer for one permission (never
    /// another app's), so macOS asks again and lists this copy. Only VeloDive.app (not velodive-cli).
    static func resetOwn(_ service: String) {
        guard Bundle.main.bundlePath.hasSuffix(".app"), let id = Bundle.main.bundleIdentifier else { return }
        let t = Process()
        t.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        t.arguments = ["reset", service, id]
        t.standardOutput = FileHandle.nullDevice
        t.standardError = FileHandle.nullDevice
        do { try t.run(); t.waitUntilExit() } catch { return }
        Log.info("permissions: cleared VeloDive's own \(service) entry (tccutil, exit \(t.terminationStatus)) before asking again", "control")
    }

    /// The asker started by an earlier press, still waiting on its prompt.
    private static var asker: Process?

    /// Starts VeloDive's own executable with --ask-screen-recording (main.swift), which shows the
    /// prompt as VeloDive. false when this isn't the app (velodive-cli): ask in this process then.
    static func askScreenRecordingInFreshProcess() -> Bool {
        guard Bundle.main.bundlePath.hasSuffix(".app"), let exe = Bundle.main.executablePath else { return false }
        if let old = asker, old.isRunning { old.terminate() }   // one prompt at a time
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = ["--ask-screen-recording"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        asker = p
        return true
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
