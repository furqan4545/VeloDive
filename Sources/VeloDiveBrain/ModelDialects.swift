// Each screen model in its own trained format (ModelDialect): the prompt it was trained on, how
// its coordinates map onto the picture, and a streaming reader that turns its reply into
// VeloDive actions (as PlannerCommands plus the same action written as a VeloDive command line, for
// history, logs and password redaction).
//
//  GUI-Owl 1.5 (Qwen3-VL): Mobile-Agent-v3.5 computer_use/utils.py SYSTEM_PROMPT + build_messages,
//    "<tool_call>{"name": "computer_use", "arguments": {...}}</tool_call>", "The screen's resolution
//    is 1000x1000" (run_gui_owl_1_5_for_pc.py rescale_coordinates: x / 1000 * width), pictures
//    smart-resized to multiples of 32 (patch 16 × merge 2).
//  UI-TARS (Qwen2/2.5-VL): "Thought: … / Action: click(start_box='(x,y)')". UI-TARS-1.5 writes
//    absolute pixels on smart_resize(picture, factor 28, 100·28², 16384·28²) (README_coordinates.md,
//    action_parser.py model_type "qwen25vl"); UI-TARS v1 (2B/7B SFT/DPO) writes 0-1000 (README_v1).
//
// VeloDive's grid is 0-1000 across the picture too, so every point becomes .click(.grid(x, y)) and
// the turn maps it to global points through the turn's Screenshot (AgentTurn.validate).

import Foundation
import CoreGraphics
import ImageIO
import VeloDiveShared

// MARK: - Profiles

/// How a model's points map onto the picture it was shown.
enum CoordinateSpace: Equatable {
    case grid1000          // 0...1000 across the picture's width and height
    case resizedPixels     // absolute pixels on the smart-resized picture
}

/// Everything that differs per model family.
struct DialectProfile: Equatable {
    var dialect: ModelDialect
    var coordinates: CoordinateSpace
    /// The picture is resized to multiples of this before it is sent (so the server's own
    /// smart resize changes nothing and absolute points mean what they say). nil = as taken.
    var imageFactor: Int?
    var minPixels: Int
    var maxPixels: Int
    /// UI-TARS-1.5's prompt (finished(content=)), else UI-TARS v1's (finished(), call_user()).
    var uiTarsV15: Bool

    static let veloDiveLines = DialectProfile(dialect: .veloDiveLines, coordinates: .grid1000, imageFactor: nil,
                                           minPixels: 0, maxPixels: Int.max, uiTarsV15: false)
    /// Qwen3-VL: patch 16 × merge 2 = 32; MIN_PIXELS 3136 and MAX_PIXELS 10035200 as in utils.py.
    static let guiOwl = DialectProfile(dialect: .guiOwl, coordinates: .grid1000, imageFactor: 32,
                                       minPixels: 3136, maxPixels: 10_035_200, uiTarsV15: false)
    /// Qwen2.5-VL: IMAGE_FACTOR 28, MIN_PIXELS 100·28·28, MAX_PIXELS 16384·28·28.
    static let uiTars15 = DialectProfile(dialect: .uiTars, coordinates: .resizedPixels, imageFactor: 28,
                                         minPixels: 78_400, maxPixels: 12_845_056, uiTarsV15: true)
    static let uiTarsV1 = DialectProfile(dialect: .uiTars, coordinates: .grid1000, imageFactor: 28,
                                         minPixels: 78_400, maxPixels: 12_845_056, uiTarsV15: false)

    /// By name: GUI-Owl and UI-TARS models in their own format, everything else VeloDive lines.
    static func forModel(_ name: String) -> DialectProfile {
        let n = name.lowercased()
        if n.contains("gui-owl") || n.contains("guiowl") || n.contains("gui_owl") { return .guiOwl }
        if n.contains("ui-tars") || n.contains("uitars") || n.contains("ui_tars") {
            return n.contains("1.5") || n.contains("1_5") ? .uiTars15 : .uiTarsV1
        }
        return .veloDiveLines
    }
}

// MARK: - smart_resize (Qwen-VL)

enum SmartResize {
    /// Port of smart_resize (Mobile-Agent-v3.5 utils.py / UI-TARS README_coordinates.md): both
    /// sides divisible by `factor`, pixels within [minPixels, maxPixels], aspect kept. Python's
    /// round() rounds halves to even, so this does too.
    static func size(height: Int, width: Int, factor: Int, minPixels: Int, maxPixels: Int,
                     maxLongSide: Int = 8192) -> (height: Int, width: Int) {
        guard height >= 2, width >= 2, factor > 0 else { return (height, width) }
        var h = Double(height), w = Double(width)
        if max(h, w) > Double(maxLongSide) {
            let beta = max(h, w) / Double(maxLongSide)
            h = (h / beta).rounded(.towardZero)
            w = (w / beta).rounded(.towardZero)
        }
        let f = Double(factor)
        var hBar = max(f, (h / f).rounded(.toNearestOrEven) * f)
        var wBar = max(f, (w / f).rounded(.toNearestOrEven) * f)
        if hBar * wBar > Double(maxPixels) {
            let beta = ((h * w) / Double(maxPixels)).squareRoot()
            hBar = max(f, (h / beta / f).rounded(.down) * f)
            wBar = max(f, (w / beta / f).rounded(.down) * f)
        } else if hBar * wBar < Double(minPixels) {
            let beta = (Double(minPixels) / (h * w)).squareRoot()
            hBar = (h * beta / f).rounded(.up) * f
            wBar = (w * beta / f).rounded(.up) * f
        }
        return (Int(hBar), Int(wBar))
    }
}

/// The picture as the model gets it: re-encoded at the smart-resized size when that differs.
/// `width`/`height` are always the size the model sees (absolute points are on it).
struct ModelPicture {
    var jpeg: Data
    var width: Int
    var height: Int
    var resized: Bool
}

