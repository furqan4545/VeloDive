// Talking to the running app (started with --allow-cli) through distributed notifications:
//   velodive-cli send "<text>" [--run] [--speak] [--timeout S]   com.velodive.mac.command {text, id, dryRun, speak}
//     (--speak: the reply is spoken out loud like a voice request's, when Speak replies is on)
//   velodive-cli say-file <audio> [--run] [--speak] [--timeout S]  com.velodive.mac.say-file {path, id, dryRun, speak}
//   velodive-cli status [--timeout S]                    com.velodive.mac.status   {id}
//   velodive-cli handsfree on|off|toggle [--timeout S]   com.velodive.mac.handsfree {state, id}
//   velodive-cli model use <name> | model cancel         com.velodive.mac.model {action, model, id}
// send/say-file then wait (default 60 s) for the line with the same id in
// ~/Library/Logs/VeloDive/cli-results.jsonl; status waits for ~/Library/Logs/VeloDive/status.json
// to be rewritten. Both are dry runs unless --run.

import Foundation
import AppKit
import VeloDiveShared

enum RemoteCommand {
    // MARK: send

    static func send(_ raw: [String]) {
        let args = Args(raw, flags: ["--run", "--speak"], values: ["--timeout"])
        let text = args.text
        guard !text.isEmpty else { CLI.usageError("send needs a request, e.g. velodive-cli send \"open safari\"") }
        let timeout = args.double("--timeout", in: 1...600) ?? 60
        let app = requireApp()
        let id = Env.newRequestID()
        let live = args.has("--run")
        let waiter = ResultWaiter(file: Env.resultsFile, id: id)   // remember where the file ends now
        Env.post(Env.Note.command, ["text": text, "id": id, "dryRun": live ? "0" : "1", "speak": args.has("--speak") ? "1" : "0"])
        CLI.note("Sent to VeloDive (pid \(app.processIdentifier), id \(id)\(live ? "" : ", dry run")). Waiting up to \(Fmt.num(timeout)) s…")
        waiter.wait(timeout: timeout) { result in
            report(result, id: id, live: live, cleanup: nil)
        }
    }

    // MARK: say-file

    static func sayFile(_ raw: [String]) {
        let args = Args(raw, flags: ["--run", "--speak"], values: ["--timeout"])
        guard args.positional.count == 1 else {
            CLI.usageError("say-file needs one audio file, e.g. velodive-cli say-file request.wav")
        }
        let timeout = args.double("--timeout", in: 1...600) ?? 60
        let source = TranscribeCommand.absolute(args.positional[0])
        let app = requireApp()
        let id = Env.newRequestID()
        let live = args.has("--run")

        // The app wants a 16 kHz mono WAV; convert anything else into a temporary file.
        var path = source
        var temporary: URL?
        do {
            let info = try AudioIO.inspect(path: source)
            let isWav = ["wav", "wave"].contains(URL(fileURLWithPath: source).pathExtension.lowercased())
            if !(isWav && info.rate == AudioIO.rate && info.channels == 1) {
                let audio = try AudioIO.load16kMono(path: source)
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("velodive-\(id).wav")
                try AudioIO.writeWAV16k(audio.samples, to: url)
                temporary = url
                path = url.path
                CLI.note("Converted to 16 kHz mono WAV: \(path)")
            }
        } catch {
            CLI.fail("\(error)", code: 2)
        }

        let waiter = ResultWaiter(file: Env.resultsFile, id: id)
        Env.post(Env.Note.sayFile, ["path": path, "id": id, "dryRun": live ? "0" : "1", "speak": args.has("--speak") ? "1" : "0"])
        CLI.note("Sent \(URL(fileURLWithPath: source).lastPathComponent) to VeloDive (pid \(app.processIdentifier), id \(id)\(live ? "" : ", dry run")). Waiting up to \(Fmt.num(timeout)) s…")
        waiter.wait(timeout: timeout) { result in
            report(result, id: id, live: live) {
                if let t = temporary { try? FileManager.default.removeItem(at: t) }
            }
        }
    }

