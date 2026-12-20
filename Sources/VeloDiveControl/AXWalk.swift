// The accessibility tree walk behind ScreenReading.snapshot.
//
// One batched IPC per element (AXUIElementCopyMultipleAttributeValues: 3-6x faster
// than one call per attribute, measured in docs/study/seeing.json), breadth first so a
// time cut drops the deepest nodes rather than whole sibling panes, a per-element
// messaging timeout, a node cap and a hard deadline. Password fields are listed but
// their values are dropped on read and nothing under them is walked.

import ApplicationServices
import CoreGraphics
import Foundation
import VeloDiveShared

/// Everything we need from one element, read in a single IPC.
struct AXNodeRead {
    let element: AXUIElement
    let role: String
    let subrole: String
    let title: String
    let desc: String
    let placeholder: String
    let help: String
    let identifier: String
    let valueObject: CFTypeRef?      // nil for secure fields (dropped on read)
    let frame: CGRect?
    let enabled: Bool
    let focused: Bool
    let children: [AXUIElement]

    static let names: [String] = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
        "AXPlaceholderValue", kAXHelpAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute,
        kAXFocusedAttribute, kAXChildrenAttribute, kAXIdentifierAttribute,
    ]

    static func read(_ e: AXUIElement, timeout: Float = AX.readTimeout) -> (AXNodeRead?, AXError) {
        let r = AX.batch(e, names, timeout: timeout)
        guard let v = r.values else { return (nil, r.error) }
        let role = AX.stringValue(v[0]) ?? ""
        let subrole = AX.stringValue(v[1]) ?? ""
        let secure = AXRoles.isSecure(role: role, subrole: subrole)
        let node = AXNodeRead(
            element: e, role: role, subrole: subrole,
            title: AX.stringValue(v[2]) ?? "", desc: AX.stringValue(v[3]) ?? "",
            placeholder: AX.stringValue(v[5]) ?? "", help: AX.stringValue(v[6]) ?? "",
            identifier: AX.stringValue(v[12]) ?? "",
            valueObject: secure ? nil : v[4],          // never keep a password field's value
            frame: AX.frame(position: v[7], size: v[8]),
            enabled: (v[9] as? Bool) ?? true, focused: (v[10] as? Bool) ?? false,
            children: AX.asElements(v[11]))
        return (node, .success)
    }

    var isSecure: Bool { AXRoles.isSecure(role: role, subrole: subrole) }
}

/// One element found by the walk, before numbering.
struct AXCandidate {
    enum Kind { case control, text, heading, menuBar }
    var element: AXUIElement
    var role: String          // short role
    var rawRole: String
    var title: String
    var fallbackTitle: String // used only when nothing better turns up (help text, window-button names)
    var value: String?
    var frame: CGRect         // the visible part (clipped to scroll areas, the window and the screens)
    var enabled: Bool
    var focused: Bool
    var isSecure: Bool
    var context: String?
    var kind: Kind
    var transient: Bool       // inside an open menu, sheet, dialog or popover
    var rootOrder: Int
    var seq: Int
}

final class AXWalk {
    private(set) var candidates: [AXCandidate] = []
    private(set) var nodesRead = 0
    private(set) var cutShort = false       // budget, node cap or hung app stopped the walk
    private(set) var appHung = false

    private let deadline: Double            // nowMillis()
    private let maxNodes: Int
    private let desktop: CGRect
    private var visited = Set<AXKey>()
    private var failures = 0
    private var seq = 0

    private static let clipRoles: Set<String> = ["AXScrollArea", "AXWindow", "AXSheet", "AXPopover", "AXMenu", "AXWebArea"]
    private static let bigContainers: Set<String> = ["AXTable", "AXOutline", "AXList", "AXGrid", "AXBrowser"]
    private static let maxChildrenRead = 60

    init(deadline: Double, maxNodes: Int, desktop: CGRect) {
        self.deadline = deadline
        self.maxNodes = maxNodes
        self.desktop = desktop
    }

    var outOfTime: Bool { nowMillis() >= deadline }

    /// Marks an element as seen so later walks skip it (e.g. a sheet already walked).
    func markVisited(_ e: AXUIElement) { visited.insert(AXKey(e)) }
    func wasVisited(_ e: AXUIElement) -> Bool { visited.contains(AXKey(e)) }

    func add(_ c: AXCandidate) {
        var c = c
        c.seq = seq
        seq += 1
        candidates.append(c)
    }

    private struct Entry {
        let element: AXUIElement
        let layer: String?
        let transient: Bool
        let clip: CGRect?
        let labelOwner: Int?      // candidate whose empty title the first text below fills
        let insideControl: Bool   // texts under a control are not listed on their own
        let inToolbar: Bool
    }

