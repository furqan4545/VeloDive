// Installing the natural voice (Caramel-2) from the setup window: copies the voice server and the
// install script that ship in VeloDive.app (Contents/Resources/NaturalVoice) to
// ~/models/caramel-tools, runs the script in the background and shows its "STEP n/4" lines in
// store.voiceInstall. The 2.4 GB download step shows how much of it is on disk. When it's done the
// natural voice is chosen and plays a first line.

import AppKit
import VeloDiveShared

extension VeloDiveAppController {
    private static var home: URL { FileManager.default.homeDirectoryForCurrentUser }
    private static var toolsDir: URL { home.appendingPathComponent("models/caramel-tools") }
    private static var voiceDir: URL {
        if let d = ProcessInfo.processInfo.environment["CARAMEL_DIR"], !d.isEmpty { return URL(fileURLWithPath: d) }
        return home.appendingPathComponent("models/caramel-2")
    }
    /// What the four files of the voice add up to (model 2.2 GB, vocoder 183 MB, the rest small).
    private static let voiceBytes: Double = 2_390_000_000

    /// The natural voice can run here: Apple silicon (it runs on MLX).
    var naturalVoicePossible: Bool {
        var info = utsname()
        uname(&info)
        let machine = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return machine == "arm64"
    }

    func installNaturalVoice() {
        guard voiceInstallProcess == nil, store.voiceInstall?.active != true else { return }
        let fm = FileManager.default
        guard let res = Bundle.main.resourceURL?.appendingPathComponent("NaturalVoice"),
              fm.fileExists(atPath: res.appendingPathComponent("setup.sh").path) else {
            store.voiceInstall = .init(text: "", error: "This copy of VeloDive is missing its voice installer. Download VeloDive again.")
            return
        }
        do {
            try fm.createDirectory(at: Self.toolsDir, withIntermediateDirectories: true)
            for name in ["setup.sh", "velodive_voice_server.py"] {
                let to = Self.toolsDir.appendingPathComponent(name)
                try? fm.removeItem(at: to)
                try fm.copyItem(at: res.appendingPathComponent(name), to: to)
            }
        } catch {
            store.voiceInstall = .init(text: "", error: "Couldn't write to ~/models: \(error.localizedDescription)")
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = [Self.toolsDir.appendingPathComponent("setup.sh").path]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(Self.home.path)/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        voiceInstallLog = []
        let reader = out.fileHandleForReading
        var buffer = Data()   // the reading queue's only
        let take: (Data, Bool) -> Void = { [weak self] d, end in
            buffer.append(d)
            var lines: [String] = []
            while let nl = buffer.firstIndex(of: 0x0A) {
                lines.append(String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self))
                buffer.removeSubrange(buffer.startIndex...nl)
            }
            if end, !buffer.isEmpty { lines.append(String(decoding: buffer, as: UTF8.self)); buffer.removeAll() }
            let clean = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if !clean.isEmpty { DispatchQueue.main.async { clean.forEach { self?.voiceInstallLine($0) } } }
        }
        reader.readabilityHandler = { h in
            let d = h.availableData
            if !d.isEmpty { take(d, false) }
        }
        p.terminationHandler = { [weak self] proc in
            reader.readabilityHandler = nil
            take(reader.readDataToEndOfFile(), true)
            DispatchQueue.main.async { self?.voiceInstallEnded(proc.terminationStatus) }
        }
        store.voiceInstall = .init()
        do {
            try p.run()
        } catch {
            store.voiceInstall = .init(text: "", error: "Couldn't start the installer: \(error.localizedDescription)")
            return
        }
        voiceInstallProcess = p
        Log.info("natural voice: installing into \(Self.voiceDir.path)", "talk")
        // The download step: how much of the voice is on disk.
        voiceInstallTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self = self, self.store.voiceInstall?.step == 3 else { return }
            let got = Double(Self.folderBytes(Self.voiceDir.appendingPathComponent("weights")))
            self.store.voiceInstall?.fraction = min(0.99, got / Self.voiceBytes)
        }
    }

    func cancelNaturalVoiceInstall() {
        guard let p = voiceInstallProcess else { store.voiceInstall = nil; return }
        voiceInstallCancelled = true
        // The script and what it runs (curl, uv, hf): a download must not go on after Cancel.
        let killer = Process()
        killer.executableURL = URL(fileURLWithPath: "/bin/zsh")
        killer.arguments = ["-c", "t() { for c in $(/usr/bin/pgrep -P $1); do t $c; done; kill -TERM $1 2>/dev/null }; t \(p.processIdentifier)"]
        try? killer.run()
    }

    private func voiceInstallLine(_ line: String) {
        voiceInstallLog.append(line)
        if voiceInstallLog.count > 8 { voiceInstallLog.removeFirst() }
        if line.hasPrefix("STEP ") {
            // "STEP 2/4 Installing Python…"
            let rest = line.dropFirst(5)
            let parts = rest.split(separator: " ", maxSplits: 1)
            let nums = parts.first?.split(separator: "/") ?? []
            store.voiceInstall?.step = Int(nums.first ?? "") ?? 0
            store.voiceInstall?.steps = Int(nums.last ?? "") ?? 4
            store.voiceInstall?.text = parts.count > 1 ? String(parts[1]) : ""
            store.voiceInstall?.fraction = store.voiceInstall?.step == 3 ? 0 : nil
            Log.info("natural voice: \(line)", "talk")
        }
    }

    private func voiceInstallEnded(_ status: Int32) {
        let lastLines = voiceInstallLog
        voiceInstallProcess = nil
        voiceInstallTimer?.invalidate()
        voiceInstallTimer = nil
        if voiceInstallCancelled {
            voiceInstallCancelled = false
            store.voiceInstall = nil
            Log.info("natural voice: install stopped", "talk")
            return
        }
        talkBackSettingChanged()
        if status == 0, store.talkBackAvailable {
            store.voiceInstall = nil
            Log.info("natural voice: installed", "talk")
            useReplyVoice(ReplyVoice.female)
            playVoiceSample(ReplyVoice.female)
            return
        }
        // The script's own ERROR line, else its last line, in plain words.
        let said = lastLines.last { $0.hasPrefix("ERROR ") }.map { String($0.dropFirst(6)) }
            ?? lastLines.last { !$0.hasPrefix("STEP ") }
            ?? "the installer stopped (code \(status))"
        let offline = said.lowercased().contains("could not resolve") || said.lowercased().contains("network")
        store.voiceInstall?.error = offline ? "No internet connection. Connect and try again." : said
        Log.error("natural voice: install failed (\(status)): \(lastLines.joined(separator: " | "))", "talk")
    }

    private static func folderBytes(_ url: URL) -> Int64 {
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let f as URL in e {
            total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }
}
