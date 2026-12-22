// `run <command>`: the model's command line (21 Dec 2026; the rules are in
// VeloDiveShared/ShellGuard.swift).
//
// zsh without the person's startup files (-f: nothing they set up runs, and nothing prints),
// in their home folder, with the usual command folders on PATH, no keyboard input (a command that
// asks a question gets nothing and ends), and its own process group: after
// ShellGuard.timeoutSeconds, or when the person stops VeloDive, the command and everything it
// started are stopped together. stdout and stderr come back as one text (the model reads it next
// turn), cut to its start and end when long.

import AppKit
import Darwin
import VeloDiveShared

extension Executor {
    /// The command, and what it did to the folders it names (FileChanges.swift).
    func shell(_ command: String, _ s: Step) -> ActionResult {
        guard !s.dryRun else { return runShell(command, s) }
        let w = ShellWatch.around(command) { runShell(command, s) }
        guard var r = w.result else { return ActionResult(ok: false, message: w.refused ?? "It didn't run.", verified: false) }
        r.changes = w.changes
        return r
    }

    private func runShell(_ command: String, _ s: Step) -> ActionResult {
        let line: String, programs: [String]
        switch ShellGuard.check(command) {
        case .refuse(let why):
            Log.info("run refused (\(why.count) chars of why)", "control")
            return ActionResult(ok: false, message: why)
        case .allow(let l, let p):
            line = l; programs = p
        }
        if s.dryRun { return ActionResult(ok: true, message: "Would run: \(line)") }
        let frontBefore = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let r = ShellRunner.run(line, timeout: ShellGuard.timeoutSeconds, cancelled: { s.cancelled })
        let out = ShellGuard.clipOutput(r.output)
        // An app it opened is the one to work in next (open -a TextEdit x.txt).
        var opened: pid_t? = nil
        if programs.contains("open"), r.exitCode == 0 {
            let until = Date().addingTimeInterval(1.5)
            while Date() < until {
                if let f = NSWorkspace.shared.frontmostApplication?.processIdentifier, f != frontBefore, f != getpid() { opened = f; break }
                usleep(50_000)
            }
        }
        Log.info("run (\(Int(r.millis)) ms, \(r.timedOut ? "timed out" : r.stopped ? "stopped" : "exit \(r.exitCode)"), "
                 + "\(r.output.count) chars of output): \(programs.joined(separator: " ")), \(line.count) chars", "control")
        if r.stopped { return ActionResult(ok: false, message: "Stopped.", millis: r.millis, output: out, exitCode: r.exitCode) }
        if let e = r.launchError { return ActionResult(ok: false, message: "The command couldn't start: \(e)", millis: r.millis) }
        let full = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = full.isEmpty ? 0 : full.split(separator: "\n", omittingEmptySubsequences: false).count
        let what = full.isEmpty ? "no output"
            : "\(lines) line\(lines == 1 ? "" : "s") of output" + (out.count < full.count ? ", its middle left out" : "")
        if r.timedOut && r.waitedOnPrompt {
            return ActionResult(ok: false, message: "macOS asked whether VeloDive may open this folder, and nobody answered. "
                                + "Ask the person to click Allow on that prompt (VeloDive doesn't answer privacy prompts), then run it again.",
                                verified: false, millis: r.millis, output: out, exitCode: r.exitCode)
        }
        if r.timedOut {
            return ActionResult(ok: false, message: "It ran longer than \(Int(ShellGuard.timeoutSeconds)) s and was stopped (\(what)).",
                                verified: false, millis: r.millis, output: out, exitCode: r.exitCode)
        }
        // mv -n and cp -n skip a name that is already there, quietly, and still exit 0.
        let skipped = r.output.split(separator: "\n").filter { $0.hasSuffix(" not overwritten") }
        if !skipped.isEmpty {
            let names = skipped.prefix(3).map { String($0.dropLast(" not overwritten".count)) }.joined(separator: ", ")
            return ActionResult(ok: false, message: "Not moved or copied, because a file with that name is already there: \(names)"
                                + (skipped.count > 3 ? " and \(skipped.count - 3) more" : "") + ". Did they ask to replace it? Then use -f. If not, ask them: say … is already there. Replace it, or use another name?",
                                verified: false, millis: r.millis, output: out, exitCode: r.exitCode)
        }
        // grep and diff answer "no match" / "they differ" with exit 1.
        if r.exitCode == 1 && ShellGuard.exitOneIsAnswer(programs.last) {
            return ActionResult(ok: true, message: "Ran it (exit 1: no match, or they differ; \(what)).", verified: true,
                                newTargetPID: opened, millis: r.millis, output: out, exitCode: r.exitCode)
        }
        if r.exitCode != 0 {
            let outLines = out.split(separator: "\n").map(String.init)
            let first = outLines.first { l in programs.contains { l.hasPrefix($0 + ":") } } ?? outLines.first ?? ""
            return ActionResult(ok: false, message: "It failed (exit \(r.exitCode))\(first.isEmpty ? "" : ": \(first)")",
                                verified: false, millis: r.millis, output: out, exitCode: r.exitCode)
        }
        return ActionResult(ok: true, message: "Ran it (exit 0, \(what)).", verified: true, newTargetPID: opened,
                            millis: r.millis, output: out, exitCode: r.exitCode)
    }
}

