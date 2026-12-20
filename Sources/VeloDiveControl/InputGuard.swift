// InputGuarding: the stop switch. A listen-only CGEventTap on its own thread and run
// loop (a busy main thread can never delay Esc-twice), ignoring every event that
// carries veloDiveSyntheticEventTag. Esc twice within 1 s -> onKill. Real keys, clicks,
// scrolls and drags -> onUserInput; plain pointer motion only after 3 moves within
// 250 ms (a bumped trackpad is not a takeover); reports are throttled to 4 a second.
// If the tap can't be created (no Input Monitoring / Accessibility), it falls back to
// NSEvent global + local monitors on the main thread.
//
// Adapted from Freefall (MIT): app/Sources/FreefallClient/InputTap.swift:23-101 and
// app/Sources/FreefallCore/Safety.swift:25-156 (moved off the main run loop).

import AppKit
import CoreGraphics
import ApplicationServices
import VeloDiveShared

final class InputGuard: InputGuarding {
    var onKill: (() -> Void)?
    var onUserInput: (() -> Void)?

    enum Mode: String { case stopped, eventTap, globalMonitor }

    private let lock = NSLock()
    private var _mode: Mode = .stopped
    private var tap: CFMachPort?
    private var tapRunLoop: CFRunLoop?
    private var retainedSelf: Unmanaged<InputGuard>?
    private var monitors: [Any] = []

    // Only touched on the tap thread (tap mode) or the main thread (monitor mode).
    private var lastEsc: Double = -10
    private var moves: [Double] = []
    private var lastReport: Double = -10
    private var lastFlags: UInt64 = 0

    static let escapeKeyCode: Int64 = 53
    static let killWindow: Double = 1.0
    static let throttle: Double = 0.25

    var mode: Mode { lock.lock(); defer { lock.unlock() }; return _mode }

    func start() {
        lock.lock()
        let running = _mode != .stopped
        lock.unlock()
        guard !running else { return }
        // Creating a keyboard event tap without access makes macOS show its "receive
        // keystrokes" prompt. The app starts the guard at launch, where nothing may prompt,
        // so only try the tap when access is already there (Input Monitoring, or
        // Accessibility, which also allows listening).
        if InputGuard.canListen(), startTap() {
            Log.info("input guard: listen-only event tap on its own thread", "control")
        } else {
            lock.lock(); _mode = .globalMonitor; lock.unlock()
            let add = { self.startMonitors() }
            if Thread.isMainThread { add() } else { DispatchQueue.main.async(execute: add) }
            Log.info("input guard: no keyboard listening access yet, using NSEvent monitors", "control")
            scheduleUpgrade()
        }
    }

    static func canListen() -> Bool {
        return CGPreflightListenEventAccess() || AXIsProcessTrusted()
    }

    private var upgradeTried = false

