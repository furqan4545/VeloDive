// Every problem the app can show, in plain words: what's wrong, then how to fix it
// (writing.md › "Write clear error messages … be clear about what someone can do to fix it").

import Foundation
import VeloDiveShared

enum ProblemText {
    static func privacyPath(_ p: Permission) -> String {
        let name: String
        switch p {
        case .microphone: name = "Microphone"
        case .accessibility: name = "Accessibility"
        case .screenRecording: name = "Screen Recording"
        case .speechRecognition: name = "Speech Recognition"
        }
        if #available(macOS 13.0, *) { return "\(UI.systemSettingsName) › Privacy & Security › \(name)" }
        return "\(UI.systemSettingsName) › Security & Privacy › Privacy › \(name)"
    }

    static func micDenied() -> Problem {
        Problem("VeloDive can't hear you yet.",
                fix: "Turn on VeloDive in \(privacyPath(.microphone)).",
                actionTitle: "Open Microphone Settings", action: .openPermission(.microphone))
    }

    static func micAsking() -> Problem {
        Problem("VeloDive needs the microphone to hear you.",
                fix: "Allow it in the dialog, then hold the talk key again.")
    }

    /// Messages from the speech module name macOS 13's menus ("System Settings › Privacy &
    /// Security › Microphone"). Before macOS 13 they're "System Preferences › Security &
    /// Privacy › Privacy › Microphone": reword so the fix points at menus that exist here.
    static func settingsNamesForThisMac(_ text: String) -> String {
        if #available(macOS 13.0, *) { return text }
        return text
            .replacingOccurrences(of: "System Settings › Privacy & Security ›", with: "System Preferences › Security & Privacy › Privacy ›")
            .replacingOccurrences(of: "System Settings", with: "System Preferences")
    }

    static func micFailed(_ error: Error) -> Problem {
        Problem("The microphone didn't start (\(settingsNamesForThisMac(error.localizedDescription))).",
                fix: "Check the input device in \(UI.systemSettingsName) › Sound, then try again.")
    }

    /// Turning hands-free on asked for the microphone (it starts once allowed).
    static func handsFreeMicAsking() -> Problem {
        Problem("VeloDive needs the microphone to listen hands-free.",
                fix: "Allow it in the dialog. Listening starts as soon as you do.")
    }

    /// The hands-free mic couldn't open (`justStarted`), or stopped later and couldn't restart.
    static func handsFreeMicFailed(justStarted: Bool) -> Problem {
        Problem(justStarted ? "Hands-free listening couldn't open the microphone, so it's off."
                            : "Hands-free listening stopped because the microphone stopped sending sound.",
                fix: "Check the input device in \(UI.systemSettingsName) › Sound, then press \(KeyCombo.handsFree.display) to turn it back on.")
    }

    static func noVoiceModel() -> Problem {
        Problem("VeloDive has no voice model yet.",
                fix: "Choose or download one in Settings › Voice. You can type commands with ⌃⌥K meanwhile.",
                actionTitle: "Open Voice Settings", action: .openSettings(.voice))
    }

    static func voiceModelFailed(_ message: String) -> Problem {
        Problem("The voice model didn't load: \(settingsNamesForThisMac(message))",
                fix: "Choose another model in Settings › Voice.",
                actionTitle: "Open Voice Settings", action: .openSettings(.voice))
    }

    static func transcribeFailed(_ error: Error) -> Problem {
        Problem("Couldn't turn that into text (\(settingsNamesForThisMac(error.localizedDescription))).",
                fix: "Hold the key and try again. If it keeps happening, pick another model in Settings › Voice.")
    }

    /// A spoken answer to a question couldn't be turned into text: the question is a no.
    static func answerNotHeard(_ error: Error) -> Problem {
        Problem("VeloDive couldn't make out your answer, so it didn't do it.",
                fix: "Nothing risky was done (\(settingsNamesForThisMac(error.localizedDescription))). Say the request again to retry.")
    }

    static func needsAccessibility() -> Problem {
        Problem("VeloDive can't press buttons yet.",
                fix: "Turn on VeloDive in \(privacyPath(.accessibility)).",
                actionTitle: "Open Accessibility Settings", action: .openPermission(.accessibility))
    }

    static func needsSpeechRecognition() -> Problem {
        Problem("Apple's built-in voice model needs Speech Recognition.",
                fix: "Turn on VeloDive in \(privacyPath(.speechRecognition)), or download a voice model in Settings › Voice.",
                actionTitle: "Open Speech Settings", action: .openPermission(.speechRecognition))
    }

    static func confirmationTimedOut() -> Problem {
        Problem("Cancelled — no answer in 15 seconds.", fix: "Nothing risky was done. Say the request again to retry.")
    }

    static func hotKeyTaken(_ combo: String) -> String {
        "\(combo) is used by another app. Choose another shortcut in Settings › General."
    }

    static func hotKeyTakenBySystem(_ combo: String) -> String {
        "macOS uses \(combo) to switch keyboard input sources. Choose another shortcut in Settings › General, or turn that shortcut off in \(UI.systemSettingsName) › Keyboard › Keyboard Shortcuts › Input Sources."
    }

    /// `combo` is the talk shortcut that works without Accessibility (it may have been moved
    /// off ⌃⌥Space), so the fix names the key that really works.
    static func rightOptionNeedsAccessibility(combo: String = "⌃⌥Space") -> String {
        "Right Option needs Accessibility to work in other apps. Turn on VeloDive in \(privacyPath(.accessibility)), or use \(combo)."
    }
}