/// Runs a command with a look at its folders before and after (FileChanges.swift), keeping what it
/// would destroy (FileRescue.swift). The app and `velodive-cli shell --run` both go through here, so
/// what is tested is what happens.
public enum ShellWatch {
    /// - refused: why nothing was run.
    public static func around<R>(_ command: String, _ run: () -> R) -> (result: R?, changes: FileChanges?, refused: String?) {
        let folders = ShellGuard.foldersTouched(command)
        let before = FolderLook.at(folders)
        // While macOS still asks about a folder there is nothing to copy from it: the command waits for the answer.
        let rescue = before.unread.isEmpty || !before.folders.isEmpty ? FileRescue(command) : nil
        if let why = rescue?.refusal { return (nil, nil, why) }
        guard !folders.isEmpty || rescue != nil else { return (run(), nil, nil) }
        let r = run()
        var c = FileChanges.between(before, FolderLook.at(folders), writes: rescue != nil)
        rescue?.settle(&c)
        rescue?.drop()
        Log.info("run: \(c.moved.count) moved, \(c.renamed.count) renamed, \(c.made.count) new, \(c.gone.count) gone, \(c.replaced.count) replaced, "
                 + "\(c.trashed.count) kept in the Trash\(c.unread.isEmpty ? "" : ", \(c.unread.count) folders not compared")", "control")
        return (r, c, nil)
    }
}

/// Runs one command line and waits for it. Any thread (the executor's queue in the app,
/// velodive-cli's main thread).
public enum ShellRunner {
    public struct Result {
        public var output: String
        public var exitCode: Int32
        public var millis: Double
        public var timedOut: Bool
        public var stopped: Bool
        public var launchError: String?
        /// A macOS privacy prompt was on screen while it ran (it waited for the person's answer).
        public var waitedOnPrompt: Bool = false
    }

