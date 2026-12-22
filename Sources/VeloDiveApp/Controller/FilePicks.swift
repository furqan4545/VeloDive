// Picking one of the files in the window (FileRows.swift). A press opens it. Pointing at it and then talking or
// typing ("open this one") means it: the agent is told which row the pointer is on, and still knows it for a
// while after the pointer went to the answer box or left the window (23 Dec 2026, the user: "I can just say with
// the mouth, open this file. So it should know what I'm talking about").

import AppKit
import VeloDiveShared

/// The file "this one" means: the row under the pointer, and for 20 s after the pointer left it.
final class FilePointing {
    static let keepSeconds: TimeInterval = 20

    private(set) var path: String?
    /// The file, or nil when there is none any more.
    var onChange: ((String?) -> Void)?
    /// The person is talking, or their words are on the way to text: not the moment to forget it.
    var waits: (() -> Bool)?
    private let keep: TimeInterval
    private var timer: Timer?

    init(keep: TimeInterval = FilePointing.keepSeconds) { self.keep = keep }

    func on(_ p: String) {
        timer?.invalidate(); timer = nil
        guard p != path else { return }
        path = p
        onChange?(p)
    }

    /// The pointer left the row, or the row went away (they started talking, or typing).
    func left() {
        guard path != nil, timer == nil else { return }
        forget(after: keep)
    }

    /// The window closed, or shows something else.
    func clear() {
        timer?.invalidate(); timer = nil
        guard path != nil else { return }
        path = nil
        onChange?(nil)
    }

    private func forget(after seconds: TimeInterval) {
        let t = Timer(timeInterval: seconds, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.timer = nil
            if self.waits?() == true { self.forget(after: min(1, self.keep)) } else { self.clear() }
        }
        // Also while a menu is open or the list scrolls.
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
}

extension VeloDiveAppController {
    /// The files' part of the window, wired once with the rest of it (TalkFlow.wireHUDActionsOnce).
    func wireFilePicks() {
        hud.view.onOpenFile = { [weak self] in self?.openPicked($0) }
        hud.view.onMoreFiles = { [weak self] in
            self?.ignoreUserInputUntil = nowMillis() + 800
            self?.runRequest("Show more", origin: .typed)
        }
        hud.view.onPointFile = { [weak self] path in
            if let p = path { self?.pointing.on(p) } else { self?.pointing.left() }
        }
        pointing.waits = { [weak self] in
            guard let self = self else { return false }
            return self.recording || self.handsFreeBusy || self.phase == .listening || self.phase == .transcribing
        }
        pointing.onChange = { [weak self] path in
            self?.hud.view.pointedFile = path
            self?.deps.agent.pointAt(file: path)
        }
        hud.onGone = { [weak self] in
            // With the status display off the card goes as soon as they start talking about it: it still counts then.
            guard let self = self, !self.recording, !self.handsFreeShowsListening, self.phase == .finished || self.phase == .idle else { return }
            self.pointing.clear()
            self.deps.agent.filesOnShow(false)      // closed, or its time was up
        }
    }

    /// A row was pressed (or picked with the keyboard, VoiceOver or its menu).
    private func openPicked(_ file: FoundFile) {
        Log.info("a file was picked in the window", "files")
        ignoreUserInputUntil = nowMillis() + 800      // that click isn't "the person took over"
        deps.agent.choose(file: file.path)
        // Straight to the agent: a file called "Stop" is not a stop.
        runRequest("Open \(FileWords.name(file))", origin: .typed)
    }

    /// Something shows in the window. Listening, transcribing and the steps are on the way to the words about the
    /// file, or work on it; a new result, question or problem without it ends "this one".
    func pointingSees(_ s: HUDState) {
        guard let p = pointing.path else { return }
        switch s {
        case .done, .question, .problem:
            if s.files?.files.contains(where: { $0.path == p }) != true { pointing.clear() }
        default: break
        }
    }
}