enum ModelDialects {
    /// Resizes the turn's picture to the profile's smart-resize size (~5-10 ms for 1024 px; call
    /// it off the main thread). On a decode/encode failure the original goes, and the server's
    /// own smart resize (same rule) gives the model the same size.
    static func picture(_ shot: Screenshot, _ p: DialectProfile) -> ModelPicture {
        guard let f = p.imageFactor else {
            return ModelPicture(jpeg: shot.jpeg, width: shot.pixelWidth, height: shot.pixelHeight, resized: false)
        }
        let target = SmartResize.size(height: shot.pixelHeight, width: shot.pixelWidth, factor: f,
                                      minPixels: p.minPixels, maxPixels: p.maxPixels)
        let asIs = ModelPicture(jpeg: shot.jpeg, width: target.width, height: target.height, resized: false)
        if target.width == shot.pixelWidth && target.height == shot.pixelHeight { return asIs }
        guard let src = CGImageSourceCreateWithData(shot.jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil),
              let ctx = CGContext(data: nil, width: target.width, height: target.height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return asIs }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: target.width, height: target.height))
        let out = NSMutableData()
        guard let scaled = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithData(out as CFMutableData, "public.jpeg" as CFString, 1, nil) else { return asIs }
        CGImageDestinationAddImage(dest, scaled, [kCGImageDestinationLossyCompressionQuality as String: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return asIs }
        return ModelPicture(jpeg: out as Data, width: target.width, height: target.height, resized: true)
    }

    /// Everything the dialect prompts need for one turn.
    struct TurnText {
        var request: String
        var snapshot: ScreenSnapshot?
        var screenshot: Screenshot?
        /// VeloDive's history lines ("click 583 42 -> ok"), oldest first.
        var history: [String]
        /// The model's own words for a history line's action ("Click the Downloads folder").
        var notes: [String: String]
        var feedback: [String]
        /// GUI-Owl: also list the accessibility elements with their centres on the 1000×1000
        /// screen (extra context; off by default, see GUIOwlPrompt.listsElements).
        var elements: Bool = false
        /// The picture is the whole display (menu bar, Dock, every app), not one window.
        var wholeScreen: Bool = false
        /// Exact names from accessibility and the window list for a plain-answer list question
        /// (SystemNames: Dock items, menu bar icons, open windows, running apps), or nil.
        var systemNames: String? = nil
        /// Plan-then-act: `request` is the current plan step; this is the whole task it belongs to.
        var task: String? = nil
        /// "step 2 of 4; done: Open the Trash" (context for the step).
        var planLine: String? = nil

        /// A question about the whole screen ("what apps are in my dock?"): asked as a plain
        /// question with the picture, answered in plain text (PlainAnswerReader). On whole-screen
        /// pictures GUI-Owl clicks instead of using action=answer, even when told to (8 of 8 in
        /// the Brain's test; live, "what apps are in my dock?" clicked the Dock 3 times and opened
        /// TV). "where is …" keeps the trained format: its point is right (whereAnswer).
        var plainAnswer: Bool {
            guard wholeScreen, PlannerPrompt.asksAboutScreen(request) else { return false }
            let w = PlannerPrompt.words(request)
            return !(w.first == "where" || (w.count > 2 && w[0] == "show" && w[1] == "me" && w[2] == "where"))
        }
    }

    /// The plain question for a whole-screen question turn (no tool format, no system prompt).
    static func plainAnswerPrompt(_ t: TurnText) -> String {
        guard let names = t.systemNames, !names.isEmpty else {
            return macScreenLayout + "\n\nAnswer from the screenshot, in a few short sentences of plain text (no coordinates, "
                + "no tool calls): " + PlannerPrompt.oneLine(t.request)
        }
        // "what apps are in my dock?": read from the picture alone GUI-Owl named 11 of 37 Dock items
        // ("… and other applications"). The exact names make the list complete and spelled right.
        return macScreenLayout + "\n\nExact names read from macOS just now (complete lists, in order):\n" + names
            + "\n\nAnswer in plain text (no coordinates, no tool calls). For a question about what is in the Dock, the menu bar, "
            + "the open windows or the running apps, name every item from the lists above with its exact name, in one "
            + "sentence per list: " + PlannerPrompt.oneLine(t.request)
    }

    /// Where things are on a Mac's whole screen. Measured with GUI-Owl-1.5-4B on a real capture of
    /// this Mac's screen, "click the clock in the menu bar": a shorter layout sentence ("… status
    /// icons, Control Center and the clock at its right") clicked a Dock icon at the bottom 4 of 4
    /// times (1024 and 1280 px); this one hit the clock 4 of 4 times.
    static let macScreenLayout = "The screenshot is the whole screen of a Mac. The menu bar is the thin strip along the very top: "
        + "the Apple menu at its left end, then the front app's menus; at its right end the status icons (Wi-Fi, Control Center) "
        + "and, last, the clock: the day, date and time as text in the top-right corner of the screen. "
        + "The Dock with app icons is along the bottom."

    /// "where is the clock?" on the whole screen: GUI-Owl points (a click) instead of answering, even
    /// when told to answer (8 of 8 times). Its point is right, so VeloDive says where that is instead
    /// of clicking it: "It is in the menu bar, at the top right of the screen."
    static func whereAnswer(request: String, point: CGPoint, screen shot: Screenshot) -> String? {
        let w = PlannerPrompt.words(request)
        guard w.first == "where" || (w.count > 2 && w[0] == "show" && w[1] == "me" && w[2] == "where") else { return nil }
        let f = shot.globalFrame
        guard f.width > 0, f.height > 0, f.contains(point) else { return nil }
        let fx = (point.x - f.minX) / f.width, fy = (point.y - f.minY) / f.height
        let side = fx < 0.2 ? "left" : (fx > 0.8 ? "right" : (fx < 0.4 ? "left of centre" : (fx > 0.6 ? "right of centre" : "middle")))
        let menuBar = point.y - f.minY <= 45     // the menu bar is 24-45 pt tall (notch Macs: ~38-45)
        if menuBar {
            let at = side.hasSuffix("centre") ? "at the top of the screen, \(side)" : "at the top \(side) of the screen"
            return "It is in the menu bar, \(at)."
        }
        if fy >= 0.9 { return "It is in the Dock, at the bottom of the screen, \(side == "middle" ? "in the middle" : "on the " + side)." }
        let row = fy < 0.33 ? "top" : (fy > 0.67 ? "bottom" : "middle")
        if row == "middle" && side == "middle" { return "It is in the middle of the screen." }
        return "It is at the \(row)\(side == "middle" ? "" : " " + side) of the screen."
    }

    /// The chat messages for one picture turn in the profile's own format. `prefill`: the start of
    /// GUI-Owl's reply, which the server continues (GUIOwlStep.prefill).
    static func messages(_ p: DialectProfile, _ t: TurnText, picture: ModelPicture, prefill: String? = nil) -> [ChatMessage] {
        if t.plainAnswer && p.dialect != .veloDiveLines {
            return [ChatMessage(role: .user, text: plainAnswerPrompt(t), imagesJPEG: [picture.jpeg])]
        }
        switch p.dialect {
        case .guiOwl:
            var m = [ChatMessage(role: .system, text: GUIOwlPrompt.system),
                     ChatMessage(role: .user, text: GUIOwlPrompt.user(t), imagesJPEG: [picture.jpeg])]
            if let start = prefill, !start.isEmpty { m.append(ChatMessage(role: .assistant, text: start)) }
            return m
        case .uiTars:
            return [ChatMessage(role: .user, text: UITarsPrompt.user(t, v15: p.uiTarsV15), imagesJPEG: [picture.jpeg])]
        case .veloDiveLines:
            return [ChatMessage(role: .system, text: PlannerPrompt.system),
                    ChatMessage(role: .user, text: t.request, imagesJPEG: [picture.jpeg])]
        }
    }

    /// The system prompt a warm-up should cache for this model.
    static func warmUpSystem(forModel name: String) -> String? {
        switch DialectProfile.forModel(name).dialect {
        case .veloDiveLines: return PlannerPrompt.system
        case .guiOwl: return GUIOwlPrompt.system
        case .uiTars: return nil
        }
    }

    /// "Step 1: Click the Downloads folder (click 120 340 -> ok)" lines from VeloDive's history.
    static func steps(_ t: TurnText, limit: Int = 12) -> [String] {
        let recent = Array(t.history.suffix(limit))
        let first = t.history.count - recent.count
        return recent.enumerated().map { i, h in
            let parts = h.components(separatedBy: " -> ")
            let line = parts.first ?? h
            if let note = t.notes[line], !note.isEmpty {
                return "Step \(first + i + 1): \(PlannerPrompt.oneLine(note)) (\(PlannerPrompt.clip(PlannerPrompt.oneLine(h), 140)))"
            }
            return "Step \(first + i + 1): \(PlannerPrompt.clip(PlannerPrompt.oneLine(h), 160))"
        }
    }
}

