// System actions that need no window: volume and mute (CoreAudio), media keys
// (NX_SYSDEFINED events), Caps Lock (the HID system's lock state), a screenshot file
// (/usr/sbin/screencapture), Show Desktop and Mission Control (Dock notifications).
// None of these move the pointer.

import AppKit
import CoreAudio
import IOKit
import IOKit.hidsystem
import VeloDiveShared

enum SystemControls {
    /// One press of the volume keys is 1/16 of the range.
    static let volumeStep: Float32 = 0.0625

    // MARK: Volume (CoreAudio, default output device)

    private static func defaultOutputDevice() -> AudioObjectID? {
        var dev = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        let err = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev)
        return err == noErr && dev != 0 ? dev : nil
    }

    /// 'vmvc': kAudioHardwareServiceDeviceProperty_VirtualMainVolume (the value the
    /// volume keys change; spelled out so we need not link AudioToolbox).
    private static let virtualMainVolume: AudioObjectPropertySelector = 0x766D_7663

    private static func readFloat(_ dev: AudioObjectID, _ sel: AudioObjectPropertySelector, element: UInt32 = 0) -> Float32? {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
        guard AudioObjectHasProperty(dev, &addr) else { return nil }
        var v = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &v) == noErr ? v : nil
    }

    private static func writeFloat(_ dev: AudioObjectID, _ sel: AudioObjectPropertySelector, _ value: Float32, element: UInt32 = 0) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
        guard AudioObjectHasProperty(dev, &addr) else { return false }
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(dev, &addr, &settable) == noErr, settable.boolValue else { return false }
        var v = value
        return AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &v) == noErr
    }

    private static func readMute(_ dev: AudioObjectID) -> Bool? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput, mElement: 0)
        guard AudioObjectHasProperty(dev, &addr) else { return nil }
        var v = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &v) == noErr ? v != 0 : nil
    }

    private static func writeMute(_ dev: AudioObjectID, _ on: Bool) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput, mElement: 0)
        var settable: DarwinBoolean = false
        guard AudioObjectHasProperty(dev, &addr), AudioObjectIsPropertySettable(dev, &addr, &settable) == noErr,
              settable.boolValue else { return false }
        var v: UInt32 = on ? 1 : 0
        return AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &v) == noErr
    }

    /// Current output volume 0...1 (the main control, else the average of channels 1 and 2).
    static func volume() -> Float32? {
        guard let dev = defaultOutputDevice() else { return nil }
        if let v = readFloat(dev, virtualMainVolume) { return v }
        if let v = readFloat(dev, kAudioDevicePropertyVolumeScalar, element: 0) { return v }
        let ch = [1, 2].compactMap { readFloat(dev, kAudioDevicePropertyVolumeScalar, element: UInt32($0)) }
        return ch.isEmpty ? nil : ch.reduce(0, +) / Float32(ch.count)
    }

    private static func setVolume(_ v: Float32) -> Bool {
        guard let dev = defaultOutputDevice() else { return false }
        let x = max(0, min(1, v))
        if writeFloat(dev, virtualMainVolume, x) { return true }
        if writeFloat(dev, kAudioDevicePropertyVolumeScalar, x, element: 0) { return true }
        let a = writeFloat(dev, kAudioDevicePropertyVolumeScalar, x, element: 1)
        let b = writeFloat(dev, kAudioDevicePropertyVolumeScalar, x, element: 2)
        return a || b
    }

    static func changeVolume(up: Bool, dryRun: Bool) -> ActionResult {
        guard let cur = volume() else {
            if dryRun { return ActionResult(ok: true, message: "Would press the volume \(up ? "up" : "down") key.") }
            // No software volume (e.g. HDMI): the volume key is all macOS offers either.
            let ok = mediaKey(up ? 0 : 1)        // NX_KEYTYPE_SOUND_UP / _DOWN
            return ActionResult(ok: ok, message: ok ? "Pressed volume \(up ? "up" : "down")." : "This output has no volume control.")
        }
        // Snap to the 1/16 grid like the volume keys.
        let steps = (cur / volumeStep).rounded()
        let target = max(0, min(1, (steps + (up ? 1 : -1)) * volumeStep))
        if dryRun {
            return ActionResult(ok: true, message: "Would set the volume from \(pct(cur)) to \(pct(target)).")
        }
        guard setVolume(target) else { return ActionResult(ok: false, message: "macOS did not let VeloDive change the volume of this output.") }
        if up, let dev = defaultOutputDevice(), readMute(dev) == true { _ = writeMute(dev, false) }
        let now = volume() ?? target
        return ActionResult(ok: true, message: "Volume \(pct(now)).", verified: abs(now - target) < 0.02)
    }

    /// Whether another app is sending sound to any output; nil when it can't be told (before macOS 14.2).
    /// Not the output device's own "in use": VeloDive's voice keeps that on during a request.
    static func isPlaying() -> Bool? {
        guard #available(macOS 14.2, *) else { return nil }
        func address(_ s: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
            return AudioObjectPropertyAddress(mSelector: s, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        }
        func number(_ o: AudioObjectID, _ s: AudioObjectPropertySelector) -> UInt32? {
            var a = address(s), v = UInt32(0), size = UInt32(MemoryLayout<UInt32>.size)
            return AudioObjectGetPropertyData(o, &a, 0, nil, &size, &v) == noErr ? v : nil
        }
        var list = address(kAudioHardwarePropertyProcessObjectList), size = UInt32(0)
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &list, 0, nil, &size) == noErr else { return nil }
        var all = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard !all.isEmpty else { return false }
        guard AudioObjectGetPropertyData(system, &list, 0, nil, &size, &all) == noErr else { return nil }
        let own = UInt32(bitPattern: getpid())
        // (An app that also listens is in a call: its sound isn't music that "pause" would stop.)
        return all.contains { number($0, kAudioProcessPropertyPID) != own && number($0, kAudioProcessPropertyIsRunningOutput) == 1
            && number($0, kAudioProcessPropertyIsRunningInput) != 1 }
    }

    /// `to`: true = off, false = on, nil = the other way round.
    static func toggleMute(to want: Bool? = nil, dryRun: Bool) -> ActionResult {
        guard let dev = defaultOutputDevice(), let muted = readMute(dev) else {
            if dryRun { return ActionResult(ok: true, message: "Would press the mute key.") }
            let ok = mediaKey(7)                 // NX_KEYTYPE_MUTE
            return ActionResult(ok: ok, message: ok ? "Pressed mute." : "This output can't be muted.")
        }
        if let w = want, w == muted { return ActionResult(ok: true, message: muted ? "The sound is off already." : "The sound is on already.", verified: true) }
        if dryRun { return ActionResult(ok: true, message: muted ? "Would unmute the sound." : "Would mute the sound.") }
        guard writeMute(dev, !muted) else { return ActionResult(ok: false, message: "macOS did not let VeloDive mute this output.") }
        let now = readMute(dev)
        return ActionResult(ok: true, message: !muted ? "Sound muted." : "Sound unmuted.", verified: now == !muted)
    }

    private static func pct(_ v: Float32) -> String { "\(Int((v * 100).rounded()))%" }

    // MARK: Media keys

    /// Posts a system-defined media key (NX_KEYTYPE_*: 0 sound up, 1 down, 7 mute,
    /// 16 play/pause, 17 next, 18 previous) down and up, tagged as ours.
    @discardableResult
    static func mediaKey(_ key: Int) -> Bool {
        guard CGPreflightPostEventAccess() else { return false }   // needs Accessibility
        var ok = true
        for down in [true, false] {
            let state = down ? 0xA : 0xB
            guard let ev = NSEvent.otherEvent(with: .systemDefined, location: .zero,
                                              modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state << 8)),
                                              timestamp: 0, windowNumber: 0, context: nil, subtype: 8,
                                              data1: (key << 16) | (state << 8), data2: -1),
                  let cg = ev.cgEvent else { ok = false; continue }
            cg.setIntegerValueField(.eventSourceUserData, value: veloDiveSyntheticEventTag)
            cg.post(tap: .cghidEventTap)
            usleep(10_000)
        }
        return ok
    }

    // MARK: Caps Lock

    /// Toggles Caps Lock through the HID system's lock state (a posted key event would
    /// reach one app but not change the lock or its light).
    static func toggleCapsLock(dryRun: Bool) -> ActionResult {
        guard let state = capsLockState() else {
            return ActionResult(ok: false, message: "macOS did not let VeloDive read the Caps Lock state.")
        }
        if dryRun { return ActionResult(ok: true, message: state ? "Would turn Caps Lock off." : "Would turn Caps Lock on.") }
        guard withHIDSystem({ IOHIDSetModifierLockState($0, Int32(kIOHIDCapsLockState), !state) == KERN_SUCCESS }) == true else {
            return ActionResult(ok: false, message: "macOS did not let VeloDive change Caps Lock.")
        }
        let now = capsLockState()
        return ActionResult(ok: true, message: !state ? "Caps Lock is on." : "Caps Lock is off.", verified: now.map { $0 == !state })
    }

    /// Current Caps Lock state, nil when it can't be read.
    static func capsLockState() -> Bool? {
        return withHIDSystem { connect -> Bool? in
            var on = false
            return IOHIDGetModifierLockState(connect, Int32(kIOHIDCapsLockState), &on) == KERN_SUCCESS ? on : nil
        } ?? nil
    }

    /// Runs `body` with a connection to the HID system (closed afterwards); nil when it
    /// can't be opened.
    private static func withHIDSystem<T>(_ body: (io_connect_t) -> T) -> T? {
        // Port 0 = the default main port (kIOMasterPortDefault, renamed on macOS 12).
        let service = IOServiceGetMatchingService(0, IOServiceMatching(kIOHIDSystemClass))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        var connect: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &connect) == KERN_SUCCESS else { return nil }
        defer { IOServiceClose(connect) }
        return body(connect)
    }

    // MARK: Screenshot file

    /// Saves the whole screen like ⇧⌘3, silently, where the user's screenshots go
    /// (their custom location, else the Desktop).
    static func saveScreenshot(dryRun: Bool, cancelled: () -> Bool) -> ActionResult {
        let fm = FileManager.default
        var dir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
        if let loc = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location") {
            let p = (loc as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue { dir = URL(fileURLWithPath: p) }
        }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let file = dir.appendingPathComponent("Screenshot \(f.string(from: Date())).png")
        if dryRun { return ActionResult(ok: true, message: "Would save a screenshot to \(file.path).") }
        guard CGPreflightScreenCaptureAccess() else {
            return ActionResult(ok: false, message: "VeloDive can't take screenshots yet. Turn on VeloDive in System Settings › Privacy & Security › Screen Recording.")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", file.path]
        do { try p.run() } catch {
            return ActionResult(ok: false, message: "Couldn't run screencapture: \(error.localizedDescription)")
        }
        let end = Date().addingTimeInterval(4)
        while p.isRunning, Date() < end, !cancelled() { usleep(20_000) }
        if p.isRunning { p.terminate() }
        let saved = fm.fileExists(atPath: file.path)
        return ActionResult(ok: saved, message: saved ? "Saved a screenshot to \(file.lastPathComponent) on the \(dir.lastPathComponent)."
                                                      : "The screenshot was not saved.", verified: saved)
    }

    // MARK: Show Desktop / Mission Control

    private typealias DockNotify = @convention(c) (CFString, UnsafeMutableRawPointer?) -> Void
    private static let dockNotify: DockNotify? = {
        // Private but long-standing (HIServices): the Dock acts as if its hot key was pressed.
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CoreDockSendNotification").map { unsafeBitCast($0, to: DockNotify.self) }
    }()

    static func showDesktop(dryRun: Bool) -> ActionResult {
        if dryRun { return ActionResult(ok: true, message: "Would show the desktop.") }
        if let n = dockNotify { n("com.apple.showdesktop.awake" as CFString, nil); return ActionResult(ok: true, message: "Showing the desktop.") }
        return runMissionControl(["1"], "Showing the desktop.")
    }

    static func missionControl(dryRun: Bool) -> ActionResult {
        if dryRun { return ActionResult(ok: true, message: "Would open Mission Control.") }
        if let n = dockNotify { n("com.apple.expose.awake" as CFString, nil); return ActionResult(ok: true, message: "Opened Mission Control.") }
        return runMissionControl([], "Opened Mission Control.")
    }

    private static func runMissionControl(_ args: [String], _ message: String) -> ActionResult {
        let paths = ["/System/Applications/Mission Control.app/Contents/MacOS/Mission Control",
                     "/Applications/Mission Control.app/Contents/MacOS/Mission Control"]
        guard let path = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return ActionResult(ok: false, message: "Mission Control isn't available on this Mac.")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        do { try p.run() } catch { return ActionResult(ok: false, message: "Couldn't start Mission Control.") }
        return ActionResult(ok: true, message: message)
    }
}
