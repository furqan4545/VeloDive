// The setup window's step track and its one signature moment: VeloDive's mark (the two sky
// blades of the app icon) perches above the current step. Continue makes it take off: it
// lifts, flaps both blades like wings, leans into an arc and lands on the next step with a
// small settle, leaving a fading sky trail. Back flies it home the same way (motion.md ›
// spatial consistency: it returns along the path it came).
//
// Rules (apple-motion, emil-design-eng): every flight starts from the mark's on-screen
// position, so a click mid-flight re-aims it without a jump and nothing waits for it
// (motion.md › "Let people cancel motion"). Under Reduce Motion it fades across instead.
// No idle loop: it rests when it lands.

import AppKit

final class WingTrackView: NSView {
    private(set) var count: Int
    private(set) var current = 0

    private let line = CAShapeLayer()
    private var stops: [CAShapeLayer] = []
    private let trail = CAShapeLayer()
    private let ground = CAGradientLayer()
    private let wing = CALayer()
    /// Each blade: a container that turns about the V's point, holding the gradient fill and
    /// a bright rim (the rim gives the mark an edge on any glass).
    private let left = CALayer()
    private let right = CALayer()
    private let leftFill = CAGradientLayer()
    private let rightFill = CAGradientLayer()
    private let leftRim = CAShapeLayer()
    private let rightRim = CAShapeLayer()

    static let wingSize: CGFloat = 54
    private let inset: CGFloat = 28
    /// The wing's centre sits this far above its stop.
    private let perch: CGFloat = 29