// MARK: - GUI-Owl 1.5

enum GUIOwlPrompt {
    /// Verbatim from Mobile-Agent-v3.5/computer_use/utils.py (SYSTEM_PROMPT).
    static let system = #"""
    # Tools

    You may call one or more functions to assist with the user query.

    You are provided with function signatures within <tools></tools> XML tags:
    <tools>
    {"type": "function", "function": {"name": "computer_use", "description": "Use a mouse and keyboard to interact with a computer, and take screenshots.\n* This is an interface to a desktop GUI. You do not have access to a terminal or applications menu. You must click on desktop icons to start applications.\n* Some applications may take time to start or process actions, so you may need to wait and take successive screenshots to see the results of your actions. E.g. if you click on Firefox and a window doesn't open, try wait and taking another screenshot.\n* The screen's resolution is 1000x1000.\n* Make sure to click any buttons, links, icons, etc with the cursor tip in the center of the element. Don't click boxes on their edges unless asked.", "parameters": {"properties": {"action": {"description": "The action to perform. The available actions are:\n* `key`: Performs key down presses on the arguments passed in order, then performs key releases in reverse order.\n* `type`: Type a string of text on the keyboard.\n* `mouse_move`: Move the cursor to a specified (x, y) pixel coordinate on the screen.\n* `left_click`: Click the left mouse button at a specified (x, y) pixel coordinate on the screen.\n* `left_click_drag`: Click and drag the cursor to a specified (x, y) pixel coordinate on the screen.\n* `right_click`: Click the right mouse button at a specified (x, y) pixel coordinate on the screen.\n* `middle_click`: Click the middle mouse button at a specified (x, y) pixel coordinate on the screen.\n* `double_click`: Double-click the left mouse button at a specified (x, y) pixel coordinate on the screen.\n* `triple_click`: Triple-click the left mouse button at a specified (x, y) pixel coordinate on the screen.\n* `scroll`: Performs a scroll of the mouse scroll wheel.\n* `hscroll`: Performs a horizontal scroll.\n* `wait`: Wait specified seconds for the change to happen.\n* `terminate`: Terminate the current task and report its completion status.\n* `answer`: Answer a question.\n* `interact`: Resolve the blocking window by interacting with the user.", "enum": ["key", "type", "mouse_move", "left_click", "left_click_drag", "right_click", "middle_click", "double_click", "triple_click", "scroll", "hscroll", "wait", "terminate", "answer", "interact"], "type": "string"}, "keys": {"description": "Required only by `action=key`.", "type": "array"}, "text": {"description": "Required only by `action=type`, `action=answer` and `action=interact`.", "type": "string"}, "coordinate": {"description": "(x, y): The x (pixels from the left edge) and y (pixels from the top edge) coordinates to move the mouse to. Required only by `action=mouse_move` and `action=left_click_drag`.", "type": "array"}, "pixels": {"description": "The amount of scrolling to perform. Positive values scroll up, negative values scroll down. Required only by `action=scroll` and `action=hscroll`.", "type": "number"}, "time": {"description": "The seconds to wait. Required only by `action=wait`.", "type": "number"}, "status": {"description": "The status of the task. Required only by `action=terminate`.", "type": "string", "enum": ["success", "failure"]}}, "required": ["action"], "type": "object"}}}
    </tools>

    For each function call, return a json object with function name and arguments within <tool_call></tool_call> XML tags:
    <tool_call>
    {"name": <function-name>, "arguments": <args-json-object>}
    </tool_call>

    # Response format