    /// A macOS privacy prompt ("VeloDive would like to access files in your Desktop folder") is on
    /// screen. The first touch of Desktop, Documents or Downloads asks, and the command waits for
    /// the answer: live 22 Dec, the first `ls -1 "$HOME/Desktop"` was killed after 20 s with no output.
    public static func privacyPromptShowing() -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return false }
        return list.contains { ($0[kCGWindowOwnerName as String] as? String) == "UserNotificationCenter" }
    }

    /// The folders a command finds programs in (Homebrew first, then the system's).
    static let path = "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    /// A find through the whole home folder leaves out the Music, TV and Photos libraries and
    /// ~/Library: macOS asks the person before anything reads those, and the command waited for the
    /// answer (live 22 Dec: looking for a text file, stuck 138 s on "access your music").
    static let findEverywhere = """
    find() {
      if [[ $# -gt 0 && ( "${1:A}" == "${HOME:A}" || "${1:A}" == / || "${1:A}" == /Users ) ]]; then
        local from="$1" out=(-print); shift
        [[ " $* " == *" -print"* || " $* " == *" -ls "* ]] && out=()
        (( $# )) || set -- -true
        command find "$from" \\( -path "$HOME/Library" -o -path "$HOME/Music/Music" -o -path "$HOME/Music/iTunes" -o -path "$HOME/Movies/TV" -o -name "*.photoslibrary" -o -name "*.musiclibrary" \\) -prune -o \\( "$@" \\) $out
      else command find "$@"; fi
    }; 
    """
    /// At most this much output is kept (the model gets a shorter cut).
    static let maxOutputBytes = 256 * 1024

    public static func run(_ command: String, timeout: Double, cancelled: @escaping () -> Bool = { false }) -> Result {
        let t0 = nowMillis()
        var result = Result(output: "", exitCode: -1, millis: 0, timedOut: false, stopped: false, launchError: nil)
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else {
            result.launchError = "no pipe (\(String(cString: strerror(errno))))"
            return result
        }
        let readEnd = fds[0], writeEnd = fds[1]

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 1)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 2)
        posix_spawn_file_actions_addclose(&actions, readEnd)
        posix_spawn_file_actions_addclose(&actions, writeEnd)
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        // Its own process group (kill(-pid) stops everything it started); default signal handling.
        // CLOEXEC_DEFAULT: the command gets stdin, stdout and stderr and none of VeloDive's other files.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
                                              | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attr, 0)
        var all = sigset_t()
        sigfillset(&all)
        posix_spawnattr_setsigdefault(&attr, &all)
        var none = sigset_t()
        sigemptyset(&none)
        posix_spawnattr_setsigmask(&attr, &none)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attr)
        }

        let home = NSHomeDirectory()
        var env: [String: String] = ["HOME": home, "PATH": path, "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8",
                                     "TERM": "dumb", "SHELL": "/bin/zsh", "PAGER": "cat", "GIT_PAGER": "cat",
                                     "HOMEBREW_NO_AUTO_UPDATE": "1"]
        let pi = ProcessInfo.processInfo.environment
        for k in ["USER", "LOGNAME", "TMPDIR"] { if let v = pi[k] { env[k] = v } }
        // The home folder first (the script's own cd works on every macOS VeloDive runs on).
        let script = "cd ~ 2>/dev/null; " + (command.contains("find ") ? findEverywhere : "") + command
        let argv = ["/bin/zsh", "-f", "-c", script]
        let envp = env.map { "\($0.key)=\($0.value)" }

        var pid: pid_t = 0
        let rc = withCStrings(argv) { cargv in
            withCStrings(envp) { cenvp in
                posix_spawn(&pid, "/bin/zsh", &actions, &attr, cargv, cenvp)
            }
        }
        close(writeEnd)
        guard rc == 0 else {
            close(readEnd)
            result.launchError = String(cString: strerror(rc))
            result.millis = nowMillis() - t0
            return result
        }

        // Read on a background thread while waiting here, so a full pipe never stalls the command.
        let collected = NSMutableData()
        let lock = NSLock()
        let reader = DispatchGroup()
        reader.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            var buf = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                let n = read(readEnd, &buf, buf.count)
                if n <= 0 { break }
                lock.lock()
                if collected.length < maxOutputBytes { collected.append(buf, length: min(n, maxOutputBytes - collected.length)) }
                lock.unlock()
            }
            close(readEnd)
            reader.leave()
        }

        var status: Int32 = 0
        var reaped = false
        var deadline = t0 + timeout * 1000
        // Has the shell ended? (WNOWAIT: not reaped yet, so its group id can't be reused while the
        // group is stopped below.)
        func ended() -> Bool {
            var info = siginfo_t()
            return waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0 && info.si_pid == pid
        }
        while !ended() {
            // Waiting on a privacy prompt is not a hang: wait for the person's answer (up to a cap).
            if !cancelled(), nowMillis() > deadline, nowMillis() - t0 < ShellGuard.promptWaitSeconds * 1000, privacyPromptShowing() {
                if !result.waitedOnPrompt { Log.info("run: a macOS privacy prompt is on screen; waiting for the person's answer", "control") }
                result.waitedOnPrompt = true
                deadline = nowMillis() + 2000
            }
            if cancelled() || nowMillis() > deadline {
                if cancelled() { result.stopped = true } else { result.timedOut = true }
                kill(-pid, SIGTERM)
                let soft = nowMillis() + 1000
                while !ended() && nowMillis() < soft { usleep(20_000) }
                break
            }
            usleep(10_000)
        }
        // Whatever the command started goes with it (a job left behind, a stuck child).
        kill(-pid, SIGKILL)
        let hard = nowMillis() + 2000
        while nowMillis() < hard {
            let w = waitpid(pid, &status, WNOHANG)
            if w == pid || (w < 0 && errno != EINTR) { reaped = w == pid; break }
            usleep(10_000)
        }
        if !reaped {
            // Stuck in the kernel: reap it later, off this queue, so later actions don't wait.
            Log.info("run: the command didn't end after SIGKILL; left to finish in the background", "control")
            DispatchQueue.global(qos: .utility).async { var st: Int32 = 0; _ = waitpid(pid, &st, 0) }
            result.timedOut = result.timedOut || !result.stopped
            result.millis = nowMillis() - t0
            return result
        }
        _ = reader.wait(timeout: .now() + 1)
        if (status & 0x7f) == 0 { result.exitCode = (status >> 8) & 0xff } else { result.exitCode = 128 + (status & 0x7f) }
        lock.lock()
        let data = collected as Data
        lock.unlock()
        result.output = String(decoding: data, as: UTF8.self)
        result.millis = nowMillis() - t0
        return result
    }

    /// C strings for posix_spawn, alive for the call.
    private static func withCStrings<R>(_ strings: [String], _ body: ([UnsafeMutablePointer<CChar>?]) -> R) -> R {
        var ptrs: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
        ptrs.append(nil)
        defer { for p in ptrs where p != nil { free(p) } }
        return body(ptrs)
    }
}