    /// Breadth-first walk of one root (a window, sheet, dialog, popover or menu).
    func walk(root: AXUIElement, layer: String?, clip: CGRect?, rootOrder: Int) {
        guard !appHung else { return }
        visited.insert(AXKey(root))
        var queue: [Entry] = [Entry(element: root, layer: layer, transient: layer != nil, clip: clip,
                                    labelOwner: nil, insideControl: false, inToolbar: false)]
        var head = 0
        while head < queue.count {
            if outOfTime || nodesRead >= maxNodes { cutShort = true; return }
            let entry = queue[head]
            head += 1
            let (read, err) = AXNodeRead.read(entry.element)
            nodesRead += 1
            guard let n = read else {
                // Two timeouts in a row: the app is not answering. Stop, do not wait more.
                if err == .cannotComplete {
                    failures += 1
                    if failures >= 2 { appHung = true; cutShort = true; return }
                }
                continue
            }
            failures = 0
            let ownLayer = AXRoles.layer(role: n.role, subrole: n.subrole)
            let curLayer = ownLayer ?? entry.layer
            let transient = entry.transient || ownLayer != nil
            let inToolbar = entry.inToolbar || n.role == "AXToolbar"

            // Prune: closed menus (no frame) and anything scrolled out of view.
            let f = n.frame
            let hasArea = f.map { $0.width >= 1 && $0.height >= 1 } ?? false
            if n.role == "AXMenu" && !hasArea { continue }
            if hasArea, let c = entry.clip, !f!.intersects(c) { continue }
            var childClip = entry.clip
            if hasArea, AXWalk.clipRoles.contains(n.role) {
                childClip = childClip.map { $0.intersection(f!) } ?? f!
            }
            // The visible part: a long text area or a half-scrolled row lists (and is
            // clicked) where it can be seen, not at a centre that is off screen.
            var vis = f ?? .null
            if hasArea, let c = entry.clip { vis = vis.intersection(c) }
            if !vis.isNull { vis = vis.intersection(desktop) }
            let listable = hasArea && !vis.isNull && vis.width >= 2 && vis.height >= 2
            let context = curLayer ?? (inToolbar ? "toolbar" : nil)

            var childOwner = entry.labelOwner
            var childInside = entry.insideControl
            let isControl = AXRoles.controlRoles.contains(n.role) || n.subrole == "AXSearchField" || n.subrole == "AXTabButton"

            if isControl {
                if listable {
                    let title = AXWalk.primaryTitle(n)
                    add(AXCandidate(element: n.element, role: AXRoles.short(role: n.role, subrole: n.subrole), rawRole: n.role,
                                    title: title, fallbackTitle: AXWalk.fallbackTitle(n),
                                    value: AXWalk.valueText(n), frame: vis, enabled: n.enabled,
                                    focused: n.focused, isSecure: n.isSecure, context: context, kind: .control,
                                    transient: transient, rootOrder: rootOrder, seq: 0))
                    childOwner = title.isEmpty ? candidates.count - 1 : nil
                } else {
                    childOwner = nil
                }
                childInside = true
            } else if n.role == "AXStaticText" {
                let text = AXWalk.clean(AX.stringValue(n.valueObject) ?? n.title, max: 80)
                if !text.isEmpty {
                    if let o = entry.labelOwner, candidates[o].title.isEmpty {
                        candidates[o].title = text
                    } else if !entry.insideControl, listable {
                        add(AXCandidate(element: n.element, role: "text", rawRole: n.role, title: text, fallbackTitle: "",
                                        value: nil, frame: vis, enabled: true, focused: false, isSecure: false, context: context,
                                        kind: .text, transient: transient, rootOrder: rootOrder, seq: 0))
                    }
                }
                continue    // static text has nothing useful below it
            } else if n.role == "AXHeading" {
                let title = AXWalk.primaryTitle(n)
                if listable && !entry.insideControl {
                    add(AXCandidate(element: n.element, role: "heading", rawRole: n.role, title: title, fallbackTitle: "",
                                    value: nil, frame: vis, enabled: true, focused: false, isSecure: false, context: context,
                                    kind: .heading, transient: transient, rootOrder: rootOrder, seq: 0))
                    childOwner = title.isEmpty ? candidates.count - 1 : nil
                }
                childInside = true
            } else if n.role == "AXImage" {
                let d = AXWalk.clean(n.desc.isEmpty ? n.title : n.desc, max: 80)
                if !d.isEmpty, let o = entry.labelOwner, candidates[o].title.isEmpty { candidates[o].title = d }
                continue
            }

            // Never walk under a password field or inside text inputs.
            if n.isSecure || AXRoles.isTextInput(role: n.role, subrole: n.subrole) { continue }

            var kids = n.children
            if AXWalk.bigContainers.contains(n.role), kids.count > AXWalk.maxChildrenRead {
                // Long lists: only what is on screen (one extra IPC instead of thousands).
                var visible = AX.elements(n.element, kAXVisibleRowsAttribute, timeout: AX.readTimeout)
                if visible.isEmpty { visible = AX.elements(n.element, kAXVisibleChildrenAttribute, timeout: AX.readTimeout) }
                kids = visible.isEmpty ? Array(kids.prefix(AXWalk.maxChildrenRead)) : visible
                cutShort = cutShort || visible.isEmpty
            }
            if queue.count - head > maxNodes { cutShort = true; continue }
            for c in kids where visited.insert(AXKey(c)).inserted {
                queue.append(Entry(element: c, layer: curLayer, transient: transient, clip: childClip,
                                   labelOwner: childOwner, insideControl: childInside, inToolbar: inToolbar))
            }
        }
    }

