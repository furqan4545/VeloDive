// Turns the shared contract types into plain text lines and JSON dictionaries.
// Actions print in the planner's own command language (`press #12`, `key cmd+t`), so what
// the CLI shows is exactly what a model would write.

import Foundation
import CoreGraphics
import VeloDiveShared

enum Fmt {
    // MARK: Numbers

    /// Milliseconds rounded to 0.1 for JSON.
    static func ms(_ v: Double) -> Double { (v * 10).rounded() / 10 }

    /// "36 ms", "0.4 ms", "1.84 s".
    static func msText(_ v: Double) -> String {
        if v >= 10_000 { return String(format: "%.1f s", v / 1000) }
        if v >= 1_000 { return String(format: "%.2f s", v / 1000) }
        if v >= 10 { return "\(Int(v.rounded())) ms" }
        if v >= 1 { return String(format: "%.1f ms", v) }
        return String(format: "%.2f ms", v)
    }

    /// "35.5 MB", "3.3 GB".
    static func bytes(_ n: Int64) -> String {
        let d = Double(n)
        if d >= 1_000_000_000 { return String(format: "%.1f GB", d / 1_000_000_000) }
        if d >= 1_000_000 { return String(format: "%.1f MB", d / 1_000_000) }
        if d >= 1_000 { return String(format: "%.0f KB", d / 1_000) }
        return "\(n) bytes"
    }

    /// 3 → "3", 2.5 → "2.5".
    static func num(_ d: Double) -> String {
        if d == d.rounded(), abs(d) < 1e15 { return String(Int64(d)) }
        return String(format: "%g", d)
    }

    static func quote(_ s: String, max: Int = 80) -> String {
        let one = s.replacingOccurrences(of: "\n", with: "⏎")
        return "“" + (one.count > max ? String(one.prefix(max)) + "…" : one) + "”"
    }

    static func rect(_ r: CGRect) -> [String: Any] {
        func round1(_ v: CGFloat) -> Double { (Double(v) * 10).rounded() / 10 }
        return ["x": round1(r.origin.x), "y": round1(r.origin.y),
                "width": round1(r.width), "height": round1(r.height)]
    }

    static func rectText(_ r: CGRect) -> String {
        return "\(num(Double(r.minX))),\(num(Double(r.minY))) \(num(Double(r.width)))×\(num(Double(r.height)))"
    }

    // MARK: Actions

    /// One action in the planner's command language.
    static func command(_ action: Action) -> String {
        switch action {
        case .open(let s): return "open \(s)"
        case .switchTo(let s): return "switch \(s)"
        case .quit(let s): return "quit \(s)"
        case .press(let n): return "press #\(n)"
        case .typeInto(let n, let t): return "type #\(n) \(t)"
        case .type(let t): return "type \(t)"
        case .key(let k): return "key \(k)"
        case .click(let p, let button, let count):
            let verb = count >= 2 ? "doubleclick" : (button == .right ? "rightclick" : "click")
            switch p {
            case .grid(let x, let y): return "\(verb) \(num(x)) \(num(y))"
            case .global(let x, let y): return "\(verb) @\(num(x)),\(num(y))"
            }
        case .scroll(let d, let amount, let element):
            return "scroll \(d.rawValue) \(amount)" + (element.map { " #\($0)" } ?? "")
        case .wait(let s): return "wait \(num(s))"
        case .look: return "look"
        case .lookFiles(let s, let from): return "look \(s)" + (from > 1 ? " \(from)" : "")
        case .say(let t): return "say \(t)"
        case .system(let a): return "system \(a.rawValue)"
        case .done(let s): return s.map { "done \($0)" } ?? "done"
        case .drag(let pts, _): return "drag " + pts.map(pointText).joined(separator: " ")
        case .draw(let shape):
            switch shape {
            case .line(let a, let b, let c, let d): return "draw line \(num(a)) \(num(b)) \(num(c)) \(num(d))"
            case .circle(let x, let y, let r): return "draw circle \(num(x)) \(num(y)) \(num(r))"
            case .ellipse(let x, let y, let a, let b): return "draw ellipse \(num(x)) \(num(y)) \(num(a)) \(num(b))"
            case .rect(let a, let b, let c, let d): return "draw rect \(num(a)) \(num(b)) \(num(c)) \(num(d))"
            case .curve(let n): return "draw curve " + n.map(num).joined(separator: " ")
            case .polyline(let n): return "draw line " + n.map(num).joined(separator: " ")
            }
        case .mouse(let p, let pt): return "mouse\(p.rawValue) " + pointText(pt)
        case .watch(let s): return "watch \(num(s))"
        case .shell(let c): return "run \(c)"
        case .menu(let path): return "menu \(path)"
        case .findFiles(let what): return "find \(what)"
        case .readFile(let path): return "read \(path)"
        }
    }

