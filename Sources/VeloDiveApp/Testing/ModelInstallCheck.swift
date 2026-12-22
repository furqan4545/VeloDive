// Developer check of LocalModelSetup.swift without opening the app's windows:
//   CFFIXED_USER_HOME=<test home> HOME=<test home> VeloDive --install-model kinglet [--cancel-after 3]
// Runs the page's own Download (and Cancel), prints what the page would show, and exits.

import AppKit
import VeloDiveShared

extension VeloDiveAppController {
    /// True when `arguments` asked for it (then nothing else of the app starts).
    func runModelInstallCheck(_ arguments: [String]) -> Bool {
        func value(_ flag: String) -> String? {
            guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
            return arguments[i + 1]
        }
        guard let m = value("--install-model").flatMap({ LocalModel(rawValue: $0) }) else { return false }
        setvbuf(stdout, nil, _IOLBF, 0)
        // With the old voice in the test home: what a launch does there.
        if m == .kokoro, OldVoice.isHere { moveOnFromOldVoice() } else { installLocalModel(m) }
        if let s = value("--cancel-after").flatMap(Double.init) {
            Timer.scheduledTimer(withTimeInterval: s, repeats: false) { [weak self] _ in
                print("cancel")
                self?.cancelLocalModelInstall(m)
            }
        }
        var shown = ""
        Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            let i = self.store.modelInstalls[m]
            let now = i.map { $0.error.map { "error: " + $0 } ?? $0.caption } ?? "-"
            if now != shown { print(now); shown = now }
            guard self.modelInstallProcesses[m] == nil, i?.active != true, i?.error != nil || !(m == .kokoro && OldVoice.isHere), !self.store.startingGlimmer,
                  self.store.llmScan != .scanning else { return }
            if m == .kokoro { print("voice: \(self.settings.talkBackVoice), old voice here: \(OldVoice.isHere)") }
            self.deps.speaker?.shutdown()
            print("on this Mac: \(self.store.localModels.map { $0.rawValue }.sorted()), left over: \(self.store.modelParts[m] ?? 0), "
                + "short commands to Kinglet: \(self.settings.quickPicks), longer jobs: \(self.store.planner?.name ?? "none")")
            exit(i?.error == nil ? 0 : 1)
        }
        return true
    }
}
