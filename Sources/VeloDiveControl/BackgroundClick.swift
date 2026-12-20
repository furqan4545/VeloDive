// A click inside one app's window that doesn't move the pointer and doesn't bring the window
// forward. The recipe is from QwenLM/open-computer-use (Apache-2.0), cua-driver
// platform-macos/src/input/skylight.rs and mouse.rs (study: docs/study/open-computer-use):
//  1. "Focus without raise" (from yabai): a 248-byte event record posted to the window owner's
//     process makes it the active app for input, while its window stays where it is in the stack.
//  2. A mouse move, then a click at (-1, -1) just outside the window (it opens a web page's
//     "real user gesture" gate without touching anything), then the real down/up.
//  3. Every event carries the window number, the target pid and a window-local point, and goes
//     through SkyLight's SLEventPostToPid. The public CGEventPostToPid skips the "user activity"
//     step, so Finder and web pages ignore those clicks: live, VeloDive's old posted clicks on
//     Finder files changed nothing.
// Tested here: a file in a Finder window behind Claude got selected, and a button on a Safari
// page behind Claude counted a real ("trusted") click; the pointer and the front app stayed put.
// Private SkyLight calls, resolved with dlopen/dlsym: any that is missing (an old macOS) turns
// this off and VeloDive clicks as before. Off with VELODIVE_NO_BACKGROUND_CLICK=1. Any thread.

import AppKit
import CoreGraphics
import VeloDiveShared

enum BackgroundClick {
    private typealias PostToPidFn = @convention(c) (pid_t, UnsafeMutableRawPointer) -> Void
    private typealias SetIntFn = @convention(c) (UnsafeMutableRawPointer, UInt32, Int64) -> Void
    private typealias SetLocFn = @convention(c) (UnsafeMutableRawPointer, Double, Double) -> Void
    private typealias MainConnFn = @convention(c) () -> UInt32
    private typealias OwnerFn = @convention(c) (UInt32, UInt32, UnsafeMutablePointer<UInt32>) -> Int32
    private typealias ConnPSNFn = @convention(c) (UInt32, UnsafeMutableRawPointer) -> Int32
    private typealias PostRecFn = @convention(c) (UnsafeRawPointer, UnsafeRawPointer) -> Int32
    private typealias PidPSNFn = @convention(c) (pid_t, UnsafeMutableRawPointer) -> Int32

    private struct Calls {
        let postToPid: PostToPidFn
        let setInt: SetIntFn
        let setLoc: SetLocFn
        let postRecord: PostRecFn
        let mainConn: MainConnFn?
        let owner: OwnerFn?
        let connPSN: ConnPSNFn?
        let pidPSN: PidPSNFn?
    }

    private static let calls: Calls? = {
        guard ProcessInfo.processInfo.environment["VELODIVE_NO_BACKGROUND_CLICK"] == nil else { return nil }
        _ = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
        let all = UnsafeMutableRawPointer(bitPattern: -2)    // RTLD_DEFAULT
        func fn<T>(_ name: String, _ t: T.Type) -> T? { dlsym(all, name).map { unsafeBitCast($0, to: t) } }
        guard let post = fn("SLEventPostToPid", PostToPidFn.self), let setInt = fn("SLEventSetIntegerValueField", SetIntFn.self),
              let setLoc = fn("CGEventSetWindowLocation", SetLocFn.self), let rec = fn("SLPSPostEventRecordTo", PostRecFn.self) else {
            Log.info("background click: SkyLight calls not found on this macOS; clicks move the pointer as before", "control")
            return nil
        }
        return Calls(postToPid: post, setInt: setInt, setLoc: setLoc, postRecord: rec,
                     mainConn: fn("CGSMainConnectionID", MainConnFn.self), owner: fn("SLSGetWindowOwner", OwnerFn.self),
                     connPSN: fn("SLSGetConnectionPSN", ConnPSNFn.self), pidPSN: fn("GetProcessForPID", PidPSNFn.self))
    }()

    private static let lock = NSLock()
    /// Apps where a pointer-free click changed nothing (the brain reports it): those get the real
    /// pointer for the rest of the session.
    private static var ignoredBy = Set<String>()

    static var available: Bool { return calls != nil }

    /// Background clicks may be tried in this app.
    static func usable(pid: pid_t) -> Bool {
        guard available, pid > 0 else { return false }
        lock.lock(); defer { lock.unlock() }
        return !ignoredBy.contains(key(pid))
    }

    /// A pointer-free click in this app changed nothing: its next clicks use the real pointer.
    static func markIgnored(pid: pid_t) {
        guard pid > 0 else { return }
        lock.lock(); ignoredBy.insert(key(pid)); lock.unlock()
        Log.info("background click: \(RunningApps.name(of: pid)) ignored a pointer-free click; real clicks there from now on", "control")
    }

    private static func key(_ pid: pid_t) -> String {
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "pid \(pid)"
    }