    private static func pointText(_ p: PointSpec) -> String {
        switch p {
        case .grid(let x, let y): return "\(num(x)) \(num(y))"
        case .global(let x, let y): return "@\(num(x)),\(num(y))"
        }
    }

    static func action(_ action: Action) -> [String: Any] {
        var d: [String: Any] = ["command": command(action), "description": action.humanDescription]
        switch action {
        case .open(let s): d["kind"] = "open"; d["target"] = s
        case .switchTo(let s): d["kind"] = "switch"; d["target"] = s
        case .quit(let s): d["kind"] = "quit"; d["target"] = s
        case .press(let n): d["kind"] = "press"; d["element"] = n
        case .typeInto(let n, let t): d["kind"] = "type"; d["element"] = n; d["text"] = t
        case .type(let t): d["kind"] = "type"; d["text"] = t
        case .key(let k): d["kind"] = "key"; d["combo"] = k
        case .click(let p, let button, let count):
            d["kind"] = "click"; d["button"] = button.rawValue; d["count"] = count
            switch p {
            case .grid(let x, let y): d["grid"] = ["x": x, "y": y]
            case .global(let x, let y): d["global"] = ["x": x, "y": y]
            }
        case .scroll(let dir, let amount, let element):
            d["kind"] = "scroll"; d["direction"] = dir.rawValue; d["amount"] = amount
            if let e = element { d["element"] = e }
        case .wait(let s): d["kind"] = "wait"; d["seconds"] = s
        case .look: d["kind"] = "look"
        case .lookFiles(let s, let from): d["kind"] = "lookFiles"; d["path"] = s; d["from"] = from
        case .say(let t): d["kind"] = "say"; d["text"] = t
        case .system(let a): d["kind"] = "system"; d["system"] = a.rawValue
        case .done(let s): d["kind"] = "done"; if let s = s { d["summary"] = s }
        case .drag(let pts, let b): d["kind"] = "drag"; d["button"] = b.rawValue; d["points"] = pts.map(pointText)
        case .draw(let shape): d["kind"] = "draw"; d["shape"] = shape.name
        case .mouse(let p, let pt): d["kind"] = "mouse"; d["phase"] = p.rawValue; d["point"] = pointText(pt)
        case .watch(let s): d["kind"] = "watch"; d["seconds"] = s
        case .shell(let c): d["kind"] = "run"; d["command"] = c
        case .menu(let path): d["kind"] = "menu"; d["path"] = path
        case .findFiles(let what): d["kind"] = "find"; d["words"] = what
        case .readFile(let path): d["kind"] = "read"; d["path"] = path
        }
        return d
    }

    static func result(_ r: ActionResult) -> [String: Any] {
        return dict([("ok", r.ok), ("message", r.message), ("verified", r.verified),
                     ("fallback", r.fallback), ("newTargetPID", r.newTargetPID.map { Int($0) }),
                     ("millis", ms(r.millis))])
    }

    static func resultText(_ r: ActionResult) -> String {
        var s = (r.ok ? "ok" : "FAILED") + " (\(msText(r.millis)))"
        if !r.message.isEmpty { s += " " + r.message }
        if let v = r.verified { s += v ? " [verified]" : " [not verified]" }
        if let f = r.fallback { s += " [\(f)]" }
        return s
    }

    // MARK: Speech

    static func speechModel(_ m: SpeechModelInfo) -> [String: Any] {
        return dict([("id", m.id), ("name", m.name), ("family", m.family), ("path", m.path),
                     ("sizeBytes", Int(m.sizeBytes)), ("format", m.format.rawValue), ("source", m.source),
                     ("runnable", m.runnable), ("note", m.note), ("englishOnly", m.englishOnly)])
    }

    static func speechModelLine(_ m: SpeechModelInfo) -> String {
        var s = "\(m.name)  [\(m.format.rawValue)"
        if m.sizeBytes > 0 { s += ", \(bytes(m.sizeBytes))" }
        s += ", \(m.source)]"
        if !m.path.isEmpty { s += "  \(m.path)" }
        if let n = m.note, !n.isEmpty { s += "  (\(n))" }
        return s
    }

    static func download(_ o: SpeechDownloadOption) -> [String: Any] {
        return dict([("id", o.id), ("name", o.name), ("family", o.family), ("url", o.url.absoluteString),
                     ("fileName", o.fileName), ("sizeBytes", Int(o.sizeBytes)), ("sha256", o.sha256),
                     ("blurb", o.blurb), ("recommended", o.recommended)])
    }