    Response format for every step:
    1) Action: a short imperative describing what to do in the UI.
    2) A single <tool_call>...</tool_call> block containing only the JSON: {"name": <function-name>, "arguments": <args-json-object>}.

    Rules:
    - Output exactly in the order: Action, <tool_call>.
    - Be brief: one for Action.
    - Do not output anything else outside those two parts.
    - If finishing, use action=terminate in the tool call.
    """#

    /// The element list as extra context: off. Measured on real Finder and Safari windows (10
    /// named targets): no more targets hit (7 of 10 either way), one extra miss, and +0.5 s to
    /// the first token (~1,000 more prompt tokens).
    static let listsElements = false

    /// build_messages' instruction_prompt, with the Mac facts the model can't see in the
    /// picture and VeloDive's feedback after the previous actions.
    static func user(_ t: ModelDialects.TurnText) -> String {
        var l: [String] = []
        l.append("Please generate the next move according to the UI screenshot, instruction and previous actions.")
        l.append("")
        let app = t.snapshot.map { $0.appName.isEmpty ? "" : PlannerPrompt.oneLine($0.appName) } ?? ""
        let request = PlannerPrompt.oneLine(t.request)
        if PlannerPrompt.asksAboutScreen(t.request) {
            // GUI-Owl acts rather than answers unless the instruction itself asks for `answer`
            // (measured: "If … a question, reply with action=answer" 1 of 5 questions answered,
            // this wording 4 of 5; the fifth needed a page that wasn't on screen).
            // "in a few short sentences": without it, "open instagram and tell me what you see"
            // ran past the token limit inside its answer (500 and 900 tokens alike), losing a turn.
            if t.wholeScreen {
                // No "<app> is the app in front" here: with it, "where is the clock?" clicked that
                // app's Dock icon 2 of 2 times; without it, the clock in the menu bar.
                l.append("Instruction: Use action=answer to tell me, in a few short sentences: \(request) (Read it from the screenshot. "
                         + ModelDialects.macScreenLayout + ")")
            } else {
                l.append("Instruction: Use action=answer to tell me, in a few short sentences: \(request) (Read it from the screenshot"
                         + (app.isEmpty ? "" : " of the \(app) window") + "; this is a Mac.)")
            }
        } else {
            // Live run, "open textedit and write I am Ali": without the last two sentences it typed
            // the text, then pressed cmd+s and filled in the Save sheet until the turn limit.
            let shown = t.wholeScreen
                ? " " + ModelDialects.macScreenLayout + (app.isEmpty ? "" : " \(app) is the app in front.")
                    + " Apps you open come to the front."
                : (app.isEmpty ? "" : " The screenshot is the \(app) window.")
            // Plan-then-act: the instruction is one step of a bigger task (the planner wrote it).
            let part = t.task.map { " This is \(t.planLine ?? "one step") of the task “\(PlannerPrompt.oneLine($0))”: do only this step." } ?? ""
            l.append("Instruction: \(request)\n(This computer is a Mac: keyboard shortcuts use cmd." + shown + part
                     + " Do only what the instruction asks: don't save, send, close or rename anything it doesn't mention."
                     + " As soon as it is done, use action=terminate with status=success.)")
        }
        l.append("")
        l.append("Previous actions:")
        let steps = ModelDialects.steps(t)
        l += steps.isEmpty ? ["None"] : steps
        if !t.feedback.isEmpty {
            l.append("")
            l.append("Notes:")
            l += t.feedback.map { "- " + PlannerPrompt.oneLine($0) }
        }
        if t.elements, let s = t.snapshot, let shot = t.screenshot {
            let listed = s.elements.prefix(60).compactMap { e -> String? in
                guard !e.title.isEmpty, let g = PlannerPrompt.gridPoint(e.center, in: shot) else { return nil }
                return "- \(PlannerPrompt.oneLine(e.role)) \"\(PlannerPrompt.clip(PlannerPrompt.oneLine(e.title), 50))\" (\(g.0), \(g.1))"
            }
            if !listed.isEmpty {
                l.append("")
                l.append("Some elements on the screen (name and centre on the 1000x1000 screen):")
                l += listed
            }
        }
        return l.joined(separator: "\n")
    }
}

/// How long GUI-Owl's replies are, and how to make them shorter. A reply is an "Action: …" line plus
/// one tool call: 49-60 tokens on the recorded whole screen (~11 ms each on an M5 Pro, ~0.65 s of a
/// 1.8 s turn). Measured on that picture (wp-brain-tools/explore.py, 5 targets):
///  - asking for no Action line, in the user message or in the system prompt's format: ignored in
///    the user message (still ~55 tokens); obeyed in the system prompt, but then 2 of 5 targets hit
///    (the Action line is where it finds the target: "… at the top-right corner of the screen");
///  - starting the reply ourselves with the tool call's fixed opening: 16 tokens, 2 of 5 hit;
///  - starting it with the step itself as the Action line plus that opening (prefill): 16-18
///    tokens, 5 of 5 hit (Apple menu, Wi-Fi, clock, Dock Finder, a toolbar button), ~1.3 s a turn.
/// So the prefill is used when the step is known: the request (or its first part) is one UI step
/// ("click the Wi-Fi icon in the menu bar", "press escape", "write I am Ali"), on the run's first
/// model step. Every other turn stops right after the tool call, with a budget that fits one.
enum GUIOwlStep {
    /// The tool call up to the action's name: the model writes only `left_click", "coordinate": [x, y]}}`.
    static let callOpening = "<tool_call>\n{\"name\": \"computer_use\", \"arguments\": {\"action\": \""

    /// Nothing after the first tool call is used: one step per turn (the trained format).
    static let stop = ["</tool_call>"]

    /// The reply's start for a known step: "Action: Click the Wi-Fi icon in the menu bar.\n<tool_call>…".
    static func prefill(_ step: String) -> String {
        var s = PlannerPrompt.oneLine(step).trimmingCharacters(in: .whitespaces)
        if let f = s.first { s = f.uppercased() + s.dropFirst() }
        if !(s.hasSuffix(".") || s.hasSuffix("!") || s.hasSuffix("?")) { s += "." }
        return "Action: " + s + "\n" + callOpening + actionStart(step)
    }

    /// When the step's verb says which action it is, its name and the start of its argument too:
    /// a click then costs ~9 tokens (`872, 22]}}`) instead of ~17. "press", "select" and "choose" can
    /// be a key or a click, and scrolls take other arguments: those stop at the action's name.
    static func actionStart(_ step: String) -> String {
        let w = PlannerPrompt.words(step)
        guard let v = w.first else { return "" }
        if v == "double" && w.count > 1 && (w[1] == "click" || w[1] == "tap") { return "double_click\", \"coordinate\": [" }
        if v == "right" && w.count > 1 && w[1] == "click" { return "right_click\", \"coordinate\": [" }
        if v == "click" || v == "tap" { return "left_click\", \"coordinate\": [" }
        if v == "type" || v == "write" || v == "enter" { return "type\", \"text\": \"" }
        return ""
    }

    /// Output tokens for one GUI-Owl action turn: a click is ~9 tokens after a prefill and ~55 with
    /// its own Action line; text to type adds roughly a token per 3-4 characters.
    static func replyTokens(request: String, step: String?) -> Int {
        if let s = step { return max(40, 24 + s.count / 2) }
        return PlannerPrompt.replyTokens(for: request) > PlannerPrompt.shortReplyTokens ? PlannerPrompt.longReplyTokens : 100
    }

    /// The request's first part when it is one UI step the model can do in one action: it starts
    /// with click/press/tap/select/choose/hit (or double/right click, scroll), or type/write/enter
    /// with a short text ("write I am Ali", not "write a poem about cats"). nil for questions,
    /// goals ("turn on dark mode") and anything else, where the model writes its own Action line.
    static func step(_ request: String) -> String? {
        var s = PlannerPrompt.oneLine(request).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, s.count <= 160, !PlannerPrompt.asksAboutScreen(s) else { return nil }
        var cut = s.endIndex
        for sep in [" and ", " then ", ",", ";", " after that "] {
            if let r = s.range(of: sep, options: .caseInsensitive), r.lowerBound < cut { cut = r.lowerBound }
        }
        s = String(s[..<cut]).trimmingCharacters(in: CharacterSet(charactersIn: " .!"))
        if s.lowercased().hasPrefix("please ") { s = String(s.dropFirst("please ".count)) }
        let w = PlannerPrompt.words(s)
        guard let verb = w.first, s.count >= 3 else { return nil }
        let pointing: Set<String> = ["click", "tap", "press", "select", "choose", "hit", "scroll"]
        if pointing.contains(verb) && w.count >= 2 { return s }
        if (verb == "double" || verb == "right") && w.count >= 3 && (w[1] == "click" || w[1] == "tap") { return s }
        if ["type", "write", "enter"].contains(verb) {
            let rest = Array(w.dropFirst())
            let composing: Set<String> = ["a", "an", "the", "me", "some", "something", "my", "about", "down", "up", "back", "in", "into"]
            guard !rest.isEmpty, rest.count <= 8, !composing.contains(rest[0]) else { return nil }
            return s
        }
        return nil
    }
}

// MARK: - UI-TARS

enum UITarsPrompt {
    /// UI-TARS-1.5's computer-use prompt (COMPUTER_USE, Use English in Thought).
    static let promptV15 = #"""
    You are a GUI agent. You are given a task and your action history, with screenshots. You need to perform the next action to complete the task.

    ## Output Format
    ```
    Thought: ...
    Action: ...
    ```

    ## Action Space
    click(start_box='<|box_start|>(x1,y1)<|box_end|>')
    left_double(start_box='<|box_start|>(x1,y1)<|box_end|>')
    right_single(start_box='<|box_start|>(x1,y1)<|box_end|>')
    drag(start_box='<|box_start|>(x1,y1)<|box_end|>', end_box='<|box_start|>(x3,y3)<|box_end|>')
    hotkey(key='')
    type(content='') #If you want to submit your input, use "\n" at the end of `content`.
    scroll(start_box='<|box_start|>(x1,y1)<|box_end|>', direction='down or up or right or left')
    wait() #Sleep for 5s and take a screenshot to check for any changes.
    finished(content='xxx') # Use escape characters \\', \\", and \\n in content part to ensure we can parse the content in normal python string format.


    ## Note
    - Use English in `Thought` part.
    - Write a small plan and finally summarize your next action (with its target element) in one sentence in `Thought` part.

    ## User Instruction

    """#

    /// UI-TARS v1's computer prompt (README_v1, Use English in Thought).
    static let promptV1 = #"""
    You are a GUI agent. You are given a task and your action history, with screenshots. You need to perform the next action to complete the task.

    ## Output Format
    ```
    Thought: ...
    Action: ...
    ```

    ## Action Space

    click(start_box='<|box_start|>(x1,y1)<|box_end|>')
    left_double(start_box='<|box_start|>(x1,y1)<|box_end|>')
    right_single(start_box='<|box_start|>(x1,y1)<|box_end|>')
    drag(start_box='<|box_start|>(x1,y1)<|box_end|>', end_box='<|box_start|>(x3,y3)<|box_end|>')
    hotkey(key='')
    type(content='') #If you want to submit your input, use "\n" at the end of `content`.
    scroll(start_box='<|box_start|>(x1,y1)<|box_end|>', direction='down or up or right or left')
    wait() #Sleep for 5s and take a screenshot to check for any changes.
    finished()
    call_user() # Submit the task and call the user when the task is unsolvable, or when you need the user's help.


    ## Note
    - Use English in `Thought` part.
    - Summarize your next action (with its target element) in one sentence in `Thought` part.

    ## User Instruction

    """#

    /// The template with the instruction (and, after the first step, what was done so far).
    static func user(_ t: ModelDialects.TurnText, v15: Bool) -> String {
        var s = (v15 ? promptV15 : promptV1) + PlannerPrompt.oneLine(t.request)
            + "\n(This computer is a Mac: keyboard shortcuts use cmd." + (t.wholeScreen ? " " + ModelDialects.macScreenLayout : "")
            + (t.task.map { " This is \(t.planLine ?? "one step") of the task “\(PlannerPrompt.oneLine($0))”: do only this step, then finished()." } ?? "")
            + ")"
        let steps = ModelDialects.steps(t)
        if !steps.isEmpty { s += "\n\n## Action History\n" + steps.joined(separator: "\n") }
        if !t.feedback.isEmpty { s += "\n\n## Notes\n" + t.feedback.map { "- " + PlannerPrompt.oneLine($0) }.joined(separator: "\n") }
        return s
    }
}

// MARK: - Turning a reply into VeloDive actions

/// One step the model asked for, in VeloDive's terms.
struct DialectCommand {
    /// The same action as a VeloDive command line ("click 583 42", "type hello⏎", "key cmd+c"):
    /// history, logs and password redaction read this.
    var line: String
    var command: PlannerCommand
    /// The model's own words for it ("Click the search field in the address bar").
    var note: String?
}

enum DialectEvent {
    case command(DialectCommand)
    case reject(raw: String, why: String)
}

/// What a reply's points and keys need: the profile, the size of the picture the model saw,
/// and the screen as read (an element to scroll, the app for shortcuts).
struct DialectContext {
    /// GUI-Owl's last mouse_move, as a 0-1000 grid point with its time (its left_click_drag names
    /// only where the drag ends). Good for 2 minutes; cleared when a run starts.
    static var lastMove: (gx: Double, gy: Double, at: Double)?
    var profile: DialectProfile
    var pictureWidth: Int
    var pictureHeight: Int
    var snapshot: ScreenSnapshot?
    var screenshot: Screenshot?

    /// A model point as a 0-1000 grid point on the picture (nil when it is off the picture).
    func grid(_ x: Double, _ y: Double) -> (Double, Double)? {
        guard x.isFinite, y.isFinite else { return nil }
        var gx = x, gy = y
        if profile.coordinates == .resizedPixels {
            guard pictureWidth > 0, pictureHeight > 0 else { return nil }
            gx = x / Double(pictureWidth) * 1000
            gy = y / Double(pictureHeight) * 1000
        }
        // A point a hair outside (an edge) is clamped; anything further is a wrong answer.
        guard gx >= -5, gx <= 1005, gy >= -5, gy <= 1005 else { return nil }
        return (min(1000, max(0, gx)), min(1000, max(0, gy)))
    }

    func click(_ x: Double, _ y: Double, _ button: MouseButton, _ count: Int, note: String?, raw: String) -> DialectEvent {
        guard let g = grid(x, y) else {
            return .reject(raw: raw, why: "the point \(CommandParser.fmt(x)),\(CommandParser.fmt(y)) is outside the screenshot")
        }
        let verb = count >= 2 ? "doubleclick" : (button == .right ? "rightclick" : "click")
        let gx = (g.0 * 10).rounded() / 10, gy = (g.1 * 10).rounded() / 10
        return .command(DialectCommand(line: "\(verb) \(CommandParser.fmt(gx)) \(CommandParser.fmt(gy))",
                                       command: .action(.click(.grid(gx, gy), button, count)), note: note))
    }

    /// A stroke from one picture point to another (press, move, let go). `fromGrid`: the start
    /// is already a 0-1000 grid point.
    func drag(_ from: (Double, Double), _ to: (Double, Double), fromGrid: Bool = false, note: String?, raw: String) -> DialectEvent {
        guard let a = fromGrid ? from : grid(from.0, from.1), let b = grid(to.0, to.1) else {
            return .reject(raw: raw, why: "a drag point is outside the screenshot")
        }
        let r = { (v: Double) in (v * 10).rounded() / 10 }
        let f = CommandParser.fmt
        return .command(DialectCommand(line: "drag \(f(r(a.0))) \(f(r(a.1))) \(f(r(b.0))) \(f(r(b.1)))",
                                       command: .action(.drag([.grid(r(a.0), r(a.1)), .grid(r(b.0), r(b.1))], .left)), note: note))
    }

    func type(_ text: String, note: String?, raw: String) -> DialectEvent {
        guard !text.isEmpty else { return .reject(raw: raw, why: "type needs text") }
        let shown = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "⏎")
        return .command(DialectCommand(line: "type \(shown)", command: .action(.type(text)), note: note))
    }

    /// keys: ["ctrl", "c"], "ctrl c", "ctrl+c". On a Mac ctrl+C/V/X/A/Z/F/T/L/N/S mean ⌘ (models
    /// trained on Windows and Linux write ctrl), except in a terminal.
    func key(_ keys: [String], note: String?, raw: String) -> DialectEvent {
        var tokens = keys.flatMap { $0.split(whereSeparator: { $0 == " " || $0 == "+" }).map(String.init) }
            .map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " '\"[]")) }
            .filter { !$0.isEmpty }
        tokens = tokens.map { ["win", "windows", "super", "meta", "command", "cmd"].contains($0) ? "cmd" : $0 }
        if tokens.count == 2, tokens[0] == "ctrl" || tokens[0] == "control",
           ["c", "v", "x", "a", "z", "f", "t", "l", "n", "s"].contains(tokens[1]), !Safety.isTerminal(snapshot) {
            tokens[0] = "cmd"
        }
        guard !tokens.isEmpty, let combo = KeyCombo.parse(tokens.joined(separator: "+")) else {
            return .reject(raw: raw, why: "unknown key \"\(keys.joined(separator: " "))\"")
        }
        return .command(DialectCommand(line: "key \(combo)", command: .action(.key(combo)), note: note))
    }

    func scroll(_ dir: ScrollDirection, _ amount: Int, at point: (Double, Double)?, note: String?) -> DialectEvent {
        var element: Int?
        if let p = point, let g = grid(p.0, p.1), let shot = screenshot, let s = snapshot,
           let gp = shot.globalPoint(gridX: g.0, gridY: g.1), let e = Safety.element(at: gp, in: s) {
            element = e.index
        }
        let a = max(1, min(15, amount))
        return .command(DialectCommand(line: "scroll \(dir.rawValue) \(a)" + (element.map { " #\($0)" } ?? ""),
                                       command: .action(.scroll(dir, a, element)), note: note))
    }

    func simple(_ a: Action, note: String?) -> DialectEvent {
        return .command(DialectCommand(line: AgentRun.commandLine(a), command: .action(a), note: note))
    }
}

/// Numbers in "[583, 42]", "(583,42)", "<point>583 42</point>", "583 42 600 60".
func dialectNumbers(_ value: Any?) -> [Double] {
    if let arr = value as? [Any] {
        return arr.flatMap { dialectNumbers($0) }
    }
    if let n = value as? NSNumber { return [n.doubleValue] }
    guard let s = value as? String else { return [] }
    var out: [Double] = []
    var cur = ""
    func flush() { if let d = Double(cur), d.isFinite { out.append(d) }; cur = "" }
    for ch in s.replacingOccurrences(of: "<|box_start|>", with: " ").replacingOccurrences(of: "<|box_end|>", with: " ") {
        if ch.isNumber || ch == "." || (ch == "-" && cur.isEmpty) { cur.append(ch) } else { flush() }
    }
    flush()
    return out
}

/// A point from 2 numbers, or the centre of a 4-number box.
func dialectPoint(_ nums: [Double]) -> (Double, Double)? {
    if nums.count >= 4 { return ((nums[0] + nums[2]) / 2, (nums[1] + nums[3]) / 2) }
    if nums.count >= 2 { return (nums[0], nums[1]) }
    return nil
}

/// Reads a streamed reply in a model's own format. feed() returns the steps completed so far,
/// in order; finish() the rest.
protocol DialectReader: AnyObject {
    func feed(_ piece: String) -> [DialectEvent]
    func finish(truncated: Bool) -> [DialectEvent]
    /// The model's words so far (for logs).
    var text: String { get }
}

/// GUI-Owl: "Action: …" then <tool_call>{json}</tool_call>. Each block runs as soon as its
/// closing tag arrives.
final class GUIOwlReader: DialectReader {
    private(set) var text = ""
    private var searchFrom = 0          // character offset after the last block handled
    private var calls = 0
    private let ctx: DialectContext

    init(_ ctx: DialectContext) { self.ctx = ctx }

    func feed(_ piece: String) -> [DialectEvent] {
        text += piece
        var out: [DialectEvent] = []
        while true {
            let rest = String(text.dropFirst(searchFrom))
            guard let open = rest.range(of: "<tool_call>"),
                  let close = rest.range(of: "</tool_call>", range: open.upperBound..<rest.endIndex) else { break }
            let before = String(rest[..<open.lowerBound])
            let body = String(rest[open.upperBound..<close.lowerBound])
            searchFrom += rest.distance(from: rest.startIndex, to: close.upperBound)
            out += handle(body, note: GUIOwlReader.note(before))
        }
        return out
    }

    func finish(truncated: Bool) -> [DialectEvent] {
        let rest = String(text.dropFirst(searchFrom))
        if let open = rest.range(of: "<tool_call>") {
            let body = String(rest[open.upperBound...])
            if truncated { return [.reject(raw: GUIOwlReader.clip(rest), why: "the reply was cut off inside <tool_call>")] }
            return handle(body, note: GUIOwlReader.note(String(rest[..<open.lowerBound])))
        }
        guard calls == 0 else { return [] }
        // No tags at all: a bare {"name": "computer_use", "arguments": {…}} or {"action": …} object.
        if let start = rest.firstIndex(of: "{"), let end = rest.lastIndex(of: "}"), start < end,
           rest[start...end].contains("\"action\"") || rest[start...end].contains("'action'") {
            return handle(String(rest[start...end]), note: GUIOwlReader.note(String(rest[..<start])))
        }
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return [.reject(raw: GUIOwlReader.clip(raw.isEmpty ? "(empty reply)" : raw),
                        why: "no <tool_call> with a computer_use action")]
    }

    /// The text after the last "Action:" before a block.
    static func note(_ before: String) -> String? {
        let t: Substring
        if let r = before.range(of: "Action:", options: .backwards) { t = before[r.upperBound...] } else { t = Substring(before) }
        let s = t.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, s.count <= 300, !s.contains("<") else { return nil }
        return PlannerPrompt.oneLine(s)
    }

    static func clip(_ s: String) -> String { return PlannerPrompt.clip(PlannerPrompt.oneLine(s), 160) }

    private func handle(_ body: String, note: String?) -> [DialectEvent] {
        calls += 1
        let raw = GUIOwlReader.clip(body.trimmingCharacters(in: .whitespacesAndNewlines))
        guard let obj = GUIOwlReader.object(body) else { return [.reject(raw: raw, why: "the <tool_call> is not valid JSON")] }
        let args = (obj["arguments"] as? [String: Any]) ?? obj
        return GUIOwlReader.translate(args, note: note, raw: raw, ctx)
    }

    /// JSON, or a Python-style dict with single quotes (the reference parser uses literal_eval).
    static func object(_ body: String) -> [String: Any]? {
        let s = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if let o = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] { return o }
        if !s.contains("\"") {
            let swapped = s.replacingOccurrences(of: "'", with: "\"")
            if let o = (try? JSONSerialization.jsonObject(with: Data(swapped.utf8))) as? [String: Any] { return o }
        }
        // Arguments given as a JSON string: {"name": "computer_use", "arguments": "{\"action\": …}"}
        return nil
    }

    static func translate(_ args: [String: Any], note: String?, raw: String, _ ctx: DialectContext) -> [DialectEvent] {
        let action = ((args["action"] as? String) ?? "").lowercased().trimmingCharacters(in: .whitespaces)
        let point = dialectPoint(dialectNumbers(args["coordinate"]))
        func needPoint(_ b: MouseButton, _ n: Int) -> DialectEvent {
            guard let p = point else { return .reject(raw: raw, why: "\(action) needs a coordinate") }
            return ctx.click(p.0, p.1, b, n, note: note, raw: raw)
        }
        switch action {
        case "left_click", "click", "left_single":
            return [needPoint(.left, 1)]
        case "right_click", "right click", "right_single":
            return [needPoint(.right, 1)]
        case "double_click", "computer_double_click", "left_double":
            return [needPoint(.left, 2)]
        case "triple_click":
            return [needPoint(.left, 3)]
        case "type":
            return [ctx.type((args["text"] as? String) ?? "", note: note, raw: raw)]
        case "key", "hotkey":
            var keys: [String] = []
            if let a = args["keys"] as? [Any] { keys = a.map { "\($0)" } }
            else if let s = args["keys"] as? String { keys = [s] }
            else if let s = (args["key"] as? String) ?? (args["text"] as? String) { keys = [s] }
            return [ctx.key(keys, note: note, raw: raw)]
        case "scroll", "hscroll":
            let pixels = dialectNumbers(args["pixels"]).first ?? -5
            let amount = Int(min(50, abs(pixels) > 50 ? abs(pixels) / 100 : abs(pixels)).rounded())
            let dir: ScrollDirection = action == "hscroll" ? (pixels > 0 ? .right : .left) : (pixels > 0 ? .up : .down)
            return [ctx.scroll(dir, max(1, amount), at: point, note: note)]
        case "wait":
            let secs = dialectNumbers(args["time"]).first ?? 2
            return [ctx.simple(.wait(min(CommandParser.maxWait, max(0.5, secs))), note: note)]
        case "answer":
            let text = ((args["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return [.reject(raw: raw, why: "answer needs text")] }
            return [ctx.simple(.say(text), note: note)]
        case "terminate", "stop", "done":
            let status = ((args["status"] as? String) ?? "success").lowercased()
            if status == "failure" || status == "fail" || status == "failed" {
                return [ctx.simple(.say("I couldn't finish this" + (note.map { ": \($0)" } ?? ".")), note: note)]
            }
            return [ctx.simple(.done(nil), note: note)]
        case "interact", "call_user":
            let text = ((args["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return [ctx.simple(.say(text.isEmpty ? "I need your help to go on." : text), note: note)]
        case "open", "open app", "open_app":
            let name = ((args["app_name"] as? String) ?? (args["text"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return [.reject(raw: raw, why: "open needs an app name")] }
            return [ctx.simple(.open(name), note: note)]
        case "mouse_move":
            // Remembered as the start of a left_click_drag that comes next (that call names only its end).
            guard let p = point, let g = ctx.grid(p.0, p.1) else { return [.reject(raw: raw, why: "mouse_move needs a coordinate on the screenshot")] }
            DialectContext.lastMove = (g.0, g.1, nowMillis())
            return [.reject(raw: raw, why: "mouse_move alone does nothing in VeloDive; it only marks where a left_click_drag starts")]
        case "left_click_drag", "drag":
            guard let end = point else { return [.reject(raw: raw, why: "\(action) needs a coordinate")] }
            if let s = dialectPoint(dialectNumbers(args["start_coordinate"])) {
                DialectContext.lastMove = nil
                return [ctx.drag(s, end, note: note, raw: raw)]
            }
            guard let m = DialectContext.lastMove, nowMillis() - m.at < 120_000 else {
                return [.reject(raw: raw, why: "left_click_drag needs a start: give start_coordinate, or mouse_move to the start first")]
            }
            DialectContext.lastMove = nil
            return [ctx.drag((m.gx, m.gy), end, fromGrid: true, note: note, raw: raw)]
        case "middle_click":
            return [.reject(raw: raw, why: "middle_click is not available; use left_click")]
        default:
            return [.reject(raw: raw, why: action.isEmpty ? "the tool call has no action" : "unknown action \"\(action)\"")]
        }
    }
}

/// UI-TARS: "Thought: …" then "Action: click(start_box='(x,y)')". The action runs when its
/// line ends (or the reply ends).
final class UITarsReader: DialectReader {
    private(set) var text = ""
    private var line = ""
    private var thought: [String] = []
    private var action = ""
    private var inAction = false
    private var calls = 0
    private let ctx: DialectContext

    init(_ ctx: DialectContext) { self.ctx = ctx }

    func feed(_ piece: String) -> [DialectEvent] {
        text += piece
        line += piece
        var out: [DialectEvent] = []
        while let nl = line.firstIndex(where: { $0 == "\n" || $0 == "\r" }) {
            let l = String(line[..<nl])
            line.removeSubrange(line.startIndex...nl)
            out += take(l, final: false)
        }
        return out
    }

    func finish(truncated: Bool) -> [DialectEvent] {
        var out: [DialectEvent] = []
        if !line.isEmpty {
            let l = line
            line = ""
            out += take(l, final: true)
        }
        if inAction, !action.trimmingCharacters(in: .whitespaces).isEmpty {
            if truncated { out.append(.reject(raw: PlannerPrompt.clip(action, 160), why: "the reply was cut off inside the action")) }
            else { out += parse(final: true) }
        }
        if calls == 0 && out.isEmpty {
            let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
            out.append(.reject(raw: PlannerPrompt.clip(PlannerPrompt.oneLine(raw.isEmpty ? "(empty reply)" : raw), 160),
                               why: "no Action: line"))
        }
        return out
    }

    private func take(_ raw: String, final: Bool) -> [DialectEvent] {
        let l = raw.trimmingCharacters(in: .whitespaces)
        if l.hasPrefix("Action:") {
            inAction = true
            action = String(l.dropFirst("Action:".count))
            return parse(final: final)
        }
        if inAction {
            if l.isEmpty || l == "```" { return parse(final: false) }
            action += "\n" + l
            return parse(final: final)
        }
        for p in ["Thought:", "Reflection:", "Action_Summary:"] where l.hasPrefix(p) {
            thought.append(String(l.dropFirst(p.count)).trimmingCharacters(in: .whitespaces))
            return []
        }
        if !l.isEmpty && l != "```" { thought.append(l) }
        return []
    }

    private var note: String? {
        let t = thought.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return nil }
        // The last sentence summarises the next action.
        let sentences = t.components(separatedBy: ". ").filter { !$0.isEmpty }
        return PlannerPrompt.clip(sentences.last ?? t, 200)
    }

    /// Runs every complete call in `action`; keeps an unfinished one.
    private func parse(final: Bool) -> [DialectEvent] {
        var out: [DialectEvent] = []
        var s = Substring(action)
        while true {
            s = s.drop(while: { $0 == " " || $0 == "\n" || $0 == "\t" })
            guard !s.isEmpty else { break }
            switch UITarsReader.call(s) {
            case .complete(let name, let args, let rest):
                calls += 1
                out += UITarsReader.translate(name, args, note: note, raw: PlannerPrompt.clip(String(s.prefix(s.count - rest.count)), 160), ctx)
                s = rest
            case .incomplete:
                if final {
                    // The reference parser adds a missing ")" and unescaped quotes in type(content='…').
                    if let fixed = UITarsReader.lenient(String(s)) {
                        calls += 1
                        out += UITarsReader.translate(fixed.0, fixed.1, note: note, raw: PlannerPrompt.clip(String(s), 160), ctx)
                    } else {
                        out.append(.reject(raw: PlannerPrompt.clip(String(s), 160), why: "the action could not be read"))
                    }
                    s = ""
                }
                action = String(s)
                return out
            case .invalid:
                // type(content='It's here'): an apostrophe the model didn't escape.
                if let fixed = UITarsReader.lenient(String(s)) {
                    calls += 1
                    out += UITarsReader.translate(fixed.0, fixed.1, note: note, raw: PlannerPrompt.clip(String(s), 160), ctx)
                } else {
                    out.append(.reject(raw: PlannerPrompt.clip(String(s), 160), why: "the action could not be read"))
                }
                action = ""
                inAction = false
                return out
            }
        }
        action = ""
        return out
    }

    enum CallParse {
        case complete(String, [String: String], Substring)
        case incomplete
        case invalid
    }

    /// name(key='value', key2="value", key3=bare) with backslash escapes in quoted values.
    static func call(_ s: Substring) -> CallParse {
        var i = s.startIndex
        var name = ""
        while i < s.endIndex, s[i].isLetter || s[i].isNumber || s[i] == "_" { name.append(s[i]); i = s.index(after: i) }
        guard !name.isEmpty else { return .invalid }
        while i < s.endIndex, s[i] == " " { i = s.index(after: i) }
        guard i < s.endIndex else { return .incomplete }
        guard s[i] == "(" else { return .invalid }
        i = s.index(after: i)
        var args: [String: String] = [:]
        while true {
            while i < s.endIndex, s[i] == " " || s[i] == "," || s[i] == "\n" { i = s.index(after: i) }
            guard i < s.endIndex else { return .incomplete }
            if s[i] == ")" { return .complete(name.lowercased(), args, s[s.index(after: i)...]) }
            var key = ""
            while i < s.endIndex, s[i].isLetter || s[i].isNumber || s[i] == "_" { key.append(s[i]); i = s.index(after: i) }
            while i < s.endIndex, s[i] == " " { i = s.index(after: i) }
            guard i < s.endIndex else { return .incomplete }
            guard !key.isEmpty, s[i] == "=" else { return .invalid }
            i = s.index(after: i)
            while i < s.endIndex, s[i] == " " { i = s.index(after: i) }
            guard i < s.endIndex else { return .incomplete }
            var value = ""
            if s[i] == "'" || s[i] == "\"" {
                let q = s[i]
                i = s.index(after: i)
                var closed = false
                while i < s.endIndex {
                    let c = s[i]
                    if c == "\\" {
                        let n = s.index(after: i)
                        guard n < s.endIndex else { return .incomplete }
                        switch s[n] {
                        case "n": value.append("\n")
                        case "t": value.append("\t")
                        default: value.append(s[n])
                        }
                        i = s.index(after: n)
                        continue
                    }
                    if c == q { closed = true; i = s.index(after: i); break }
                    value.append(c)
                    i = s.index(after: i)
                }
                guard closed else { return .incomplete }
            } else {
                while i < s.endIndex, s[i] != ",", s[i] != ")" { value.append(s[i]); i = s.index(after: i) }
                guard i < s.endIndex else { return .incomplete }
                value = value.trimmingCharacters(in: .whitespaces)
            }
            args[key.lowercased()] = value
        }
    }

    /// type(content='It's here') or a call missing its ")": what the reference parser accepts.
    static func lenient(_ s: String) -> (String, [String: String])? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        for name in ["type", "finished"] {
            for q in ["'", "\""] {
                let head = "\(name)(content=\(q)"
                guard t.hasPrefix(head) else { continue }
                var body = String(t.dropFirst(head.count))
                if body.hasSuffix(")") { body.removeLast() }
                if body.hasSuffix(q) { body.removeLast() }
                body = body.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\'", with: "'")
                    .replacingOccurrences(of: "\\\"", with: "\"")
                return (name, ["content": body])
            }
        }
        if case .complete(let n, let a, _) = call(Substring(t + ")")) { return (n, a) }
        return nil
    }

    static func translate(_ name: String, _ args: [String: String], note: String?, raw: String,
                          _ ctx: DialectContext) -> [DialectEvent] {
        let box = args["start_box"] ?? args["point"] ?? args["start_point"]
        let point = dialectPoint(dialectNumbers(box))
        func needPoint(_ b: MouseButton, _ n: Int) -> DialectEvent {
            guard let p = point else { return .reject(raw: raw, why: "\(name) needs a point") }
            return ctx.click(p.0, p.1, b, n, note: note, raw: raw)
        }
        switch name {
        case "click", "left_single":
            return [needPoint(.left, 1)]
        case "left_double", "double_click":
            return [needPoint(.left, 2)]
        case "right_single", "right_click":
            return [needPoint(.right, 1)]
        case "hotkey", "press", "keydown", "key":
            let k = args["key"] ?? args["hotkey"] ?? ""
            return [ctx.key([k], note: note, raw: raw)]
        case "type":
            return [ctx.type(args["content"] ?? "", note: note, raw: raw)]
        case "scroll":
            let d = (args["direction"] ?? "down").lowercased()
            let dir: ScrollDirection = d.hasPrefix("up") ? .up : d.hasPrefix("left") ? .left : d.hasPrefix("right") ? .right : .down
            return [ctx.scroll(dir, 5, at: point, note: note)]
        case "wait":
            return [ctx.simple(.wait(2), note: note)]
        case "finished":
            let content = (args["content"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return content.isEmpty ? [ctx.simple(.done(nil), note: note)]
                : [ctx.simple(.say(content), note: note), ctx.simple(.done(nil), note: nil)]
        case "call_user":
            return [ctx.simple(.say("I need your help to go on" + (note.map { ": \($0)" } ?? ".")), note: note)]
        case "open_app":
            let app = (args["app_name"] ?? "").trimmingCharacters(in: .whitespaces)
            guard !app.isEmpty else { return [.reject(raw: raw, why: "open_app needs an app name")] }
            return [ctx.simple(.open(app), note: note)]
        case "drag", "select", "left_drag":
            let end = dialectPoint(dialectNumbers(args["end_box"] ?? args["end_point"]))
            guard let from = point, let to = end else { return [.reject(raw: raw, why: "\(name) needs start_box and end_box")] }
            return [ctx.drag(from, to, note: note, raw: raw)]
        case "hover", "mouse_move", "moveto":
            return [.reject(raw: raw, why: "hovering does nothing in VeloDive; click instead")]
        default:
            return [.reject(raw: raw, why: "unknown action \"\(name)\"")]
        }
    }
}

/// A plain-text answer to a whole-screen question (TurnText.plainAnswer): the whole reply is said,
/// then the run ends. A reply in the trained format after all is read as that format.
final class PlainAnswerReader: DialectReader {
    private(set) var text = ""
    private let ctx: DialectContext

    init(_ ctx: DialectContext) { self.ctx = ctx }

    func feed(_ piece: String) -> [DialectEvent] {
        text += piece
        return []
    }

    func finish(truncated: Bool) -> [DialectEvent] {
        if text.contains("<tool_call>") || text.contains("finished(") || text.contains("click(") {
            guard let r = DialectReaders.make(ctx) else { return [] }
            return r.feed(text) + r.finish(truncated: truncated)
        }
        var s = text
        if let r = s.range(of: "</think>") { s = String(s[r.upperBound...]) }
        s = PlannerPrompt.oneLine(s).trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["Answer:", "Action:", "Thought:"] where s.hasPrefix(prefix) {
            s = String(s.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        guard !s.isEmpty else { return [.reject(raw: "(empty reply)", why: "no answer")] }
        let answer = PlannerPrompt.clip(s, 700)
        let done = Action.done(nil)
        return [.command(DialectCommand(line: "say " + answer, command: .action(.say(answer)), note: nil)),
                .command(DialectCommand(line: AgentRun.commandLine(done), command: .action(done), note: nil))]
    }
}

enum DialectReaders {
    static func make(_ ctx: DialectContext, plainAnswer: Bool) -> DialectReader? {
        guard plainAnswer, ctx.profile.dialect != .veloDiveLines else { return make(ctx) }
        return PlainAnswerReader(ctx)
    }

    static func make(_ ctx: DialectContext) -> DialectReader? {
        switch ctx.profile.dialect {
        case .guiOwl: return GUIOwlReader(ctx)
        case .uiTars: return UITarsReader(ctx)
        case .veloDiveLines: return nil
        }
    }
}