    // MARK: handsfree

    static func handsFree(_ raw: [String]) {
        let args = Args(raw, values: ["--timeout"])
        guard args.positional.count == 1, ["on", "off", "toggle"].contains(args.positional[0].lowercased()) else {
            CLI.usageError("handsfree needs on, off or toggle, e.g. velodive-cli handsfree on")
        }
        let state = args.positional[0].lowercased()
        let timeout = args.double("--timeout", in: 1...60) ?? 5
        let app = requireApp()
        let id = Env.newRequestID()
        let waiter = ResultWaiter(file: Env.resultsFile, id: id)
        Env.post(Env.Note.handsFree, ["state": state, "id": id])
        CLI.note("Asked VeloDive (pid \(app.processIdentifier), id \(id)) to turn hands-free \(state). Waiting up to \(Fmt.num(timeout)) s…")
        waiter.wait(timeout: timeout) { result in
            report(result, id: id, live: true, cleanup: nil)
        }
    }

    // MARK: model

    /// `model use <name>`: switch to an installed model, or Download & Use a catalog model that
    /// isn't here yet (progress: `velodive-cli status`, brain.pull). `model cancel` stops the download.
    static func model(_ raw: [String]) {
        let args = Args(raw, values: ["--timeout"])
        guard let action = args.positional.first?.lowercased(), ["use", "cancel"].contains(action) else {
            CLI.usageError("model needs use <name> or cancel, e.g. velodive-cli model use GUI-Owl-1.5-4B")
        }
        let name = args.positional.dropFirst().joined(separator: " ")
        if action == "use" && name.isEmpty {
            CLI.usageError("model use needs a model, e.g. velodive-cli model use GUI-Owl-1.5-4B")
        }
        let timeout = args.double("--timeout", in: 1...60) ?? 5
        let app = requireApp()
        let id = Env.newRequestID()
        let waiter = ResultWaiter(file: Env.resultsFile, id: id)
        Env.post(Env.Note.model, ["action": action, "model": name, "id": id])
        CLI.note("Asked VeloDive (pid \(app.processIdentifier), id \(id)) to \(action == "use" ? "use \(name)" : "stop the model download"). Waiting up to \(Fmt.num(timeout)) s…")
        waiter.wait(timeout: timeout) { result in
            report(result, id: id, live: true, cleanup: nil)
        }
    }

    // MARK: status

    static func status(_ raw: [String]) {
        let args = Args(raw, values: ["--timeout"])
        if !args.positional.isEmpty { CLI.usageError("status takes no words") }
        let timeout = args.double("--timeout", in: 0.5...60) ?? 3
        let file = Env.statusFile
        guard let app = Env.runningVeloDive() else {
            let old = readStatus(file)
            if CLI.json {
                CLI.emit(dict([("ok", false), ("running", false), ("lastStatus", old?.object),
                               ("lastStatusAgeSeconds", old.map { Int($0.age) })]))
                CLI.finish(1)
            }
            CLI.out("VeloDive is not running. Start it with: open build/VeloDive.app --args --allow-cli")
            if let old = old {
                CLI.out("Last status written \(Int(old.age)) s ago:")
                printTree(old.object, indent: "  ")
            }
            CLI.finish(1)
        }
        let before = modified(file)
        let id = Env.newRequestID()
        Env.post(Env.Note.status, ["id": id])
        let start = nowMillis()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        CLI.keep.append(timer as AnyObject)
        timer.schedule(deadline: .now() + 0.05, repeating: 0.05)
        timer.setEventHandler {
            let now = modified(file)
            let fresh = now != nil && now != before
            let waited = nowMillis() - start
            guard fresh || waited > timeout * 1000 else { return }
            timer.cancel()
            let current = readStatus(file)
            let info = dict([("pid", Int(app.processIdentifier)), ("path", app.bundleURL?.path),
                             ("answered", fresh), ("answerMillis", fresh ? Fmt.ms(waited) : nil)])
            if CLI.json {
                CLI.emit(dict([("ok", fresh), ("running", true), ("app", info), ("status", current?.object)]))
                CLI.finish(fresh ? 0 : 1)
            }
            CLI.out("VeloDive is running (pid \(app.processIdentifier))" + (app.bundleURL.map { " from \($0.path)" } ?? ""))
            if fresh, let s = current {
                CLI.out("Status (answered in \(Fmt.msText(waited))):")
                printTree(s.object, indent: "  ")
                CLI.finish(0)
            }
            CLI.out("It didn't answer the status request in \(Fmt.num(timeout)) s. Was it started with --allow-cli?")
            if let s = current {
                CLI.out("Last status written \(Int(s.age)) s ago:")
                printTree(s.object, indent: "  ")
            }
            CLI.finish(1)
        }
        timer.resume()
    }

