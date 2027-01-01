import MixerRemote
import SwiftUI

extension EnvironmentValues {
    @Entry var meters: Meters?
}

/// The Mac's meter: lit segments on a dim track, by the id of a source or an output. Drawn outside SwiftUI, so a
/// moving meter never redraws its row.
struct Meter: UIViewRepresentable {
    let id: String
    let color: Color
    var thickness: CGFloat = 5
    @Environment(\.meters) private var meters

    func makeUIView(context _: Context) -> MeterBar {
        MeterBar()
    }

    func updateUIView(_ bar: MeterBar, context: Context) {
        bar.setColors(lit: color.resolve(in: context.environment).cgColor,
                      unlit: Palette.track.opacity(0.64).resolve(in: context.environment).cgColor)
        bar.thickness = thickness
        if let meters { bar.follow(meters, id: id) }
    }

    static func dismantleUIView(_ bar: MeterBar, coordinator _: ()) {
        bar.stopFollowing()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView _: MeterBar, context _: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 80, height: thickness)
    }
}

final class MeterBar: UIView {
    private let track = CAShapeLayer()
    /// Clips `signal` on the GPU so moving meters don't re-rasterize the dashed stroke 30 times a second.
    private let signalClip = CALayer()
    private let signal = CAShapeLayer()
    private let clip = CALayer()
    private weak var meters: Meters?
    private var id: String?
    private var shown = 0.0
    private var clippedUntil = 0.0

    var thickness: CGFloat = 5 {
        didSet { if thickness != oldValue { setNeedsLayout() } }
    }

    init() {
        super.init(frame: .zero)
        for bar in [track, signal] {
            bar.lineDashPattern = [3, 1]
        }
        layer.addSublayer(track)
        signalClip.masksToBounds = true
        signalClip.addSublayer(signal)
        layer.addSublayer(signalClip)
        clip.backgroundColor = UIColor.systemRed.cgColor
        clip.isHidden = true
        layer.addSublayer(clip)
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let line = CGMutablePath()
        line.move(to: CGPoint(x: 0, y: bounds.midY))
        line.addLine(to: CGPoint(x: bounds.width, y: bounds.midY))
        withoutAnimation {
            for bar in [track, signal] {
                bar.frame = bounds
                bar.path = line
                bar.lineWidth = thickness
            }
            signalClip.frame = CGRect(x: 0, y: 0, width: bounds.width * shown, height: bounds.height)
            // The last whole segment.
            let end = max(0, (bounds.width / 4).rounded(.down) * 4 - 4)
            clip.frame = CGRect(x: end, y: bounds.midY - thickness / 2, width: 3, height: thickness)
        }
    }

    func setColors(lit: CGColor, unlit: CGColor) {
        guard track.strokeColor != unlit || signal.strokeColor != lit else { return }
        withoutAnimation {
            track.strokeColor = unlit
            signal.strokeColor = lit
        }
    }

    func follow(_ meters: Meters, id: String) {
        guard meters !== self.meters || id != self.id else { return }
        stopFollowing()
        self.meters = meters
        self.id = id
        meters.add(self, for: id)
    }

    func stopFollowing() {
        meters?.remove(self)
        meters = nil
        id = nil
        shown = 0
        clippedUntil = 0
        withoutAnimation {
            signalClip.frame = CGRect(x: 0, y: 0, width: 0, height: bounds.height)
            clip.isHidden = true
        }
    }

    /// Rise at once and fall gradually, as a mixing desk does. Called inside a disabled-actions transaction.
    /// Returns whether it is still moving.
    func show(_ target: Double, isClipped: Bool, elapsed: Double, now: Double) -> Bool {
        // Levels arrive less often than the screen draws, so climb over a few frames instead of in steps.
        let next = target > shown ? shown + (target - shown) * min(1, elapsed / 0.04)
            : max(target, shown - elapsed * 0.6)
        if isClipped { clippedUntil = now + 1.5 }
        let showsClip = now < clippedUntil
        if abs(next - shown) > 0.0005 || clip.isHidden == showsClip {
            shown = next
            signalClip.frame = CGRect(x: 0, y: 0, width: bounds.width * next, height: bounds.height)
            clip.isHidden = !showsClip
        }
        return shown > 0.001 || showsClip
    }

    private func withoutAnimation(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }
}

/// Moves the meters on screen to the levels the Mac last sent. Does nothing while there are none, or all is quiet.
@MainActor
final class Meters {
    /// Called when levels start to show somewhere, here or on a watch, and when they no longer do.
    var onWanted: ((Bool) -> Void)?
    /// Gets everything that arrives, while a watch shows levels.
    var onFrame: ((MeterFrame) -> Void)? {
        didSet { lookAgain() }
    }

    /// Whether anyone can see the meters here. They stay when a watch keeps this app going in the background.
    var isInForeground = false {
        didSet { lookAgain() }
    }

    private var areWanted = false

    private var bars: [ObjectIdentifier: (bar: MeterBar, id: String)] = [:]
    private var levels: [String: UInt8] = [:]
    private var link: CADisplayLink?
    private var last = 0.0
    private var lastFrame = 0.0

    init(_ store: MixerStore) {
        store.onMeters = { [weak self] in self?.receive($0, $1) }
    }

    func add(_ bar: MeterBar, for id: String) {
        bars[ObjectIdentifier(bar)] = (bar, id)
        lookAgain()
    }

    func remove(_ bar: MeterBar) {
        guard bars.removeValue(forKey: ObjectIdentifier(bar)) != nil, bars.isEmpty else { return }
        stop()
        lookAgain()
    }

    private func lookAgain() {
        let now = onFrame != nil || isInForeground && !bars.isEmpty
        guard now != areWanted else { return }
        areWanted = now
        onWanted?(now)
    }

    /// Let every meter fall, as when the connection is lost.
    func clear() {
        levels.removeAll(keepingCapacity: true)
    }

    private func receive(_ ids: [String], _ frame: MeterFrame) {
        onFrame?(frame)
        let new = frame.levels
        lastFrame = CACurrentMediaTime()
        let hasSignal = new.contains(where: { $0 > 0 })
        if link == nil {
            guard !bars.isEmpty, hasSignal else {
                if !levels.isEmpty { levels.removeAll(keepingCapacity: true) }
                return
            }
        }
        levels.removeAll(keepingCapacity: true)
        if hasSignal {
            for (id, level) in zip(ids, new) where level > 0 {
                if let existing = levels[id] {
                    if level > existing { levels[id] = level }
                } else {
                    levels[id] = level
                }
            }
        }
        guard link == nil, !bars.isEmpty, hasSignal else { return }
        last = lastFrame
        let link = CADisplayLink(target: self, selector: #selector(draw))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 30, preferred: 30)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func draw() {
        let now = CACurrentMediaTime()
        let elapsed = now - last
        last = now
        // A Mac that has gone quiet may be gone.
        if now - lastFrame > 1 { clear() }
        var isMoving = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (bar, id) in bars.values {
            let level = levels[id] ?? 0
            isMoving = bar.show(MeterFrame.position(of: level), isClipped: level == MeterFrame.clipped,
                                elapsed: elapsed, now: now) || isMoving
        }
        CATransaction.commit()
        if !isMoving { stop() }
    }

    private func stop() {
        link?.invalidate()
        link = nil
    }
}