    // MARK: Local LLMs

    static func llmModel(_ m: LLMModelInfo) -> [String: Any] {
        return dict([("id", m.id), ("server", m.server.rawValue), ("baseURL", m.baseURL), ("name", m.name),
                     ("sizeBytes", m.sizeBytes.map { Int($0) }), ("vision", m.vision), ("tools", m.tools),
                     ("thinking", m.thinking), ("loaded", m.loaded), ("parameterSize", m.parameterSize)])
    }

    static func llmModelLine(_ m: LLMModelInfo) -> String {
        var tags: [String] = []
        if m.vision { tags.append("vision") }
        if m.tools { tags.append("tools") }
        if m.thinking { tags.append("thinking") }
        if m.loaded == true { tags.append("loaded") }
        var s = "\(m.server.rawValue)  \(m.name)"
        if let p = m.parameterSize { s += "  \(p)" }
        if let b = m.sizeBytes { s += "  \(bytes(b))" }
        if !tags.isEmpty { s += "  [" + tags.joined(separator: ", ") + "]" }
        return s
    }

    static func server(_ s: LLMServerStatus) -> [String: Any] {
        return dict([("kind", s.kind.rawValue), ("baseURL", s.baseURL), ("running", s.running),
                     ("installedAppPath", s.installedAppPath)])
    }

    static func suggestion(_ s: VisionSuggestion) -> [String: Any] {
        return ["name": s.name, "ollamaTag": s.ollamaTag, "sizeBytes": Int(s.sizeBytes), "why": s.why]
    }

    // MARK: Screen

    static func element(_ e: UIElement) -> [String: Any] {
        return dict([("index", e.index), ("role", e.role), ("title", e.title),
                     ("value", e.isSecure ? nil : e.value),   // never a secure field's value
                     ("frame", rect(e.frame)), ("enabled", e.enabled), ("focused", e.focused),
                     ("secure", e.isSecure), ("context", e.context), ("pid", Int(e.pid)),
                     ("line", e.promptLine)])
    }

    static func snapshot(_ s: ScreenSnapshot, limit: Int?) -> [String: Any] {
        let shown = limit.map { Array(s.elements.prefix($0)) } ?? s.elements
        return dict([("app", s.appName), ("bundleID", s.bundleID), ("pid", Int(s.pid)),
                     ("windowTitle", s.windowTitle), ("windowFrame", s.windowFrame.map(rect)),
                     ("screenFrame", rect(s.screenFrame)), ("axAvailable", s.axAvailable),
                     ("readMillis", ms(s.readMillis)), ("elementCount", s.elements.count),
                     ("truncated", s.truncated), ("otherApps", s.otherApps),
                     ("elements", shown.map(element))])
    }

    // MARK: Agent events

    /// One agent event as (kind, plain text, JSON fields).
    static func event(_ e: AgentEvent) -> (kind: String, text: String, fields: [String: Any]) {
        switch e {
        case .started(let t): return ("started", quote(t), ["text": t])
        case .instant(let t): return ("instant", t, ["text": t])
        case .thinking(let t): return ("thinking", t, ["text": t])
        case .step(let a, _): return ("step", command(a), ["action": action(a)])
        case .result(let a, let r):
            return ("result", "\(command(a)) -> \(resultText(r))", ["action": action(a), "result": result(r)])
        case .needsConfirmation(let t, _): return ("confirm", t, ["text": t])
        case .said(let t): return ("said", t, ["text": t])
        case .asked(let t): return ("asked", t, ["text": t])
        case .aloud(let t): return ("aloud", t, ["text": t])
        case .answered(let t, let offer): return ("answered", t + " " + offer, ["text": t, "offer": offer])
        case .files(let files, let more):
            let names = files.enumerated().map { "\($0.offset + 1). \($0.element.name) (\($0.element.place))" }
            return ("files", names.joined(separator: "; ") + (more > 0 ? "; \(more) more" : ""), ["paths": files.map(\.path), "more": more])
        case .timing(let label, let v): return ("timing", "\(label): \(msText(v))", ["label": label, "millis": ms(v)])
        case .finished(let ok, let summary):
            return ("finished", (ok ? "success: " : "did not finish: ") + summary, ["success": ok, "summary": summary])
        }
    }

    /// "+1234 ms  kind      text", aligned for reading.
    static func eventLine(at millis: Double, kind: String, text: String) -> String {
        let stamp = "+\(Int(millis.rounded())) ms"
        return pad(stamp, 10) + pad(kind, 10) + text
    }

    static func pad(_ s: String, _ width: Int) -> String {
        return s.count >= width ? s + " " : s + String(repeating: " ", count: width - s.count)
    }
}