    // MARK: Shared

    /// The running app, or a plain failure that says how to start it.
    private static func requireApp() -> NSRunningApplication {
        guard let app = Env.runningVeloDive() else {
            CLI.fail("VeloDive isn't running. Start it with: open build/VeloDive.app --args --allow-cli", code: 2)
        }
        return app
    }

    private static func report(_ result: [String: Any]?, id: String, live: Bool, cleanup: (() -> Void)?) {
        cleanup?()
        guard let r = result else {
            CLI.fail("No answer from VeloDive. Is it running with --allow-cli? (open build/VeloDive.app --args --allow-cli)", code: 2)
        }
        let ok = (r["ok"] as? Bool) ?? ((r["ok"] as? NSNumber)?.boolValue ?? false)
        if CLI.json {
            var out = r
            if out["ok"] == nil { out["ok"] = ok }
            CLI.emit(out)
            CLI.finish(ok ? 0 : 1)
        }
        // The app reports its own dryRun; trust it over what we asked for.
        let dry = (r["dryRun"] as? Bool) ?? !live
        CLI.out("VeloDive: \(ok ? "ok" : "not ok")  (id \(id)\(dry ? ", dry run" : ""))")
        if let t = r["text"] as? String, !t.isEmpty { CLI.out("Heard:   \(Fmt.quote(t, max: 300))") }
        if let s = r["summary"] as? String { CLI.out("Summary: \(s)") }
        if let error = r["error"] as? String { CLI.out("Error:   \(error)") }
        if let total = r["totalMs"] as? NSNumber { CLI.out("Total:   \(Fmt.msText(total.doubleValue))") }
        if let events = r["events"] as? [Any], !events.isEmpty {
            CLI.out("Events:")
            for e in events { CLI.out("  " + eventLine(e)) }
        }
        let shown: Set<String> = ["ok", "id", "text", "summary", "events", "error", "totalMs", "dryRun"]
        for key in r.keys.sorted() where !shown.contains(key) {
            CLI.out("\(key): \(JSON.compact(r[key] ?? NSNull()))")
        }
        CLI.finish(ok ? 0 : 1)
    }

