// Drawing and dragging (21 Dec 2026, the user: "draw an apple on a canvas… it should work"): a
// stroke is the mouse held down while it moves, which a click can't do.
//
//   drag x1 y1 x2 y2 …      press at the first point, move through the rest, let go at the last
//   draw circle|ellipse|line|rect|curve …   VeloDive works out a smooth path and draws it the same way
//   mousedown / mousemove / mouseup x y     a stroke the model builds itself
//
// Strokes always use real (HID) mouse events: canvases (web pages in Chromium above all) ignore
// events posted to their process. In background mode that's one step with the real pointer, the
// way a click falls back (Executor+Pointer): the app comes forward for the stroke, the pointer
// goes back where the person left it, and their app comes back to the front. Points are 0...1000
// grid points on the last picture. A circle stays round: its radius is measured across.

import AppKit
import CoreGraphics
import VeloDiveShared

extension Executor {
    /// `drag`: the points, as global points, through the last picture.
    func drag(_ specs: [PointSpec], _ button: MouseButton, _ s: Step) -> ActionResult {
        switch Executor.strokePath(.drag(specs, button), frame: s.context.screenshot?.globalFrame) {
        case .failure(let why): return ActionResult(ok: false, message: why)
        case .success(let path): return stroke(path, button: button, what: "a stroke through \(specs.count) points", s)
        }
    }

    /// `draw <shape>`: the shape as a smooth path on the last picture.
    func draw(_ shape: DrawShape, _ s: Step) -> ActionResult {
        switch Executor.strokePath(.draw(shape), frame: s.context.screenshot?.globalFrame) {
        case .failure(let why): return ActionResult(ok: false, message: why)
        case .success(let path): return stroke(path, button: .left, what: "a \(shape.name)", s)
        }
    }

    enum PathResult { case success([CGPoint]), failure(String) }

    /// The stroke of a drag or draw as global points no more than 3 pt apart. Grid points map onto
    /// `frame` (the last picture's place on screen). Used by the executor and by previews.
    static func strokePath(_ action: Action, frame: CGRect?) -> PathResult {
        func g(_ x: Double, _ y: Double) -> CGPoint? {
            guard let f = frame else { return nil }
            return CGPoint(x: f.minX + x / 1000 * f.width, y: f.minY + y / 1000 * f.height)
        }
        let noPicture = "Drawing on grid points needs a picture first. Use look."
        var pts: [CGPoint] = []
        switch action {
        case .drag(let specs, _):
            for spec in specs {
                switch spec {
                case .global(let x, let y): pts.append(CGPoint(x: x, y: y))
                case .grid(let x, let y):
                    guard (0...1000).contains(x), (0...1000).contains(y) else {
                        return .failure("The point \(Int(x)),\(Int(y)) is outside the 0–1000 grid.")
                    }
                    guard let p = g(x, y) else { return .failure(noPicture) }
                    pts.append(p)
                }
            }
            // Through three or more points: a smooth curve (a hand-drawn stroke); two: a straight move.
            if pts.count >= 3 { pts = smoothCurve(through: pts) }
        case .draw(let shape):
            guard let f = frame else { return .failure(noPicture) }
            func pairs(_ nums: [Double]) -> [CGPoint] {
                var out: [CGPoint] = []
                var i = 0
                while i + 1 < nums.count { if let p = g(nums[i], nums[i + 1]) { out.append(p) }; i += 2 }
                return out
            }
            switch shape {
            case .line(let x1, let y1, let x2, let y2): pts = pairs([x1, y1, x2, y2])
            case .circle(let cx, let cy, let r):
                // Round on screen: the radius in grid units across, the same length down.
                guard let c = g(cx, cy) else { return .failure(noPicture) }
                let rad = CGFloat(r) / 1000 * f.width
                pts = ellipsePoints(center: c, rx: rad, ry: rad)
            case .ellipse(let cx, let cy, let rx, let ry):
                guard let c = g(cx, cy) else { return .failure(noPicture) }
                pts = ellipsePoints(center: c, rx: CGFloat(rx) / 1000 * f.width, ry: CGFloat(ry) / 1000 * f.height)
            case .rect(let x1, let y1, let x2, let y2): pts = pairs([x1, y1, x2, y1, x2, y2, x1, y2, x1, y1])
            case .curve(let nums): pts = smoothCurve(through: pairs(nums))
            case .polyline(let nums): pts = pairs(nums)
            }
        default:
            return .failure("Not a stroke.")
        }
        guard pts.count >= 2 else { return .failure("That stroke has no length.") }
        return .success(densified(pts))
    }

