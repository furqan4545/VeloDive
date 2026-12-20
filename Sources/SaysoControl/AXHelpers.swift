// Thin, fail-soft wrappers over the Accessibility C API.
//
// Every helper arms the element with a short messaging timeout before it talks to
// the other process, so a hung app costs at most that long instead of the system
// default (about 6 s). AXUIElementSetMessagingTimeout is a local call (no IPC) and
// is NOT inherited by elements an app hands back, so we set it on every element.

import AppKit
import ApplicationServices

enum AX {
    /// Timeout for calls on the action path (executor).
    static let actionTimeout: Float = 0.25
    /// Timeout for calls on the read path (snapshot walk).
    static let readTimeout: Float = 0.15

    // MARK: Elements

    static func app(_ pid: pid_t, timeout: Float = actionTimeout) -> AXUIElement {
        let e = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(e, timeout)
        return e
    }

    @inline(__always)
    static func arm(_ e: AXUIElement, _ timeout: Float = actionTimeout) {
        AXUIElementSetMessagingTimeout(e, timeout)
    }

    static func pid(_ e: AXUIElement) -> pid_t {
        var p: pid_t = 0
        AXUIElementGetPid(e, &p)
        return p
    }

    /// Casts a CF value to an AXUIElement when it is one.
    static func asElement(_ v: CFTypeRef?) -> AXUIElement? {
        guard let v = v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    static func asElements(_ v: CFTypeRef?) -> [AXUIElement] {
        guard let v = v, CFGetTypeID(v) == CFArrayGetTypeID() else { return [] }
        return (v as? [AnyObject] ?? []).compactMap { asElement($0) }
    }

    // MARK: Attributes

    static func attr(_ e: AXUIElement, _ name: String, timeout: Float = actionTimeout) -> CFTypeRef? {
        arm(e, timeout)
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }

    static func string(_ e: AXUIElement, _ name: String, timeout: Float = actionTimeout) -> String? {
        return stringValue(attr(e, name, timeout: timeout))
    }

    static func element(_ e: AXUIElement, _ name: String, timeout: Float = actionTimeout) -> AXUIElement? {
        return asElement(attr(e, name, timeout: timeout))
    }

    static func elements(_ e: AXUIElement, _ name: String, timeout: Float = actionTimeout) -> [AXUIElement] {
        return asElements(attr(e, name, timeout: timeout))
    }

    static func bool(_ e: AXUIElement, _ name: String, timeout: Float = actionTimeout) -> Bool? {
        return attr(e, name, timeout: timeout) as? Bool
    }

    static func role(_ e: AXUIElement) -> String {
        return string(e, kAXRoleAttribute) ?? ""
    }

    static func frame(_ e: AXUIElement, timeout: Float = actionTimeout) -> CGRect? {
        guard let vals = batch(e, [kAXPositionAttribute, kAXSizeAttribute], timeout: timeout).values else { return nil }
        return frame(position: vals[0], size: vals[1])
    }

    /// Builds a frame from AX position and size values (nil when either is missing).
    static func frame(position: CFTypeRef?, size: CFTypeRef?) -> CGRect? {
        guard let p = position, let s = size,
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point),
              AXValueGetValue(s as! AXValue, .cgSize, &sz) else { return nil }
        guard point.x.isFinite, point.y.isFinite, sz.width.isFinite, sz.height.isFinite else { return nil }
        return CGRect(origin: point, size: sz)
    }

    /// A CFRange out of an AX value (AXSelectedTextRange, AXVisibleCharacterRange).
    static func range(_ v: CFTypeRef?) -> CFRange? {
        guard let v = v, CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetType(v as! AXValue) == .cfRange else { return nil }
        var r = CFRange(location: 0, length: 0)
        return AXValueGetValue(v as! AXValue, .cfRange, &r) ? r : nil
    }

    /// A parameterized attribute (AXStringForRange, AXBoundsForRange, …), nil on any error.
    static func parameterized(_ e: AXUIElement, _ name: String, _ parameter: CFTypeRef,
                              timeout: Float = actionTimeout) -> CFTypeRef? {
        arm(e, timeout)
        var v: CFTypeRef?
        return AXUIElementCopyParameterizedAttributeValue(e, name as CFString, parameter, &v) == .success ? v : nil
    }

    static func isSettable(_ e: AXUIElement, _ name: String) -> Bool {
        arm(e)
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(e, name as CFString, &settable) == .success && settable.boolValue
    }

    @discardableResult
    static func set(_ e: AXUIElement, _ name: String, _ value: CFTypeRef) -> AXError {
        arm(e)
        return AXUIElementSetAttributeValue(e, name as CFString, value)
    }

    // MARK: Actions

    static func actions(_ e: AXUIElement) -> [String] {
        arm(e)
        var names: CFArray?
        guard AXUIElementCopyActionNames(e, &names) == .success, let arr = names as? [String] else { return [] }
        return arr
    }

    @discardableResult
    static func perform(_ e: AXUIElement, _ action: String) -> AXError {
        arm(e)
        return AXUIElementPerformAction(e, action as CFString)
    }

