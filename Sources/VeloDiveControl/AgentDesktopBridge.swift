// Bridge to vercel-labs/agent-desktop (Apache-2.0): its MCP server (`agent-desktop mcp`) runs as
// one long-lived helper and answers JSON-RPC lines on stdio. It reads the app's accessibility tree
// into numbered refs with exact bounds, and clicks/types on a ref without moving the pointer.
// Live: a full YouTube page in Safari = 329 refs in ~1.0 s; click by ref ~0.5 s; the Play/Pause
// button qwen4 missed by 325 pt is an exact ref. Used when the binary is installed
// (brew install agent-desktop); VeloDive's own AX reader stays the fallback.

import AppKit
import VeloDiveShared

final class AgentDesktopBridge {
    static let shared = AgentDesktopBridge()

    /// Off with VELODIVE_NO_AGENT_DESKTOP=1, or when the binary isn't installed.
    static var enabled: Bool {
        ProcessInfo.processInfo.environment["VELODIVE_NO_AGENT_DESKTOP"] == nil && binaryPath != nil
    }

    static let binaryPath: String? = {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        for p in ["\(home)/.local/bin/agent-desktop", "/opt/homebrew/bin/agent-desktop", "/usr/local/bin/agent-desktop"]
        where fm.isExecutableFile(atPath: p) { return p }
        return nil
    }()

    let queue = DispatchQueue(label: "velodive.agent-desktop")      // one call at a time
    private let lock = NSLock()
    private var process: Process?
    private var input: FileHandle?
    private var buffer = Data()
    private var waiting: [Int: DispatchSemaphore] = [:]
    private var answers: [Int: [String: Any]] = [:]
    private var nextID = 10
    private var started = false
    /// Element index → ref of the latest snapshot, per app.
    private var refs: [Int: String] = [:]
    private var refsPID: pid_t = 0
    /// Stable numbers: the same element keeps its #N from one look to the next (matched by role,
    /// name and frame, or by a role + name that is unique in both lists), so "press #12" means the
    /// same button across steps and "what changed" can be told. New elements get new numbers; a
    /// number is not given to a different element while the screen stays mostly the same.
    private var prevExact: [String: Int] = [:]
    private var prevByName: [String: [Int]] = [:]
    private var numberedPID: pid_t = 0
    private var nextIndex = 1

    // MARK: - Public (call on `queue` or any thread; calls block up to their timeout)