    /// One event from the app's result. The app writes {t, type, detail, ms?}; other shapes
    /// still print: time, kind, the text, then any other fields as key=value.
    static func eventLine(_ event: Any) -> String {
        guard let d = event as? [String: Any] else { return JSON.compact(event) }
        var used = Set<String>()
        var line = ""
        if let k = ["t", "at", "time"].first(where: { d[$0] is NSNumber }), let v = d[k] as? NSNumber {
            line = Fmt.pad("+\(Int(v.doubleValue.rounded())) ms", 10)
            used.insert(k)
        }
        if let k = ["type", "kind", "event"].first(where: { d[$0] is String }), let v = d[k] as? String {
            line += Fmt.pad(v, 10)
            used.insert(k)
        }
        if let k = ["detail", "text", "message"].first(where: { d[$0] is String }), let v = d[k] as? String {
            line += v
            used.insert(k)
        }
        if let k = ["ms", "millis"].first(where: { d[$0] is NSNumber }), let v = d[k] as? NSNumber {
            line += " (\(Fmt.msText(v.doubleValue)))"
            used.insert(k)
        }
        let rest = d.keys.sorted().filter { !used.contains($0) }.map { key -> String in
            if let s = d[key] as? String { return "\(key)=\(s)" }
            return "\(key)=\(JSON.compact(d[key] ?? NSNull()))"
        }
        if !rest.isEmpty { line += "  " + rest.joined(separator: "  ") }
        return line
    }

    private static func modified(_ url: URL) -> Date? {
        return (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private static func readStatus(_ url: URL) -> (object: Any, age: TimeInterval)? {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
        return (object, Date().timeIntervalSince(modified(url) ?? Date()))
    }

    /// Prints a JSON value as indented "key: value" lines.
    private static func printTree(_ value: Any, indent: String) {
        if let d = value as? [String: Any] {
            for key in d.keys.sorted() {
                let v = d[key] ?? NSNull()
                if let child = v as? [String: Any], !child.isEmpty {
                    CLI.out("\(indent)\(key):")
                    printTree(child, indent: indent + "  ")
                } else {
                    CLI.out("\(indent)\(key): \(v is String ? (v as? String ?? "") : JSON.compact(v))")
                }
            }
        } else {
            CLI.out(indent + JSON.compact(value))
        }
    }
}

// MARK: - Waiting for a result line

/// Watches cli-results.jsonl for the JSON line whose "id" matches, reading only what was
/// appended after the request was sent (it remembers the end of the file at creation).
/// Plain POSIX reads: no exceptions, works when the file doesn't exist yet or gets rotated.
final class ResultWaiter {
    private let path: String
    private let id: String
    private var offset: UInt64
    private var pending = Data()
    private var timer: DispatchSourceTimer?

    init(file: URL, id: String) {
        self.path = file.path
        self.id = id
        self.offset = ResultWaiter.size(of: file.path)
    }

    /// Polls every 100 ms on the main queue; completion(nil) on timeout.
    func wait(timeout: Double, completion: @escaping ([String: Any]?) -> Void) {
        let start = nowMillis()
        let t = DispatchSource.makeTimerSource(queue: .main)
        timer = t
        CLI.keep.append(self)
        t.schedule(deadline: .now() + 0.1, repeating: 0.1)
        t.setEventHandler { [weak self] in
            guard let self = self else { return }
            if let hit = self.poll() {
                t.cancel()
                completion(hit)
            } else if nowMillis() - start > timeout * 1000 {
                t.cancel()
                completion(nil)
            }
        }
        t.resume()
    }

    private func poll() -> [String: Any]? {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { return nil }
        let size = UInt64(st.st_size)
        if size < offset {            // rotated or truncated: start over
            offset = 0
            pending.removeAll()
        }
        guard size > offset else { return nil }
        var bytes = [UInt8](repeating: 0, count: Int(min(size - offset, 4 << 20)))
        let n = pread(fd, &bytes, bytes.count, off_t(offset))
        guard n > 0 else { return nil }
        offset += UInt64(n)
        pending.append(contentsOf: bytes[0..<n])
        while let newline = pending.firstIndex(of: 0x0A) {
            let line = pending.subdata(in: pending.startIndex..<newline)
            pending = pending.subdata(in: (newline + 1)..<pending.endIndex)
            if let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
               (object["id"] as? String) == id {
                return object
            }
        }
        return nil
    }

    private static func size(of path: String) -> UInt64 {
        var st = stat()
        return stat(path, &st) == 0 ? UInt64(st.st_size) : 0
    }
}