    /// Hit test on an APPLICATION element: the app itself answers, so this works even
    /// when other windows cover the point (no raising needed).
    static func element(atGlobal p: CGPoint, inApp app: AXUIElement) -> AXUIElement? {
        arm(app)
        var out: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(p.x), Float(p.y), &out) == .success else { return nil }
        if let o = out { arm(o) }
        return out
    }

    /// Hit test on the system-wide element: the top-most element at the point, whichever
    /// app owns it (what a real click there would hit).
    static func element(atGlobal p: CGPoint) -> AXUIElement? {
        let sys = AXUIElementCreateSystemWide()
        arm(sys)
        var out: AXUIElement?
        guard AXUIElementCopyElementAtPosition(sys, Float(p.x), Float(p.y), &out) == .success else { return nil }
        if let o = out { arm(o) }
        return out
    }

    // MARK: Batched reads (one IPC for many attributes)

    struct BatchResult {
        /// nil when the whole call failed; otherwise one slot per requested name
        /// (a slot is nil when that attribute is missing or errored).
        let values: [CFTypeRef?]?
        let error: AXError
    }

    static func batch(_ e: AXUIElement, _ names: [String], timeout: Float = actionTimeout) -> BatchResult {
        arm(e, timeout)
        var out: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(e, names as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &out)
        guard err == .success, let arr = out as? [AnyObject], arr.count == names.count else {
            return BatchResult(values: nil, error: err == .success ? .failure : err)
        }
        let vals: [CFTypeRef?] = arr.map { v in
            if v is NSNull { return nil }
            // A missing attribute comes back as an AXValue that wraps an AXError.
            if CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetType(v as! AXValue) == .axError { return nil }
            return v
        }
        return BatchResult(values: vals, error: .success)
    }

    // MARK: Value conversion

    static func stringValue(_ v: CFTypeRef?) -> String? {
        guard let v = v else { return nil }
        if let s = v as? String { return s }
        if let a = v as? NSAttributedString { return a.string }
        if let n = v as? NSNumber { return n.stringValue }
        if let u = v as? URL { return u.absoluteString }
        return nil
    }
}

/// AXUIElement wrapper usable as a Set/Dictionary key (CFEqual + CFHash).
struct AXKey: Hashable {
    let element: AXUIElement
    init(_ e: AXUIElement) { element = e }
    func hash(into h: inout Hasher) { h.combine(CFHash(element)) }
    static func == (a: AXKey, b: AXKey) -> Bool { CFEqual(a.element, b.element) }
}

/// Role vocabulary: AX role names, the short names the planner sees, and which
/// roles count as controls or text.
enum AXRoles {
    static let textInputRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXSecureTextField", "AXDateField", "AXTimeField",
    ]

    /// Roles listed as actionable controls.
    static let controlRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXMenuItem", "AXMenuBarItem",
        "AXLink", "AXDisclosureTriangle", "AXComboBox", "AXTextField", "AXTextArea", "AXSearchField",
        "AXSecureTextField", "AXSlider", "AXIncrementor", "AXColorWell", "AXRow", "AXDateField", "AXTimeField",
        "AXTab", "AXToggle", "AXSwitch", "AXDockItem",
    ]

    /// Roles that press like a button (AXPress expected).
    static let pressRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXMenuButton", "AXPopUpButton", "AXLink",
        "AXDisclosureTriangle", "AXMenuBarItem", "AXTab", "AXToggle", "AXSwitch", "AXDockItem",
    ]

    static func isSecure(role: String, subrole: String) -> Bool {
        return role == "AXSecureTextField" || subrole == "AXSecureTextField"
    }

    static func isTextInput(role: String, subrole: String) -> Bool {
        return textInputRoles.contains(role) || subrole == "AXSearchField"
    }

    /// Short role for prompts: "button", "textfield", "searchfield", ...
    static func short(role: String, subrole: String) -> String {
        if isSecure(role: role, subrole: subrole) { return "securefield" }
        if subrole == "AXSearchField" { return "searchfield" }
        if subrole == "AXTabButton" { return "tab" }
        if subrole == "AXSwitch" || role == "AXSwitch" || role == "AXToggle" { return "switch" }
        switch role {
        case "AXButton": return "button"
        case "AXCheckBox": return "checkbox"
        case "AXRadioButton": return "radio"
        case "AXPopUpButton": return "popup"
        case "AXMenuButton": return "menubutton"
        case "AXMenuItem": return "menuitem"
        case "AXMenuBarItem": return "menubaritem"
        case "AXLink": return "link"
        case "AXDisclosureTriangle": return "disclosure"
        case "AXComboBox": return "combobox"
        case "AXTextField": return "textfield"
        case "AXTextArea": return "textarea"
        case "AXSearchField": return "searchfield"
        case "AXSlider": return "slider"
        case "AXIncrementor": return "stepper"
        case "AXColorWell": return "colorwell"
        case "AXRow": return "row"
        case "AXCell": return "cell"
        case "AXDateField", "AXTimeField": return "datefield"
        case "AXTab": return "tab"
        case "AXDockItem": return "dockitem"
        case "AXStaticText": return "text"
        case "AXHeading": return "heading"
        case "AXImage": return "image"
        default:
            var r = role
            if r.hasPrefix("AX") { r.removeFirst(2) }
            return r.lowercased()
        }
    }

    /// The open container a node starts: "menu", "sheet", "dialog", "popover".
    static func layer(role: String, subrole: String) -> String? {
        switch role {
        case "AXMenu": return "menu"
        case "AXSheet": return "sheet"
        case "AXPopover": return "popover"
        case "AXWindow" where subrole == "AXDialog" || subrole == "AXSystemDialog": return "dialog"
        default: return nil
        }
    }
}