    // MARK: Labels and values

    /// The element's own label: title, description, placeholder. When empty, the first
    /// text inside it (a row's cell text, a web button's text) is used instead.
    static func primaryTitle(_ n: AXNodeRead) -> String {
        for s in [n.title, n.desc, n.placeholder] {
            let c = clean(s, max: 80)
            if !c.isEmpty { return c }
        }
        return ""
    }

    /// Last-resort label: window-button names, help text, a readable identifier.
    static func fallbackTitle(_ n: AXNodeRead) -> String {
        switch n.subrole {
        case "AXCloseButton": return "Close window"
        case "AXMinimizeButton": return "Minimize window"
        case "AXFullScreenButton": return "Full screen"
        case "AXZoomButton": return "Zoom window"
        default: break
        }
        let h = clean(n.help, max: 60)
        if !h.isEmpty { return h }
        let id = n.identifier
        if !id.isEmpty, !id.hasPrefix("_NS:"), id.count <= 40, id.rangeOfCharacter(from: .letters) != nil,
           !id.contains("-") || id.count < 20 {
            return id
        }
        return ""
    }

    /// Current value in plain words; nil for password fields and roles where it is noise.
    static func valueText(_ n: AXNodeRead) -> String? {
        guard !n.isSecure, let v = n.valueObject else { return nil }
        switch n.role {
        case "AXCheckBox", "AXRadioButton", "AXSwitch", "AXToggle", "AXDisclosureTriangle":
            guard let num = v as? NSNumber else { return nil }
            switch num.intValue { case 0: return "off"; case 1: return "on"; default: return "mixed" }
        case "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox":
            guard let s = AX.stringValue(v) else { return nil }
            // A long text: the part that ends at the caret, where typed text goes (one more read).
            let c = (s as NSString).length > 80 ? inputText(s, caret: caretEnd(n.element)) : clean(s, max: 80)
            return c.isEmpty ? nil : c
        case "AXPopUpButton", "AXDateField", "AXTimeField":
            guard let s = AX.stringValue(v) else { return nil }
            let c = clean(s, max: 80)
            return c.isEmpty ? nil : c
        case "AXSlider", "AXIncrementor":
            if let num = v as? NSNumber { return num.stringValue }
            return AX.stringValue(v).map { clean($0, max: 20) }
        default:
            return nil
        }
    }

    /// Where the caret is in a text input (the end of its selection); nil when it can't say.
    static func caretEnd(_ e: AXUIElement) -> Int? {
        guard let r = AX.range(AX.attr(e, kAXSelectedTextRangeAttribute, timeout: AX.readTimeout)),
              r.location >= 0, r.length >= 0 else { return nil }
        return r.location + r.length
    }

