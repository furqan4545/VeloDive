// The listening HUD's live level bars — VeloDive's one signature element.
//
// A short rolling history of the microphone level: the newest bar enters on the right and
// older bars fade toward the left, so you can see your own voice travel while you talk.
// Silence rests as a row of small dots, so the meter is visibly "on" before you speak.
// Reduce Motion: no sideways travel — every bar follows the current level under a fixed
// bell-shaped envelope (accessibility.md › "Replacing transitions … to avoid motion").

import AppKit

final class LevelBarsView: NSView {
    static let barCount = 24
    static let barWidth: CGFloat = 3
    static let gap: CGFloat = 2
    static let height: CGFloat = 28
    private static let minBar: CGFloat = 3

    private var history = [CGFloat](repeating: 0, count: LevelBarsView.barCount)
    private var current: CGFloat = 0
    var reduceMotion = A11y.reduceMotion { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityElement(true)
        setAccessibilityRole(.levelIndicator)
        setAccessibilityLabel("Microphone level")
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var intrinsicContentSize: NSSize {
        let n = CGFloat(LevelBarsView.barCount)
        return NSSize(width: n * LevelBarsView.barWidth + (n - 1) * LevelBarsView.gap, height: LevelBarsView.height)
    }

    override var isFlipped: Bool { false }

    func reset() {
        history = [CGFloat](repeating: 0, count: LevelBarsView.barCount)
        current = 0
        needsDisplay = true
    }

    /// Feed a mic level in 0...1 (about 20 times a second).
    func push(_ level: Float) {
        // Perceptual curve: quiet speech still moves the bars, loud speech doesn't pin them.
        let v = CGFloat(min(1, max(0, sqrt(Double(max(0, level))) * 1.15)))
        current = v
        history.removeFirst()
        history.append(v)
        setAccessibilityValue(Int(v * 100))
        needsDisplay = true
    }

    /// Fills the history with a plausible voice shape (for --render-ui).
    func showSample() {
        let shape: [CGFloat] = [0.05, 0.08, 0.2, 0.42, 0.3, 0.55, 0.78, 0.6, 0.35, 0.5, 0.88, 1.0,
                                0.72, 0.46, 0.62, 0.84, 0.58, 0.3, 0.44, 0.66, 0.4, 0.22, 0.12, 0.3]
        history = shape
        current = 0.6
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let n = LevelBarsView.barCount
        let maxH = bounds.height
        let accent = NSColor.controlAccentColor
        for i in 0..<n {
            let level: CGFloat
            let alpha: CGFloat
            if reduceMotion {
                // Bell envelope centred on the middle bar; no history, no sideways travel.
                let t = (CGFloat(i) - CGFloat(n - 1) / 2) / (CGFloat(n) / 2)
                level = current * (1 - 0.65 * t * t)
                alpha = 1
            } else {
                level = history[i]
                // Older bars (left) fade: 0.35 → 1.0.
                alpha = 0.35 + 0.65 * CGFloat(i) / CGFloat(n - 1)
            }
            let h = LevelBarsView.minBar + (maxH - LevelBarsView.minBar) * level
            let x = CGFloat(i) * (LevelBarsView.barWidth + LevelBarsView.gap)
            let rect = NSRect(x: x, y: (maxH - h) / 2, width: LevelBarsView.barWidth, height: h)
            accent.withAlphaComponent(alpha).setFill()
            NSBezierPath(roundedRect: rect, xRadius: LevelBarsView.barWidth / 2, yRadius: LevelBarsView.barWidth / 2).fill()
        }
    }
}