    /// `mousedown` / `mousemove` / `mouseup`: one part of a stroke. The button stays down between
    /// actions (released by Stop, Esc twice, or the end of the run).
    /// Foreground only: between the lines the button is down, so in the background the person's
    /// own mouse would drag. There, drag and draw do the same as one step and give the pointer back.
    func mouse(_ phase: MousePhase, _ spec: PointSpec, _ s: Step) -> ActionResult {
        // A mouseup always lets go (a held button must never stay down), whatever the mode.
        if s.background && phase != .up {
            return ActionResult(ok: false, message: "mousedown and mousemove work in the foreground only. In the background "
                                + "write the stroke as one line: drag x1 y1 x2 y2 x3 y3 … or draw curve x1 y1 x2 y2 x3 y3 ….")
        }
        let p: CGPoint
        switch resolve(spec, s) {
        case .success(let q): p = q
        case .failure(let r):
            if phase == .up, let held = poster.heldLeftPoint { p = held } else { return r }
        }
        if s.dryRun { return ActionResult(ok: true, message: "Would \(phase == .down ? "press the mouse" : phase == .up ? "let go of the mouse" : "move the mouse") at \(Int(p.x)),\(Int(p.y)).") }
        if phase != .up, let denied = needsAccessibility() { return denied }
        if phase != .up, let why = PowerGuard.refusal(at: p, pid: nil) { return ActionResult(ok: false, message: why) }
        if phase == .down {
            if poster.heldLeftPoint != nil {
                return ActionResult(ok: false, message: "The mouse button is already down: write mouseup x y first.")
            }
            let windows = WindowList.read()
            let pid = s.context.targetPID ?? WindowList.topAppWindow(at: p, in: windows)?.pid ?? targetPID(s)
            if let pid = pid {
                let (_, failure) = readyForRealEvent(at: p, pid: pid, verb: "drawn on", mustActivate: true, strict: false, s)
                if let f = failure { return f }
            }
            if s.cancelled { return ActionResult(ok: false, message: "Stopped.") }
        }
        indicate(p, "draw", s)
        switch phase {
        case .down:
            guard poster.mouseDown(at: p, cancelled: { s.cancelled }) else { return ActionResult(ok: false, message: "Stopped.") }
        case .move:
            guard poster.mouseDrag(to: p, cancelled: { s.cancelled }) else { return ActionResult(ok: false, message: "Stopped.") }
        case .up:
            poster.mouseUp(at: p, cancelled: { s.cancelled })
        }
        let word = phase == .down ? "Pressed the mouse" : (phase == .up ? "Let go of the mouse" : "Moved the mouse")
        return ActionResult(ok: true, message: "\(word) at \(Int(p.x)),\(Int(p.y)).")
    }

    /// `watch N`: just time passing; the frames are kept by FrameRecorder and the next turn's
    /// prompt gets them as one picture.
    func watch(_ seconds: Double, _ s: Step) -> ActionResult {
        let t = max(1, min(8, seconds.isFinite ? seconds : 5))
        if s.dryRun { return ActionResult(ok: true, message: "Would watch the screen for \(Executor.secs(t)).") }
        FrameRecorder.shared.watch(pid: targetPID(s), seconds: t)
        let end = Date().addingTimeInterval(t)
        while Date() < end {
            if s.cancelled { return ActionResult(ok: false, message: "Stopped.") }
            usleep(20_000)
        }
        return ActionResult(ok: true, message: "Watched the screen for \(Executor.secs(t)); the next picture shows those seconds.")
    }

    // MARK: - The stroke

