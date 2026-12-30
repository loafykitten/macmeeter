import SwiftUI

/// Precompute a short loop for the silent demo. Core Animation can play it without
/// waking the SwiftUI view hierarchy for each meter on every frame.
struct Meter: NSViewRepresentable {
    let color: Color
    let active: Bool
    let animate: Bool
    let sample: (Double) -> Double

    private static let samples = Int(MeterBar.loopDuration * 20)
    private static let restingTime = 1.2

    func makeNSView(context _: Context) -> MeterBar {
        MeterBar(frame: .zero)
    }

    func updateNSView(_ bar: MeterBar, context: Context) {
        let environment = context.environment
        let running = animate && active && !environment.accessibilityReduceMotion
        bar.configure(
            lit: color.resolve(in: environment).cgColor,
            unlit: Palette.track.opacity(0.64).resolve(in: environment).cgColor,
            values: running ? Self.loop(sample) : [active ? sample(Self.restingTime) : 0]
        )
    }

    private static func loop(_ sample: (Double) -> Double) -> [Double] {
        (0 ..< samples).map { sample(Double($0) / Double(samples) * MeterBar.loopDuration) }
    }
}

final class MeterBar: NSView {
    static let loopDuration = 6.0

    private let track = CAShapeLayer()
    private let signal = CAShapeLayer()
    private var levels: [Double] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for bar in [track, signal] {
            bar.lineWidth = 5
            bar.lineDashPattern = [3, 1]
            layer?.addSublayer(bar)
        }
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError()
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: 5)
    }

    override func layout() {
        super.layout()
        let line = CGMutablePath()
        line.move(to: CGPoint(x: 0, y: bounds.midY))
        line.addLine(to: CGPoint(x: bounds.width, y: bounds.midY))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for bar in [track, signal] {
            bar.frame = bounds
            bar.path = line
        }
        CATransaction.commit()
    }

    func configure(lit: CGColor, unlit: CGColor, values: [Double]) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        track.strokeColor = unlit
        signal.strokeColor = lit
        guard values != levels else { return }
        levels = values
        signal.removeAnimation(forKey: "demo")
        signal.strokeEnd = values.first ?? 0
        guard values.count > 1 else { return }
        let animation = CAKeyframeAnimation(keyPath: "strokeEnd")
        animation.values = values
        animation.duration = Self.loopDuration
        animation.repeatCount = .infinity
        animation.calculationMode = .discrete
        // A shared start time keeps every meter in phase, whenever it was configured.
        animation.beginTime = 1
        signal.add(animation, forKey: "demo")
    }
}