    /// Clicks `count` times (1 or 2, left button) at global point `p` in window `window` of `pid`.
    /// `windowOrigin`: the window's top-left in global points. false when it couldn't be sent.
    static func click(pid: pid_t, window: CGWindowID, at p: CGPoint, windowOrigin: CGPoint, count: Int,
                      cancelled: () -> Bool) -> Bool {
        guard let c = calls, count >= 1, count <= 2 else { return false }
        let focused = focusWithoutRaise(c, pid: pid, window: window)
        usleep(50_000)                       // AppKit takes the new active state before the events
        if cancelled() { return false }
        let src = CGEventSource(stateID: .combinedSessionState)
        let group = Int64(DispatchTime.now().uptimeNanoseconds % 1_000_000_000)
        let local = CGPoint(x: p.x - windowOrigin.x, y: p.y - windowOrigin.y)
        let off = CGPoint(x: -1, y: -1)
        func send(_ type: CGEventType, at point: CGPoint, local: CGPoint, state: Int64, phase: Int64) -> Bool {
            guard let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: point, mouseButton: .left) else { return false }
            let raw = Unmanaged.passUnretained(e).toOpaque()
            for (field, value) in [(0, phase), (1, state), (3, 0), (7, 3), (40, Int64(pid)), (51, Int64(window)),
                                   (91, Int64(window)), (92, Int64(window)), (58, group)] as [(UInt32, Int64)] {
                c.setInt(raw, field, value)
            }
            c.setLoc(raw, local.x, local.y)
            c.postToPid(pid, raw)
            return true
        }
        guard send(.mouseMoved, at: p, local: local, state: 0, phase: 2) else { return false }
        usleep(15_000)
        // The gesture primer just outside the window (web pages accept the real click after it).
        _ = send(.leftMouseDown, at: off, local: off, state: 1, phase: 1)
        usleep(1_000)
        _ = send(.leftMouseUp, at: off, local: off, state: 1, phase: 2)
        usleep(100_000)
        for i in 1...count {
            if cancelled() { return false }
            guard send(.leftMouseDown, at: p, local: local, state: Int64(i), phase: 3) else { return false }
            usleep(1_000)
            guard send(.leftMouseUp, at: p, local: local, state: Int64(i), phase: 3) else { return false }
            if i < count { usleep(80_000) }
        }
        Log.debug("background click \(count)× at \(Int(p.x)),\(Int(p.y)) in window #\(window) of \(RunningApps.name(of: pid))"
                  + "\(focused ? "" : " (focus-without-raise not accepted)")", "control")
        return true
    }

    /// Scroll-wheel ticks at global point `p` in window `window` of `pid`, without moving the
    /// pointer or raising the window (cua-driver input/mouse.rs scroll_wheel_at_xy): a stamped
    /// mouse move first (a background window keeps a stale hit-test point, so a nested scroller
    /// would get the wheel nowhere), then wheel events carrying the window number, the pid and the
    /// window-local point, through SLEventPostToPid and the public post. Edge and Chrome ignore
    /// the plain posted wheel (live: ten "scrolled" reports, the page never moved).
    /// dy > 0 scrolls up (toward the start), as in CGEvent. false when it couldn't be sent.
    static func scroll(pid: pid_t, window: CGWindowID, at p: CGPoint, windowOrigin: CGPoint, dy: Int, dx: Int,
                       cancelled: () -> Bool) -> Bool {
        guard let c = calls, dy != 0 || dx != 0 else { return false }
        let src = CGEventSource(stateID: .combinedSessionState)
        let local = CGPoint(x: p.x - windowOrigin.x, y: p.y - windowOrigin.y)
        func stamp(_ e: CGEvent) -> UnsafeMutableRawPointer {
            let raw = Unmanaged.passUnretained(e).toOpaque()
            for (field, value) in [(40, Int64(pid)), (51, Int64(window)), (91, Int64(window)), (92, Int64(window))] as [(UInt32, Int64)] {
                c.setInt(raw, field, value)
            }
            c.setLoc(raw, local.x, local.y)
            return raw
        }
        if let mv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left) {
            let raw = stamp(mv)
            c.setInt(raw, 7, 3)
            c.postToPid(pid, raw)
            mv.postToPid(pid)
        }
        usleep(12_000)
        var restY = dy, restX = dx
        while restY != 0 || restX != 0 {
            if cancelled() { return false }
            let sy = max(-3, min(3, restY)), sx = max(-3, min(3, restX))
            restY -= sy
            restX -= sx
            guard let e = CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 2,
                                  wheel1: Int32(sy), wheel2: Int32(sx), wheel3: 0) else { return false }
            e.location = p
            let raw = stamp(e)
            c.postToPid(pid, raw)
            e.postToPid(pid)
            usleep(30_000)
        }
        Log.debug("background wheel \(dy) lines at \(Int(p.x)),\(Int(p.y)) in window #\(window) of \(RunningApps.name(of: pid))", "control")
        return true
    }

    /// yabai's focus-without-raise record, posted to the window owner's process.
    private static func focusWithoutRaise(_ c: Calls, pid: pid_t, window: CGWindowID) -> Bool {
        var psn = [UInt8](repeating: 0, count: 8)
        var found = false
        if let mc = c.mainConn, let owner = c.owner, let connPSN = c.connPSN {
            var conn: UInt32 = 0
            if owner(mc(), window, &conn) == 0, conn != 0 {
                found = psn.withUnsafeMutableBytes { connPSN(conn, $0.baseAddress!) } == 0
            }
        }
        if !found, let pidPSN = c.pidPSN {
            found = psn.withUnsafeMutableBytes { pidPSN(pid, $0.baseAddress!) } == 0
        }
        guard found else { return false }
        var record = [UInt8](repeating: 0, count: 0xF8)
        record[0x04] = 0xF8
        record[0x08] = 0x0D
        record[0x8A] = 0x01
        withUnsafeBytes(of: window.littleEndian) { for i in 0..<4 { record[0x3C + i] = $0[i] } }
        return psn.withUnsafeBytes { p in record.withUnsafeBytes { c.postRecord(p.baseAddress!, $0.baseAddress!) } } == 0
    }
}

public extension ControlModule {
    /// The brain saw a pointer-free click in this app change nothing: real clicks there from now on.
    static func backgroundClickIgnored(pid: pid_t) { BackgroundClick.markIgnored(pid: pid) }
}
