import MixerEngine
import SwiftUI

enum MeterKey: Hashable {
    case source(Source)
    case output(Bus)
}

extension EnvironmentValues {
    /// Live levels, or nil in the demo.
    @Entry var meterStore: MeterStore?
}

/// Live levels are drawn outside SwiftUI, so a moving meter never redraws its strip. The demo precomputes a short
/// loop and lets Core Animation play it.
struct Meter: NSViewRepresentable {
    let key: MeterKey
    let color: Color
    let active: Bool
    let animate: Bool
    let sample: (Double) -> Double
    @Environment(\.meterStore) private var store

    private static let samples = Int(MeterBar.loopDuration * 20)
    private static let restingTime = 1.2

    func makeNSView(context _: Context) -> MeterBar {
        MeterBar(frame: .zero)
    }

    func updateNSView(_ bar: MeterBar, context: Context) {
        let environment = context.environment
        bar.setColors(
            lit: color.resolve(in: environment).cgColor,
            unlit: Palette.track.opacity(0.64).resolve(in: environment).cgColor
        )
        if let store {
            bar.follow(store, key: animate && active ? key : nil)
        } else {
            let running = animate && active && !environment.accessibilityReduceMotion
            bar.loop(running ? Self.loop(sample) : [active ? sample(Self.restingTime) : 0])
        }
    }

    static func dismantleNSView(_ bar: MeterBar, coordinator _: ()) {
        bar.stopFollowing()
    }

    private static func loop(_ sample: (Double) -> Double) -> [Double] {
        (0 ..< samples).map { sample(Double($0) / Double(samples) * MeterBar.loopDuration) }
    }
}

final class MeterBar: NSView {
    static let loopDuration = 6.0
    /// The quietest level shown, in decibels below full scale.
    static let floor = -60.0

    private let track = CAShapeLayer()
    private let signal = CAShapeLayer()
    private let clip = CALayer()
    private var levels: [Double] = []
    private weak var store: MeterStore?
    private var key: MeterKey?
    private var shown = 0.0
    private var clippedUntil = 0.0

    var isClipped: Bool {
        !clip.isHidden
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for bar in [track, signal] {
            bar.lineWidth = 5
            bar.lineDashPattern = [3, 1]
            layer?.addSublayer(bar)
        }
        signal.strokeEnd = 0
        clip.backgroundColor = NSColor.systemRed.cgColor
        clip.isHidden = true
        layer?.addSublayer(clip)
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
        withoutAnimation {
            for bar in [track, signal] {
                bar.frame = bounds
                bar.path = line
            }
            // The last whole segment.
            let end = Swift.max(0, (bounds.width / 4).rounded(.down) * 4 - 4)
            clip.frame = CGRect(x: end, y: bounds.midY - 2.5, width: 3, height: 5)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        store?.barsChanged()
    }

    func setColors(lit: CGColor, unlit: CGColor) {
        withoutAnimation {
            track.strokeColor = unlit
            signal.strokeColor = lit
        }
    }

    // MARK: Live

    func follow(_ store: MeterStore, key: MeterKey?) {
        guard key != self.key || store !== self.store else { return }
        stopFollowing()
        self.store = store
        self.key = key
        clippedUntil = 0
        show(level: 0, elapsed: .infinity, now: 0)
        if let key { store.add(self, for: key) }
    }

    func stopFollowing() {
        store?.remove(self)
        store = nil
        key = nil
    }

    /// Rise at once and fall gradually, as a mixing desk does. A level over 1 went past full scale.
    func show(level: Double, elapsed: Double, now: Double) {
        let decibels = level > 0 ? 20 * log10(level) : -.infinity
        let target = min(1, max(0, 1 - decibels / Self.floor))
        let next = max(target, shown - elapsed * 0.6)
        if level > 1 { clippedUntil = now + 1.5 }
        let isClipped = now < clippedUntil
        guard next != shown || clip.isHidden == isClipped else { return }
        shown = next
        withoutAnimation {
            signal.strokeEnd = next
            clip.isHidden = !isClipped
        }
    }

    // MARK: Demo

    func loop(_ values: [Double]) {
        guard values != levels else { return }
        levels = values
        withoutAnimation {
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

    private func withoutAnimation(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }
}

/// Reads the engine's levels 30 times a second while a meter is on screen here or on a remote, and not at all
/// otherwise. Reading them starts them over, so nothing else may.
@MainActor
final class MeterStore {
    /// Gets everything that is read, while a remote shows levels.
    var onLevels: ((MeterHub.Levels) -> Void)? {
        didSet { barsChanged() }
    }

    private let hub: MeterHub
    private var bars: [ObjectIdentifier: (bar: MeterBar, key: MeterKey)] = [:]
    private var isVisible = false
    private var timer: Timer?
    private var last = 0.0
    private var observer: NSObjectProtocol?

    init(hub: MeterHub) {
        self.hub = hub
        observer = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.barsChanged() }
        }
    }

    isolated deinit {
        timer?.invalidate()
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func add(_ bar: MeterBar, for key: MeterKey) {
        bars[ObjectIdentifier(bar)] = (bar, key)
        barsChanged()
    }

    func remove(_ bar: MeterBar) {
        bars[ObjectIdentifier(bar)] = nil
        barsChanged()
    }

    func barsChanged() {
        isVisible = bars.values.contains { $0.bar.window?.occlusionState.contains(.visible) == true }
        let isWanted = onLevels != nil || isVisible
        if isWanted, timer == nil {
            // Forget peaks from while nothing was on screen. The bars fall by as much time as has passed.
            _ = hub.take()
            let new = Timer(timeInterval: 1 / 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.update() }
            }
            // Keep going while a slider is being dragged or a menu is open.
            RunLoop.main.add(new, forMode: .common)
            timer = new
        } else if !isWanted {
            timer?.invalidate()
            timer = nil
        }
    }

    func update() {
        let levels = hub.take()
        onLevels?(levels)
        // A remote can keep this going while the window is hidden, and then there is nothing to draw.
        guard isVisible else { return }
        let now = CACurrentMediaTime()
        let elapsed = now - last
        last = now
        for (bar, key) in bars.values {
            let level = switch key {
            case let .source(source): levels.sources[source.rawValue]
            case let .output(bus): levels.outputs[bus.key]
            }
            bar.show(level: Double(level ?? 0), elapsed: elapsed, now: now)
        }
    }
}
