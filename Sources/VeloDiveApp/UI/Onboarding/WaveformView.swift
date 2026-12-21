// The voice step's "it's talking" lines (21 Dec 2026, the user: "when they play, there should be
// nice lines of playing, it should be animated"): rounded bars that follow how loud VeloDive's
// voice is right now (CaramelSpeaker's output level), tallest in the middle, coloured from the
// brand's sky to dusk. While the voice loads, before its first sound, a soft wave runs through
// them. Reduce Motion: still bars.

import AppKit
import QuartzCore

final class WaveformView: NSView {
    enum Mode { case idle, loading, playing }

    var mode: Mode = .idle { didSet { if mode != oldValue { restart() } } }
    /// Read every frame while playing: 0...1.
    var level: () -> Float = { 0 }

    private let count: Int
    private let barWidth: CGFloat = 3
    private let gap: CGFloat = 3
    private let minHeight: CGFloat = 3
    private var bars: [CALayer] = []
    private var timer: Timer?
    private var smooth: CGFloat = 0
    private var time: CGFloat = 0
    // Each bar moves at its own pace, so the lines look alive rather than mechanical.
    private let phase: [CGFloat]
    private let pace: [CGFloat]

    init(height: CGFloat = 30, count: Int = 34) {
        self.count = count
        phase = (0..<count).map { CGFloat($0) * 2.39996 }
        pace = (0..<count).map { 7 + CGFloat(($0 * 7) % 11) * 0.9 }
        let n = CGFloat(count)
        super.init(frame: NSRect(x: 0, y: 0, width: n * barWidth + (n - 1) * gap, height: height))
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: frame.width).isActive = true
        heightAnchor.constraint(equalToConstant: height).isActive = true
        setAccessibilityElement(false)
        for i in 0..<count {
            let b = CALayer()
            b.cornerRadius = barWidth / 2
            b.backgroundColor = WaveformView.color(at: CGFloat(i) / (n - 1)).cgColor
            layer?.addSublayer(b)
            bars.append(b)
        }
        draw(heights: still())
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        restart()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        let n = CGFloat(count)
        for (i, b) in bars.enumerated() { b.backgroundColor = WaveformView.color(at: CGFloat(i) / (n - 1)).cgColor }
    }

    /// Sky (#72B5EC) on the left to dusk (#A49DCB) on the right, through ice in the middle.
    private static func color(at x: CGFloat) -> NSColor {
        let stops: [(CGFloat, CGFloat, CGFloat)] = [(0x72, 0xB5, 0xEC), (0x94, 0xC2, 0xDE), (0xA4, 0x9D, 0xCB)]
        let p = x * CGFloat(stops.count - 1)
        let i = min(stops.count - 2, Int(p)), f = p - CGFloat(i)
        let a = stops[i], b = stops[i + 1]
        return NSColor(srgbRed: (a.0 + (b.0 - a.0) * f) / 255, green: (a.1 + (b.1 - a.1) * f) / 255,
                       blue: (a.2 + (b.2 - a.2) * f) / 255, alpha: 1)
    }

    /// Taller in the middle, like a voice.
    private func envelope(_ i: Int) -> CGFloat {
        let x = CGFloat(i) / CGFloat(count - 1)
        return 0.3 + 0.7 * sin(.pi * x)
    }

    private func restart() {
        timer?.invalidate()
        timer = nil
        smooth = 0
        guard window != nil, mode != .idle, !Brand.reduceMotion else {
            draw(heights: still())
            return
        }
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func still() -> [CGFloat] {
        let h = bounds.height
        switch mode {
        case .idle: return Array(repeating: minHeight, count: count)
        case .loading: return (0..<count).map { minHeight + (h * 0.25 - minHeight) * envelope($0) }
        case .playing: return (0..<count).map { minHeight + (h * 0.7 - minHeight) * envelope($0) }
        }
    }

    private func tick() {
        time += 1.0 / 60
        let h = bounds.height
        let heights: [CGFloat]
        switch mode {
        case .idle:
            heights = still()
        case .loading:
            // A soft wave travelling left to right while the voice loads.
            heights = (0..<count).map { i in
                minHeight + (h * 0.3 - minHeight) * (0.5 + 0.5 * sin(time * 5 - CGFloat(i) * 0.42))
            }
        case .playing:
            let target = CGFloat(max(0, min(1, level())))
            // Quick to rise with a syllable, slower to fall: reads as speech, not flicker.
            smooth += (target - smooth) * (target > smooth ? 0.45 : 0.12)
            heights = (0..<count).map { i in
                let wobble = 0.55 + 0.45 * sin(time * pace[i] + phase[i])
                return minHeight + (h - minHeight) * smooth * envelope(i) * wobble
            }
        }
        draw(heights: heights)
    }

    private func draw(heights: [CGFloat]) {
        let h = bounds.height
        let dim: Float = mode == .idle ? 0.35 : (mode == .loading ? 0.6 : 1)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, b) in bars.enumerated() {
            let bh = max(minHeight, min(h, heights[i]))
            b.frame = CGRect(x: CGFloat(i) * (barWidth + gap), y: (h - bh) / 2, width: barWidth, height: bh)
            b.opacity = dim
        }
        CATransaction.commit()
    }
}