    /// While on the NSEvent fallback, checks every 3 s whether access was granted since,
    /// and moves to the event tap once (no prompt: canListen() only reads the state).
    private func scheduleUpgrade() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self = self, self.mode == .globalMonitor, !self.upgradeTried else { return }
            guard InputGuard.canListen() else { self.scheduleUpgrade(); return }
            self.upgradeTried = true
            self.stop()
            self.start()
        }
    }

    func stop() {
        lock.lock()
        let t = tap, rl = tapRunLoop, m = monitors, me = retainedSelf
        tap = nil
        tapRunLoop = nil
        monitors = []
        retainedSelf = nil
        _mode = .stopped
        lock.unlock()
        if let t = t {
            CGEvent.tapEnable(tap: t, enable: false)
            CFMachPortInvalidate(t)
        }
        if let rl = rl { CFRunLoopStop(rl) }
        if !m.isEmpty {
            let remove = { m.forEach { NSEvent.removeMonitor($0) } }
            if Thread.isMainThread { remove() } else { DispatchQueue.main.async(execute: remove) }
        }
        me?.release()
    }

    // MARK: Event tap

    private func startTap() -> Bool {
        let types: [CGEventType] = [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                    .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }
        let me = Unmanaged.passRetained(self)
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                           eventsOfInterest: mask, callback: { _, type, event, info in
            guard let info = info else { return Unmanaged.passUnretained(event) }
            Unmanaged<InputGuard>.fromOpaque(info).takeUnretainedValue().tapped(type, event)
            return Unmanaged.passUnretained(event)
        }, userInfo: me.toOpaque()) else {
            me.release()
            return false
        }
        lock.lock()
        tap = port
        retainedSelf = me
        _mode = .eventTap
        lock.unlock()
        let thread = Thread { [weak self] in
            guard let self = self, let source = CFMachPortCreateRunLoopSource(nil, port, 0) else { return }
            let rl = CFRunLoopGetCurrent()
            self.lock.lock()
            let stillOurs = self.tap === port
            if stillOurs { self.tapRunLoop = rl }
            self.lock.unlock()
            guard stillOurs else { return }
            CFRunLoopAddSource(rl, source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            CFRunLoopRun()
        }
        thread.name = "velodive.input-guard"
        thread.qualityOfService = .userInteractive
        thread.start()
        return true
    }

    func tapped(_ type: CGEventType, _ event: CGEvent) {     // internal for tests
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock(); let t = tap; lock.unlock()
            if let t = t { CGEvent.tapEnable(tap: t, enable: true) }
            return
        }
        if event.getIntegerValueField(.eventSourceUserData) == veloDiveSyntheticEventTag { return }
        let isEsc = type == .keyDown && event.getIntegerValueField(.keyboardEventKeycode) == InputGuard.escapeKeyCode
            && event.getIntegerValueField(.keyboardEventAutorepeat) == 0
        observe(type, isEsc: isEsc, flags: event.flags.rawValue)
    }

    // MARK: Shared rules

    /// The takeover and kill rules (one thread at a time: the tap thread or main).
    private func observe(_ type: CGEventType, isEsc: Bool, flags: UInt64) {
        let now = ProcessInfo.processInfo.systemUptime
        switch type {
        case .keyDown:
            if isEsc {
                if now - lastEsc <= InputGuard.killWindow {
                    lastEsc = -10
                    DispatchQueue.main.async { [weak self] in self?.onKill?() }
                } else {
                    lastEsc = now
                }
            }
        case .flagsChanged:
            // Remappers (Karabiner) re-post unchanged modifier state: not user input.
            let f = flags & 0x00FF_0000
            if f == lastFlags { return }
            lastFlags = f
        case .mouseMoved:
            moves = moves.filter { now - $0 <= 0.25 } + [now]
            if moves.count < 3 { return }
        default:
            break
        }
        if now - lastReport >= InputGuard.throttle {
            lastReport = now
            DispatchQueue.main.async { [weak self] in self?.onUserInput?() }
        }
    }

    // MARK: NSEvent fallback (main thread)

    private func startMonitors() {
        let mask: NSEvent.EventTypeMask = [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                           .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel]
        let handle: (NSEvent) -> Void = { [weak self] ev in
            guard let self = self else { return }
            if let cg = ev.cgEvent, cg.getIntegerValueField(.eventSourceUserData) == veloDiveSyntheticEventTag { return }
            guard let type = CGEventType(rawValue: UInt32(ev.type.rawValue)) else { return }
            let isEsc = ev.type == .keyDown && Int64(ev.keyCode) == InputGuard.escapeKeyCode && !ev.isARepeat
            self.observe(type, isEsc: isEsc, flags: UInt64(ev.modifierFlags.rawValue))
        }
        var added: [Any] = []
        if let g = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: handle) { added.append(g) }
        // Our own panels (the command field) get keys directly: watch those too.
        if let l = NSEvent.addLocalMonitorForEvents(matching: [.keyDown], handler: { ev in handle(ev); return ev }) {
            added.append(l)
        }
        lock.lock()
        if _mode == .globalMonitor { monitors = added } else { added.forEach { NSEvent.removeMonitor($0) } }
        lock.unlock()
    }
}