    /// A long text input's value as listed (80 characters at most, one line): the part that
    /// ends at the caret, "…" where text was cut, so text just typed at the end of a long
    /// field shows (the agent checks typed text against this). A caret in the first 79
    /// characters: the beginning, as before. No caret known: the end. Only a slice around the
    /// caret is cleaned, so a long document is never split into words whole.
    static func inputText(_ raw: String, caret: Int?) -> String {
        let ns = raw as NSString
        let total = ns.length
        if total <= 400 {
            let whole = clean(raw, max: Int.max)
            if whole.count <= 80 { return whole }
        }
        var c = min(max(caret ?? total, 0), total)
        if c > 0, c < total {
            // Never inside a character (an emoji is several UTF-16 units).
            let seq = ns.rangeOfComposedCharacterSequence(at: c)
            if seq.location < c { c = NSMaxRange(seq) }
        }
        let from = c > 400 ? ns.rangeOfComposedCharacterSequence(at: c - 400).location : 0
        let before = clean(ns.substring(with: NSRange(location: from, length: c - from)), max: Int.max)
        if from == 0, before.count <= 79 {
            let head = clean(ns.substring(with: ns.rangeOfComposedCharacterSequences(for: NSRange(location: 0, length: min(total, 400)))),
                             max: 80)
            return head.hasSuffix("…") ? head : String(head.prefix(79)) + "…"
        }
        let rest = c < total ? ns.substring(with: ns.rangeOfComposedCharacterSequences(for: NSRange(location: c, length: min(64, total - c)))) : ""
        let more = rest.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted) != nil
        return "…" + String(before.suffix(more ? 78 : 79)) + (more ? "…" : "")
    }

    /// One line, trimmed, at most `max` characters.
    static func clean(_ s: String, max: Int) -> String {
        var t = s
        if t.rangeOfCharacter(from: .newlines) != nil || t.contains("\t") {
            t = t.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        }
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.count > max { t = String(t.prefix(max - 1)) + "…" }
        return t
    }

    // MARK: Ordering and numbering

    /// Fills empty labels from the fallback, merges nested duplicates (a row inside a row
    /// with the same frame) and drops controls nobody could name (except text inputs,
    /// which are useful unnamed: a document's text area has no title).
    static func tidy(_ found: [AXCandidate]) -> [AXCandidate] {
        var out: [AXCandidate] = []
        var byKey: [String: Int] = [:]
        for var c in found.sorted(by: { $0.seq < $1.seq }) {
            if c.title.isEmpty { c.title = c.fallbackTitle }
            if c.kind == .control {
                let f = c.frame
                let key = "\(c.role)|\(Int(f.minX.rounded()))|\(Int(f.minY.rounded()))|\(Int(f.width.rounded()))|\(Int(f.height.rounded()))"
                if let i = byKey[key] {
                    if out[i].title.isEmpty || out[i].title == out[i].fallbackTitle, !c.title.isEmpty { out[i].title = c.title }
                    continue
                }
                if c.title.isEmpty && !AXRoles.isTextInput(role: c.rawRole, subrole: c.role == "searchfield" ? "AXSearchField" : "") {
                    continue
                }
                byKey[key] = out.count
            }
            out.append(c)
        }
        return out
    }

    /// Orders candidates the way the planner reads them and caps them:
    /// open menus/sheets/dialogs/popovers first, then the window's controls in
    /// reading order (enabled before disabled), then short texts/headings for
    /// context, then the app's menu bar items. Returns the kept candidates and
    /// whether any were dropped.
    static func order(_ found: [AXCandidate], menuBar: [AXCandidate], maxTotal: Int = 150,
                      maxTexts: Int = 30, maxMenuBar: Int = 12, maxLayerTexts: Int = 12) -> ([AXCandidate], Bool) {
        let all = tidy(found)
        func reading(_ a: AXCandidate, _ b: AXCandidate) -> Bool {
            let ra = Int((a.frame.midY / 10).rounded()), rb = Int((b.frame.midY / 10).rounded())
            if ra != rb { return ra < rb }
            if a.frame.minX != b.frame.minX { return a.frame.minX < b.frame.minX }
            return a.seq < b.seq
        }
        let layerControls = all.filter { $0.transient && $0.kind == .control }
        let layerTexts = Array(all.filter { $0.transient && $0.kind != .control }.sorted(by: reading).prefix(maxLayerTexts))
        let layer = (layerControls + layerTexts).sorted { a, b in
            a.rootOrder != b.rootOrder ? a.rootOrder < b.rootOrder : reading(a, b)
        }
        let windowControls = all.filter { !$0.transient && $0.kind == .control }
        let enabled = windowControls.filter { $0.enabled }.sorted(by: reading)
        let disabled = windowControls.filter { !$0.enabled }.sorted(by: reading)
        // Context texts: headings first when picking, then shown in reading order.
        let texts = all.filter { !$0.transient && ($0.kind == .text || $0.kind == .heading) && !$0.title.isEmpty }
        let pickedTexts = Array((texts.filter { $0.kind == .heading }.sorted(by: reading)
                                 + texts.filter { $0.kind == .text }.sorted(by: reading)).prefix(maxTexts)).sorted(by: reading)
        let menus = Array(menuBar.prefix(maxMenuBar))

        let reserve = pickedTexts.count + menus.count
        let controlCap = max(maxTotal - reserve, maxTotal / 2)
        var out = Array((layer + enabled + disabled).prefix(controlCap))
        out += pickedTexts
        out += menus
        if out.count > maxTotal { out = Array(out.prefix(maxTotal)) }
        let total = all.filter { !(($0.kind == .text || $0.kind == .heading) && $0.title.isEmpty) }.count + menuBar.count
        return (out, out.count < total)
    }
}
