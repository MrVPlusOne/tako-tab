import AppKit
import QuartzCore

/// File overview:
/// Plays the Tab-accept sparks on screen. `TabAcceptEffect` plans each burst; this controller turns
/// a plan into Core Animation layers in one transparent, click-through panel over the host and
/// lets the render server fly them, so a burst costs the main thread one layer setup per accept and
/// nothing per frame: no timer, no redraw loop. The panel is shown only while sparks are in the
/// air and taken down when the last burst ends.
///
/// The overlay controller calls `play` one runloop hop after an accept was inserted and the ghost
/// advanced, so the effect can never delay the insertion or the next suggestion.
///
/// Layers live in global screen coordinates: the canvas is shifted by the panel's origin, so when a
/// quick second Tab widens the panel, sparks already in the air stay where they are.
@MainActor
final class TabAcceptEffectController {
    private let panel = NonActivatingPanel.makeDisplayOnly()
    private let canvas = CALayer()
    /// Screen area the bursts in the air cover, or nil when none are.
    private var covered: CGRect?
    private var inFlight = 0
    private var seed = UInt64.random(in: 1...UInt64.max)

    init() {
        let view = NSView(frame: .zero)
        view.wantsLayer = true
        view.layer?.addSublayer(canvas)
        canvas.anchorPoint = .zero
        panel.contentView = view
    }

    /// Throws sparks off the accepted word drawn in `wordBox` (global Cocoa coordinates).
    func play(wordBox: CGRect, wordLength: Int, look: TabAcceptEffect.Look) {
        seed &+= 1
        let particles = TabAcceptEffect.particles(wordBox: wordBox, wordLength: wordLength, look: look, seed: seed)
        guard !particles.isEmpty else { return }

        let area = wordBox.insetBy(dx: -TabAcceptEffect.reach, dy: -TabAcceptEffect.reach)
        let frame = (covered?.union(area) ?? area).integral
        covered = frame
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panel.setFrame(frame, display: false)
        canvas.frame = CGRect(origin: .zero, size: frame.size)
        canvas.sublayerTransform = CATransform3DMakeTranslation(-frame.minX, -frame.minY, 0)
        let layers = Self.layers(for: particles, beginTime: canvas.convertTime(CACurrentMediaTime(), from: nil))
        layers.forEach(canvas.addSublayer)
        CATransaction.commit()
        panel.orderFrontRegardless()

        inFlight += 1
        let life = particles.map { $0.delay + $0.duration }.max() ?? 0
        DispatchQueue.main.asyncAfter(deadline: .now() + life + 0.05) { [weak self] in
            layers.forEach { $0.removeFromSuperlayer() }
            self?.finishBurst()
        }
    }

    private func finishBurst() {
        inFlight -= 1
        guard inFlight == 0 else { return }
        covered = nil
        panel.orderOut(nil)
    }

    // MARK: - Layers

    /// One layer per spark with its flight added as keyframe animations starting at `beginTime`
    /// (in the parent's time) plus the spark's delay. A layer's own opacity is 0, so it shows only
    /// while its animation runs. Shared with the offscreen render, which plays the same layers
    /// frame by frame.
    static func layers(for particles: [TabAcceptEffect.Particle], beginTime: CFTimeInterval) -> [CALayer] {
        particles.map { particle in
            let layer = makeLayer(for: particle)
            layer.opacity = 0
            let group = CAAnimationGroup()
            group.animations = [
                keyframes("position", particle.positions.map { NSValue(point: $0) }),
                keyframes("opacity", particle.opacity.map { NSNumber(value: Double($0)) }),
                keyframes("transform", zip(particle.scale, particle.rotation).map { scale, heading in
                    NSValue(caTransform3D: CATransform3DScale(CATransform3DMakeRotation(heading, 0, 0, 1), scale, scale, 1))
                })
            ]
            group.beginTime = beginTime + particle.delay
            group.duration = particle.duration
            layer.add(group, forKey: "flight")
            return layer
        }
    }

    private static func keyframes(_ keyPath: String, _ values: [Any]) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: keyPath)
        animation.values = values
        animation.calculationMode = .linear
        return animation
    }

    /// A rounded spark with its brighter core: centred on a dot, at the leading end of a streak.
    private static func makeLayer(for particle: TabAcceptEffect.Particle) -> CALayer {
        let size = particle.size
        let layer = CALayer()
        layer.bounds = CGRect(origin: .zero, size: size)
        layer.backgroundColor = particle.color.cgColor
        layer.cornerRadius = min(size.width, size.height) / 2
        if let glow = particle.glow {
            layer.shadowColor = CGColor(srgbRed: glow.red, green: glow.green, blue: glow.blue, alpha: 1)
            layer.shadowOpacity = Float(glow.alpha)
            layer.shadowRadius = 2.5
            layer.shadowOffset = .zero
        }
        let core = CALayer()
        core.backgroundColor = particle.core.cgColor
        if particle.isStreak {
            core.frame = CGRect(x: size.width * 0.55, y: 0, width: size.width * 0.45, height: size.height)
            core.cornerRadius = size.height / 2
        } else {
            let side = min(size.width, size.height) * 0.45
            core.frame = CGRect(x: (size.width - side) / 2, y: (size.height - side) / 2, width: side, height: side)
            core.cornerRadius = side / 2
        }
        layer.addSublayer(core)
        return layer
    }
}
