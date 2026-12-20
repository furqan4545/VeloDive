// Global hot keys with press AND release through Carbon's RegisterEventHotKey.
// Needs no permission, works on macOS 10.15+ on Intel and Apple silicon.
// One shared event handler dispatches by hot key id (Freefall installed one per key).
// Adapted from Freefall (MIT): app/Sources/FreefallApp/main.swift:494-530

import AppKit
import Carbon

final class HotKeyCenter {
    static let shared = HotKeyCenter()

    private struct Entry {
        var ref: EventHotKeyRef?
        var down: () -> Void
        var up: (() -> Void)?
    }

    private var handler: EventHandlerRef?
    private var entries: [UInt32: Entry] = [:]
    private var nextID: UInt32 = 1
    private static let signature: OSType = 0x5359_534F   // "SYSO"

    private init() {}

    /// Registers `combo`. Returns the id to unregister with, or the Carbon error
    /// (eventHotKeyExistsErr when another app owns the combo).
    func register(_ combo: KeyCombo, down: @escaping () -> Void, up: (() -> Void)? = nil) -> Result<UInt32, OSStatusError> {
        installHandlerIfNeeded()
        let id = nextID
        nextID += 1
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(combo.keyCode, combo.carbonModifiers,
                                         EventHotKeyID(signature: HotKeyCenter.signature, id: id),
                                         GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, ref != nil else { return .failure(OSStatusError(status: status)) }
        entries[id] = Entry(ref: ref, down: down, up: up)
        return .success(id)
    }

    func unregister(_ id: UInt32) {
        guard let e = entries.removeValue(forKey: id) else { return }
        if let ref = e.ref { UnregisterEventHotKey(ref) }
    }

    func unregisterAll() {
        for id in Array(entries.keys) { unregister(id) }
    }

    fileprivate func dispatch(id: UInt32, pressed: Bool) -> Bool {
        guard let e = entries[id] else { return false }
        if pressed { e.down() } else { e.up?() }
        return true
    }

    private func installHandlerIfNeeded() {
        guard handler == nil else { return }
        var types = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            guard let event = event else { return OSStatus(eventNotHandledErr) }
            var hid = EventHotKeyID()
            let err = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                        EventParamType(typeEventHotKeyID), nil,
                                        MemoryLayout<EventHotKeyID>.size, nil, &hid)
            guard err == noErr, hid.signature == HotKeyCenter.signature else { return OSStatus(eventNotHandledErr) }
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            // Carbon calls us on the main thread (the application event target).
            return HotKeyCenter.shared.dispatch(id: hid.id, pressed: pressed) ? noErr : OSStatus(eventNotHandledErr)
        }, types.count, &types, nil, &handler)
    }
}

struct OSStatusError: Error {
    let status: OSStatus
    /// eventHotKeyExistsErr: another app (or macOS) already registered this combo exclusively.
    var isTaken: Bool { status == OSStatus(eventHotKeyExistsErr) }
}