    /// Presses at the first point, moves through the rest with the button down, lets go at the
    /// last. Real mouse events; in background mode the pointer and the person's app come back.
    private func stroke(_ pts: [CGPoint], button: MouseButton, what: String, _ s: Step) -> ActionResult {
        guard let first = pts.first, let last = pts.last, pts.count >= 2 else {
            return ActionResult(ok: false, message: "A stroke needs at least two points.")
        }
        guard pts.allSatisfy({ Displays.isOnScreen($0) }) else {
            return ActionResult(ok: false, message: "Part of that stroke is off the screen.")
        }
        if !s.dryRun, let denied = needsAccessibility() { return denied }
        let windows = WindowList.read()
        let pid = s.context.targetPID ?? WindowList.topAppWindow(at: first, in: windows)?.pid ?? targetPID(s)
        if let why = PowerGuard.refusal(at: first, pid: pid) { return ActionResult(ok: false, message: why) }
        if s.dryRun {
            return ActionResult(ok: true, message: "Would draw \(what) from \(Int(first.x)),\(Int(first.y)) to \(Int(last.x)),\(Int(last.y)) with the real pointer.")
        }
        indicate(first, "draw", s)
        let saved = Displays.pointerLocation()
        let prev = RunningApps.frontmostPID()
        var prep = RealEventPrep()
        if let pid = pid {
            let (ready, failure) = readyForRealEvent(at: first, pid: pid, verb: "drawn on", mustActivate: true, strict: s.background, s)
            if let f = failure {
                if ready.broughtForward, let q = prev { returnFront(from: pid, to: q, s) }
                return f
            }
            prep = ready
        }
        ScreenChange.notePath(pts)     // "did it draw anything?" looks along this path (ScreenChange.swift)
        let ok = poster.drag(path: pts, button: button, cancelled: { s.cancelled })
        if s.background {
            usleep(40_000)
            CGWarpMouseCursorPosition(saved)
            CGAssociateMouseAndMouseCursorPosition(1)
            if prep.broughtForward, let q = prev, let pid = pid { returnFront(from: pid, to: q, s) }
        }
        guard ok else { return ActionResult(ok: false, message: "Stopped.") }
        let app = pid.map { RunningApps.name(of: $0) } ?? "the screen"
        return ActionResult(ok: true, message: "Drew \(what) from \(Int(first.x)),\(Int(first.y)) to \(Int(last.x)),\(Int(last.y)) in \(app).",
                            fallback: s.background ? prep.fallback("moved the pointer for one stroke", app) : nil)
    }

    private enum Resolved { case success(CGPoint), failure(ActionResult) }

    private func resolve(_ spec: PointSpec, _ s: Step) -> Resolved {
        switch spec {
        case .global(let x, let y): return .success(CGPoint(x: x, y: y))
        case .grid(let x, let y):
            guard let shot = s.context.screenshot else {
                return .failure(ActionResult(ok: false, message: "A grid point needs a picture first. Use look."))
            }
            guard let p = shot.globalPoint(gridX: x, gridY: y) else {
                return .failure(ActionResult(ok: false, message: "The point \(Int(x)),\(Int(y)) is outside the 0–1000 grid."))
            }
            return .success(p)
        }
    }

    // MARK: - Paths

    /// 72 points around an ellipse, starting at the top, closed.
    static func ellipsePoints(center c: CGPoint, rx: CGFloat, ry: CGFloat) -> [CGPoint] {
        let n = 72
        return (0...n).map { i in
            let a = -Double.pi / 2 + 2 * Double.pi * Double(i) / Double(n)
            return CGPoint(x: c.x + rx * CGFloat(cos(a)), y: c.y + ry * CGFloat(sin(a)))
        }
    }

    /// A Catmull-Rom curve through the points (16 steps per span); two points stay a line.
    static func smoothCurve(through p: [CGPoint]) -> [CGPoint] {
        guard p.count >= 3 else { return p }
        var out: [CGPoint] = [p[0]]
        for i in 0..<(p.count - 1) {
            let p0 = p[max(0, i - 1)], p1 = p[i], p2 = p[i + 1], p3 = p[min(p.count - 1, i + 2)]
            for k in 1...16 {
                let t = CGFloat(k) / 16, t2 = t * t, t3 = t2 * t
                let x = 0.5 * ((2 * p1.x) + (-p0.x + p2.x) * t + (2 * p0.x - 5 * p1.x + 4 * p2.x - p3.x) * t2 + (-p0.x + 3 * p1.x - 3 * p2.x + p3.x) * t3)
                let y = 0.5 * ((2 * p1.y) + (-p0.y + p2.y) * t + (2 * p0.y - 5 * p1.y + 4 * p2.y - p3.y) * t2 + (-p0.y + 3 * p1.y - 3 * p2.y + p3.y) * t3)
                out.append(CGPoint(x: x, y: y))
            }
        }
        return out
    }

    /// Points no more than 3 pt apart, so apps that join mouse events with straight lines draw a
    /// smooth stroke.
    static func densified(_ p: [CGPoint]) -> [CGPoint] {
        guard var prev = p.first else { return p }
        var out: [CGPoint] = [prev]
        for q in p.dropFirst() {
            let d = hypot(q.x - prev.x, q.y - prev.y)
            let steps = max(1, Int(ceil(d / 3)))
            for k in 1...steps {
                let t = CGFloat(k) / CGFloat(steps)
                out.append(CGPoint(x: prev.x + (q.x - prev.x) * t, y: prev.y + (q.y - prev.y) * t))
            }
            prev = q
        }
        return out
    }
}