    init(count: Int) {
        self.count = max(1, count)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.masksToBounds = false
        build()
        setAccessibilityElement(true)
        setAccessibilityRole(.progressIndicator)
        setAccessibilityLabel("Setup progress")
        updateAccessibility()
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 78) }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func updateAccessibility() {
        setAccessibilityValue("Step \(current + 1) of \(count)")
    }

    // MARK: Geometry

    private var stopY: CGFloat { bounds.height - 12 }
    private func stopX(_ i: Int) -> CGFloat {
        guard count > 1 else { return bounds.midX }
        let w = bounds.width - inset * 2
        return inset + w * CGFloat(i) / CGFloat(count - 1)
    }
    private func wingPoint(_ i: Int) -> CGPoint { CGPoint(x: stopX(i), y: stopY - perch) }

    /// The icon's blades (make_icon.swift, 1024 canvas, y down) mapped into the wing box.
    private static let box = CGRect(x: 210, y: 195, width: 620, height: 620)
    private static func map(_ p: CGPoint, _ size: CGFloat) -> CGPoint {
        CGPoint(x: (p.x - box.minX) / box.width * size, y: (p.y - box.minY) / box.height * size)
    }
    private static func blade(base: CGPoint, tip: CGPoint, width: CGFloat, lean: CGFloat, size: CGFloat) -> CGPath {
        let b = map(base, size), t = map(tip, size)
        let w = width / box.width * size
        let dx = t.x - b.x, dy = t.y - b.y
        let len = (dx * dx + dy * dy).squareRoot()
        let n = CGPoint(x: -dy / len, y: dx / len)
        func at(_ k: CGFloat, _ off: CGFloat) -> CGPoint { CGPoint(x: b.x + dx * k + n.x * off, y: b.y + dy * k + n.y * off) }
        let t1 = 0.30 + 0.12 * lean, t2 = 0.72 + 0.10 * lean
        let p = CGMutablePath()
        p.move(to: b)
        p.addCurve(to: t, control1: at(t1, w * 1.05), control2: at(t2, w * 0.95))
        p.addCurve(to: b, control1: at(t2 - 0.08, -w * 0.55), control2: at(t1 - 0.06, -w * 0.60))
        p.closeSubpath()
        return p
    }

    private func build() {
        guard let root = layer else { return }
        let s = WingTrackView.wingSize

        line.fillColor = nil
        line.lineWidth = 1.5
        line.lineDashPattern = [2, 5]
        line.lineCap = .round
        root.addSublayer(line)

        trail.fillColor = nil
        trail.lineWidth = 2.5
        trail.lineCap = .round
        trail.strokeEnd = 0
        trail.opacity = 0
        root.addSublayer(trail)

        for _ in 0..<count {
            let dot = CAShapeLayer()
            dot.path = CGPath(ellipseIn: CGRect(x: -4.5, y: -4.5, width: 9, height: 9), transform: nil)
            dot.lineWidth = 1.5
            root.addSublayer(dot)
            stops.append(dot)
        }

        // A soft round shadow on the track under the wing: it shrinks as the wing rises.
        ground.type = .radial
        ground.startPoint = CGPoint(x: 0.5, y: 0.5)
        ground.endPoint = CGPoint(x: 1, y: 1)
        ground.bounds = CGRect(x: 0, y: 0, width: 34, height: 9)
        root.addSublayer(ground)

        wing.bounds = CGRect(x: 0, y: 0, width: s, height: s)
        // The view is flipped, so its layer already runs y-down like the icon's coordinates.
        wing.shadowColor = Brand.rgb(0x2A3A55).cgColor
        wing.shadowOpacity = 0.28
        wing.shadowRadius = 4
        wing.shadowOffset = CGSize(width: 0, height: 2)
        root.addSublayer(wing)

        // Both blades turn about the V's point, so they flap like wings.
        let pivot = WingTrackView.map(CGPoint(x: 536, y: 780), s)
        let l = WingTrackView.blade(base: CGPoint(x: 506, y: 796), tip: CGPoint(x: 278, y: 214), width: 156, lean: 0.2, size: s)
        let r = WingTrackView.blade(base: CGPoint(x: 764, y: 330), tip: CGPoint(x: 566, y: 742), width: 124, lean: -0.1, size: s)
        for (blade, fill, rim, path) in [(left, leftFill, leftRim, l), (right, rightFill, rightRim, r)] {
            blade.bounds = CGRect(x: 0, y: 0, width: s, height: s)
            blade.anchorPoint = CGPoint(x: pivot.x / s, y: pivot.y / s)
            blade.position = pivot
            fill.frame = blade.bounds
            let mask = CAShapeLayer()
            mask.path = path
            mask.frame = fill.bounds
            fill.mask = mask
            rim.path = path
            rim.frame = blade.bounds
            rim.fillColor = nil
            rim.lineWidth = 1
            rim.lineJoin = .round
            blade.addSublayer(fill)
            blade.addSublayer(rim)
            wing.addSublayer(blade)
        }
        func unit(_ p: CGPoint) -> CGPoint { let m = WingTrackView.map(p, s); return CGPoint(x: m.x / s, y: m.y / s) }
        // Gradients run tip to base, as in the icon: sky into dusk, dusk into ice (the dusk a
        // shade deeper here, so the small mark holds its shape on light glass).
        leftFill.colors = [Brand.sky.cgColor, Brand.rgb(0xA49DCB).cgColor]
        leftFill.startPoint = unit(CGPoint(x: 278, y: 214))
        leftFill.endPoint = unit(CGPoint(x: 506, y: 796))
        rightFill.colors = [Brand.rgb(0xA49DCB).cgColor, Brand.rgb(0x7FB4DA).cgColor]
        rightFill.startPoint = unit(CGPoint(x: 566, y: 742))
        rightFill.endPoint = unit(CGPoint(x: 764, y: 330))
        recolor()
    }

    private func recolor() {
        let dark = Brand.isDark(effectiveAppearance)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        line.strokeColor = (dark ? NSColor(white: 1, alpha: 0.22) : Brand.rgb(0x2A3A55, 0.22)).cgColor
        leftRim.strokeColor = NSColor(white: 1, alpha: dark ? 0.35 : 0.85).cgColor
        rightRim.strokeColor = leftRim.strokeColor
        trail.strokeColor = Brand.rgb(0x72B5EC, dark ? 0.7 : 0.6).cgColor
        ground.colors = [Brand.rgb(0x2A3A55, dark ? 0.45 : 0.22).cgColor, Brand.rgb(0x2A3A55, 0).cgColor]
        for (i, dot) in stops.enumerated() { paint(dot, index: i) }
        CATransaction.commit()
    }

    /// Done: filled sky. Ahead: a hollow ring. The current one sits under the wing.
    private func paint(_ dot: CAShapeLayer, index i: Int) {
        let dark = Brand.isDark(effectiveAppearance)
        if i < current {
            dot.fillColor = Brand.sky.cgColor
            dot.strokeColor = Brand.rgb(0xFFFFFF, dark ? 0.25 : 0.8).cgColor
        } else if i == current {
            dot.fillColor = Brand.rgb(0x72B5EC, 0.35).cgColor
            dot.strokeColor = Brand.sky.cgColor
        } else {
            dot.fillColor = (dark ? NSColor(white: 1, alpha: 0.06) : NSColor(white: 1, alpha: 0.55)).cgColor
            dot.strokeColor = (dark ? NSColor(white: 1, alpha: 0.3) : Brand.rgb(0x2A3A55, 0.28)).cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        recolor()
    }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let p = CGMutablePath()
        p.move(to: CGPoint(x: stopX(0), y: stopY))
        p.addLine(to: CGPoint(x: stopX(count - 1), y: stopY))
        line.path = p
        line.frame = bounds
        trail.frame = bounds
        for (i, dot) in stops.enumerated() { dot.position = CGPoint(x: stopX(i), y: stopY) }
        if wing.animation(forKey: "fly") == nil {
            wing.position = wingPoint(current)
            ground.position = CGPoint(x: stopX(current), y: stopY)
        }
        CATransaction.commit()
    }

    // MARK: Flight

    /// Sets the step without flying (first show, or a restored step).
    func jump(to i: Int) {
        current = max(0, min(count - 1, i))
        [wing, left, right, ground, trail].forEach { $0.removeAllAnimations() }
        needsLayout = true
        recolor()
        updateAccessibility()
    }

    /// Flies from wherever the wing is now to step `i`.
    func fly(to i: Int) {
        let target = max(0, min(count - 1, i))
        guard target != current || wing.animation(forKey: "fly") != nil else { return }
        let forward = target >= current
        let from = wing.presentation()?.position ?? wing.position
        let fromGround = ground.presentation()?.position ?? ground.position
        current = target
        updateAccessibility()
        let to = wingPoint(target)
        let toGround = CGPoint(x: stopX(target), y: stopY)

        [wing, left, right, ground, trail].forEach { $0.removeAllAnimations() }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        wing.position = to
        ground.position = toGround
        wing.opacity = 1
        CATransaction.commit()

        if Brand.reduceMotion {
            // Fade out at the old stop, in at the new one: no travel, no flapping.
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [1, 0, 1]
            fade.keyTimes = [0, 0.5, 1]
            let hop = CAKeyframeAnimation(keyPath: "position")
            hop.values = [NSValue(point: from), NSValue(point: to)]
            hop.keyTimes = [0, 0.5, 1]
            hop.calculationMode = .discrete
            let g = CAAnimationGroup()
            g.animations = [fade, hop]
            g.duration = 0.3
            wing.add(g, forKey: "fly")
            let groundHop = hop.copy() as! CAKeyframeAnimation
            groundHop.values = [NSValue(point: fromGround), NSValue(point: toGround)]
            groundHop.duration = 0.3
            ground.add(groundHop, forKey: "fly")
            recolor()
            return
        }

        let distance = abs(to.x - from.x)
        let duration = 0.56 + min(0.22, Double(distance) / 900)
        // The arc's top is `lift` above the perch (a quadratic peaks at half its control offset).
        let lift: CGFloat = 18 + min(10, distance * 0.06)
        let path = CGMutablePath()
        path.move(to: from)
        path.addQuadCurve(to: to, control: CGPoint(x: (from.x + to.x) / 2, y: min(from.y, to.y) - lift * 2))

        let travel = CAKeyframeAnimation(keyPath: "position")
        travel.path = path
        travel.timingFunction = CAMediaTimingFunction(controlPoints: 0.42, 0.0, 0.18, 1.0)

        // Lift-off grows it a little; the landing squashes and settles (it carried momentum).
        let scale = CAKeyframeAnimation(keyPath: "transform.scale")
        scale.values = [1.0, 1.16, 1.10, 0.94, 1.02, 1.0]
        scale.keyTimes = [0, 0.32, 0.7, 0.86, 0.94, 1]

        // Lean into the direction of travel, level out to land.
        let dir: CGFloat = forward ? 1 : -1
        let tilt = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        tilt.values = [0, 0.20 * dir, 0.10 * dir, -0.05 * dir, 0]
        tilt.keyTimes = [0, 0.3, 0.7, 0.88, 1]

        let shadow = CAKeyframeAnimation(keyPath: "shadowRadius")
        shadow.values = [4, 10, 4]
        shadow.keyTimes = [0, 0.45, 1]

        let group = CAAnimationGroup()
        group.animations = [travel, scale, tilt, shadow]
        group.duration = duration
        wing.add(group, forKey: "fly")

        // Two wingbeats, then fold to rest. Positive angles fold the blades together.
        let beat: [Double] = [0, 0.55, -0.22, 0.5, -0.16, 0.2, 0]
        let times: [NSNumber] = [0, 0.14, 0.3, 0.46, 0.62, 0.8, 1]
        let flapL = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        flapL.values = beat.map { NSNumber(value: $0) }
        flapL.keyTimes = times
        flapL.duration = duration
        left.add(flapL, forKey: "fly")
        let flapR = flapL.copy() as! CAKeyframeAnimation
        flapR.values = beat.map { NSNumber(value: -$0) }
        right.add(flapR, forKey: "fly")

        // The shadow on the track follows below and fades while the wing is high.
        let groundMove = CABasicAnimation(keyPath: "position")
        groundMove.fromValue = NSValue(point: fromGround)
        groundMove.toValue = NSValue(point: toGround)
        groundMove.timingFunction = travel.timingFunction
        let groundFade = CAKeyframeAnimation(keyPath: "opacity")
        groundFade.values = [1, 0.25, 1]
        groundFade.keyTimes = [0, 0.45, 1]
        let groundSize = CAKeyframeAnimation(keyPath: "transform.scale")
        groundSize.values = [1, 0.55, 1]
        groundSize.keyTimes = [0, 0.45, 1]
        let g2 = CAAnimationGroup()
        g2.animations = [groundMove, groundFade, groundSize]
        g2.duration = duration
        ground.add(g2, forKey: "fly")

        // A sky trail draws behind the wing and fades as it lands.
        trail.path = path
        let draw = CABasicAnimation(keyPath: "strokeEnd")
        draw.fromValue = 0; draw.toValue = 1
        draw.timingFunction = travel.timingFunction
        draw.duration = duration
        let erase = CABasicAnimation(keyPath: "strokeStart")
        erase.fromValue = 0; erase.toValue = 1
        erase.beginTime = duration * 0.25
        erase.duration = duration * 0.85
        erase.timingFunction = CAMediaTimingFunction(name: .easeIn)
        let show = CAKeyframeAnimation(keyPath: "opacity")
        show.values = [0, 1, 1, 0]
        show.keyTimes = [0, 0.1, 0.7, 1]
        show.duration = duration * 1.1
        let g3 = CAAnimationGroup()
        g3.animations = [draw, erase, show]
        g3.duration = duration * 1.1
        trail.add(g3, forKey: "fly")

        // The stops change as the wing lands, not before.
        DispatchQueue.main.asyncAfter(deadline: .now() + duration * 0.82) { [weak self] in
            guard let self = self, self.current == target else { return }
            self.recolor()
        }
    }
}