    /// Numbered elements of the app's front window, read by agent-desktop. nil on any problem.
    func elements(pid: pid_t) -> [UIElement]? {
        guard let name = NSRunningApplication(processIdentifier: pid)?.localizedName else { return nil }
        let t0 = nowMillis()
        // max_depth: its own 10 stops inside a web app (live 22 Dec: Gmail's To, Subject and Send were
        // missing, so the model clicked blindly for four turns); 30 costs about 0.04 s more.
        guard let env = tool("desktop_snapshot", ["app": name, "interactive_only": true, "compact": true, "max_depth": 30,
                                                  "include_bounds": true, "timeout_ms": 2500], timeout: 4),
              env["ok"] as? Bool == true, let data = env["data"] as? [String: Any], let tree = data["tree"] else {
            Log.info("agent-desktop: no snapshot for \(name) (\(Int(nowMillis() - t0)) ms)", "control")
            return nil
        }
        var raw: [(el: UIElement, ref: String)] = []
        func walk(_ any: Any) {
            guard let n = any as? [String: Any], raw.count < 300 else { return }
            if let ref = n["ref_id"] as? String, let b = n["bounds"] as? [String: Any],
               let x = (b["x"] as? NSNumber)?.doubleValue, let y = (b["y"] as? NSNumber)?.doubleValue,
               let w = (b["width"] as? NSNumber)?.doubleValue, let h = (b["height"] as? NSNumber)?.doubleValue,
               w >= 2, h >= 2 {
                let role = (n["role"] as? String ?? "item").lowercased()
                let states = n["states"] as? [String] ?? []
                let label = (n["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (n["description"] as? String) ?? ""
                let value = n["value"] as? String
                let secure = role.contains("secure") || role.contains("password")
                raw.append((UIElement(index: 0, role: role, title: label, value: secure ? nil : value,
                                      frame: CGRect(x: x, y: y, width: w, height: h),
                                      enabled: !states.contains("disabled"), focused: states.contains("focused"),
                                      isSecure: secure, context: nil, pid: pid, ax: nil), ref))
            }
            for c in (n["children"] as? [Any]) ?? [] { walk(c) }
        }
        walk(tree)
        lock.lock()
        let out = number(raw.map { $0.el }, pid: pid)
        var map: [Int: String] = [:]
        for (i, e) in out.enumerated() { map[e.index] = raw[i].ref }
        refs = map; refsPID = pid
        lock.unlock()
        Log.info("agent-desktop: \(out.count) elements of \(name) in \(Int(nowMillis() - t0)) ms", "control")
        return out
    }

    /// Gives each element its number (call with `lock` held). Same app and a screen that is mostly
    /// the same: matched elements keep their numbers, new ones count on. Another app, or a screen
    /// where under a quarter of the elements are still there: numbering starts again at 1.
    private func number(_ els: [UIElement], pid: pid_t) -> [UIElement] {
        func exact(_ e: UIElement) -> String {
            "\(e.role)|\(e.title)|\(Int(e.frame.minX / 4)),\(Int(e.frame.minY / 4)),\(Int(e.frame.width / 4)),\(Int(e.frame.height / 4))"
        }
        func name(_ e: UIElement) -> String { "\(e.role)|\(e.title)" }
        var counts: [String: Int] = [:]
        for e in els { counts[name(e), default: 0] += 1 }
        var assigned: [Int?] = []
        var used = Set<Int>()
        if numberedPID == pid {
            for e in els {
                var idx = prevExact[exact(e)].flatMap { used.contains($0) ? nil : $0 }
                if idx == nil, !e.title.isEmpty, counts[name(e)] == 1, let c = prevByName[name(e)], c.count == 1, !used.contains(c[0]) {
                    idx = c[0]
                }
                if let i = idx { used.insert(i) }
                assigned.append(idx)
            }
        }
        let matched = assigned.compactMap { $0 }.count
        if numberedPID != pid || (els.count > 10 && Double(matched) < 0.25 * Double(els.count)) {
            assigned = els.map { _ in nil }
            nextIndex = 1
        }
        numberedPID = pid
        var out: [UIElement] = []
        prevExact = [:]
        prevByName = [:]
        for (i, e) in els.enumerated() {
            var el = e
            if let n = assigned[i] { el.index = n } else { el.index = nextIndex; nextIndex += 1 }
            prevExact[exact(el)] = el.index
            prevByName[name(el), default: []].append(el.index)
            out.append(el)
        }
        return out
    }

    /// The ref behind element #n of the latest agent-desktop snapshot of that app.
    func ref(index n: Int, pid: pid_t) -> String? {
        lock.lock(); defer { lock.unlock() }
        return refsPID == pid ? refs[n] : nil
    }

    /// Click (or another ref action) without moving the pointer. true = agent-desktop reports ok.
    func act(_ toolName: String, _ args: [String: Any]) -> (ok: Bool, message: String) {
        guard let env = tool(toolName, args, timeout: 5) else { return (false, "agent-desktop didn't answer") }
        if env["ok"] as? Bool == true { return (true, "ok") }
        let err = env["error"] as? [String: Any]
        return (false, (err?["message"] as? String) ?? (err?["code"] as? String) ?? "failed")
    }

    /// Names ("role:name") of elements of the app matching the words (agent-desktop find).
    func findNames(pid: pid_t, label: String) -> Set<String>? {
        guard let name = NSRunningApplication(processIdentifier: pid)?.localizedName,
              let env = tool("desktop_find", ["app": name, "name": label, "limit": 30], timeout: 3),
              env["ok"] as? Bool == true, let data = env["data"] as? [String: Any],
              let matches = data["matches"] as? [[String: Any]] else { return nil }
        return Set(matches.compactMap { m in (m["name"] as? String).map { "\(m["role"] as? String ?? ""):\($0)" } })
    }

    // MARK: - MCP over stdio

    private func tool(_ name: String, _ args: [String: Any], timeout: Double) -> [String: Any]? {
        guard let result = request("tools/call", ["name": name, "arguments": args], timeout: timeout),
              let content = result["content"] as? [[String: Any]], let text = content.first?["text"] as? String,
              let data = text.data(using: .utf8),
              let env = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return env
    }

    private func request(_ method: String, _ params: [String: Any], timeout: Double) -> [String: Any]? {
        guard startIfNeeded() else { return nil }
        lock.lock()
        let id = nextID
        nextID += 1
        let sem = DispatchSemaphore(value: 0)
        waiting[id] = sem
        let handle = input
        lock.unlock()
        let msg: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
        guard let body = try? JSONSerialization.data(withJSONObject: msg), let h = handle else { return nil }
        h.write(body + Data([0x0A]))
        let gotIt = sem.wait(timeout: .now() + timeout) == .success
        lock.lock()
        waiting[id] = nil
        let answer = answers.removeValue(forKey: id)
        lock.unlock()
        if !gotIt { Log.info("agent-desktop: \(method) timed out after \(timeout) s", "control") }
        return answer?["result"] as? [String: Any]
    }

    private func startIfNeeded() -> Bool {
        lock.lock()
        if started, process?.isRunning == true { lock.unlock(); return true }
        lock.unlock()
        guard let path = AgentDesktopBridge.binaryPath else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = ["mcp"]
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard let self = self, !d.isEmpty else { return }
            self.consume(d)
        }
        do { try p.run() } catch {
            Log.error("agent-desktop: couldn't start (\(error.localizedDescription))", "control")
            return false
        }
        lock.lock()
        process = p
        input = inPipe.fileHandleForWriting
        buffer = Data()
        started = true
        lock.unlock()
        _ = request("initialize", ["protocolVersion": "2024-11-05", "capabilities": [:] as [String: Any],
                                   "clientInfo": ["name": "velodive", "version": "0.1"]], timeout: 3)
        let note: [String: Any] = ["jsonrpc": "2.0", "method": "notifications/initialized"]
        if let body = try? JSONSerialization.data(withJSONObject: note) { inPipe.fileHandleForWriting.write(body + Data([0x0A])) }
        Log.info("agent-desktop: helper started (\(path))", "control")
        return true
    }

    private func consume(_ d: Data) {
        lock.lock()
        buffer.append(d)
        var lines: [Data] = []
        while let nl = buffer.firstIndex(of: 0x0A) {
            lines.append(buffer.subdata(in: buffer.startIndex..<nl))
            buffer.removeSubrange(buffer.startIndex...nl)
        }
        lock.unlock()
        for line in lines where !line.isEmpty {
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let id = (obj["id"] as? NSNumber)?.intValue else { continue }
            lock.lock()
            answers[id] = obj
            let sem = waiting[id]
            lock.unlock()
            sem?.signal()
        }
    }

    func stop() {
        lock.lock()
        process?.terminate()
        process = nil
        started = false
        lock.unlock()
    }
}
