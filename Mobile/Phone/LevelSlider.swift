import MixerRemote
import SwiftUI

/// The Mac's slider for a finger. It moves by as much as the finger does, from anywhere on it, so touching it never
/// jumps to a new level. UIKit draws it, so dragging one never redraws the rest of the mixer.
struct LevelSlider: UIViewRepresentable {
    let key: RemoteLevel
    let name: String
    let color: Color
    var isOutput = false
    @Environment(MixerStore.self) private var store
    @Environment(\.perform) private var perform
    @Environment(\.isEnabled) private var isEnabled

    func makeUIView(context _: Context) -> LevelSliderView {
        LevelSliderView(isOutput: isOutput)
    }

    func updateUIView(_ view: LevelSliderView, context: Context) {
        view.follow(key, in: store)
        view.perform = perform
        view.accessibilityLabel = name
        view.isUserInteractionEnabled = isEnabled
        view.setColors(level: color.resolve(in: context.environment).cgColor,
                       track: Palette.track.resolve(in: context.environment).cgColor)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView _: LevelSliderView, context _: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 160, height: 44)
    }
}

final class LevelSliderView: UIView, UIGestureRecognizerDelegate {
    private let isOutput: Bool
    private let track = CALayer()
    private let fill = CALayer()
    private let knob = CALayer()
    private let halo = CALayer()
    private let cap = CALayer()
    private let pan = UIPanGestureRecognizer()

    var perform: (RemoteCommand) -> Void = { _ in }
    private var store: MixerStore?
    private var key: RemoteLevel?
    private var level = 0
    /// The level a drag started from. Nil unless one is going on.
    private var start: Int?
    /// The level above the finger, which may be covering the other one.
    private var bubble: LevelBubble?

    init(isOutput: Bool) {
        self.isOutput = isOutput
        super.init(frame: .zero)
        let radius = radius
        halo.opacity = 0.32
        halo.isHidden = !isOutput
        halo.frame = CGRect(x: -radius - 3, y: -radius - 3, width: 2 * radius + 6, height: 2 * radius + 6)
        halo.cornerRadius = radius + 3
        cap.frame = CGRect(x: -radius, y: -radius, width: 2 * radius, height: 2 * radius)
        cap.cornerRadius = radius
        cap.backgroundColor = UIColor.white.cgColor
        cap.shadowOpacity = 0.24
        cap.shadowRadius = 2
        cap.shadowOffset = CGSize(width: 0, height: 1)
        cap.shadowPath = CGPath(ellipseIn: cap.bounds, transform: nil)
        knob.sublayers = [halo, cap]
        [track, fill, knob].forEach(layer.addSublayer)
        pan.addTarget(self, action: #selector(dragged))
        pan.delegate = self
        pan.maximumNumberOfTouches = 1
        addGestureRecognizer(pan)
        isAccessibilityElement = true
        accessibilityTraits = .adjustable
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError()
    }

    func follow(_ key: RemoteLevel, in store: MixerStore) {
        guard key != self.key || store !== self.store else { return }
        cancelDrag()
        self.key = key
        self.store = store
        setNeedsUpdateProperties()
    }

    func setColors(level: CGColor, track color: CGColor) {
        withoutAnimation {
            track.backgroundColor = color
            fill.backgroundColor = level
            halo.backgroundColor = level
        }
    }

    /// UIKit calls this again whenever a level read here changes.
    override func updateProperties() {
        super.updateProperties()
        guard let store, let key else { return }
        level = store.level(key).value
        accessibilityValue = "\(level) percent"
        withoutAnimation(arrange)
    }

    // MARK: Drawing

    private var radius: CGFloat {
        isOutput ? 13 : 11
    }

    /// How far the knob can move.
    private var travel: CGFloat {
        max(1, bounds.width - 2 * radius)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        withoutAnimation(arrange)
    }

    private func arrange() {
        let thickness: CGFloat = isOutput ? 9 : 7
        let isMirrored = effectiveUserInterfaceLayoutDirection == .rightToLeft
        let position = travel * CGFloat(level) / 100 + radius
        track.frame = CGRect(x: 0, y: bounds.midY - thickness / 2, width: bounds.width, height: thickness)
        fill.frame = CGRect(x: isMirrored ? bounds.width - position : 0, y: track.frame.minY, width: position,
                            height: thickness)
        track.cornerRadius = thickness / 2
        fill.cornerRadius = thickness / 2
        knob.position = CGPoint(x: isMirrored ? bounds.width - position : position, y: bounds.midY)
    }

    private func withoutAnimation(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }

    // MARK: Dragging

    /// Leave anything that isn't sideways to whatever scrolls.
    override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard gesture === pan else { return super.gestureRecognizerShouldBegin(gesture) }
        let velocity = pan.velocity(in: self)
        return abs(velocity.x) > abs(velocity.y)
    }

    @objc private func dragged() {
        switch pan.state {
        case .began:
            start = level
            // From here on, so nothing is lost to working out whether this is a drag.
            pan.setTranslation(.zero, in: self)
            store?.hold()
            grow(true)
            showBubble()
        case .changed:
            guard let start else { return }
            let distance = pan.translation(in: self).x
            let isMirrored = effectiveUserInterfaceLayoutDirection == .rightToLeft
            set(start + Int(((isMirrored ? -distance : distance) / travel * 100).rounded()))
        default: endDrag()
        }
    }

    private func endDrag() {
        guard start != nil else { return }
        start = nil
        store?.release()
        grow(false)
        bubble?.leave()
        bubble = nil
    }

    private func showBubble() {
        guard let window else { return }
        let bubble = LevelBubble()
        // Over everything, so no row or panel cuts it off.
        window.addSubview(bubble)
        self.bubble = bubble
        moveBubble()
    }

    private func moveBubble() {
        guard let bubble, let window else { return }
        let point = convert(CGPoint(x: knob.position.x, y: bounds.midY - radius - 30), to: window)
        bubble.show(level, at: point, in: window.bounds)
    }

    private func cancelDrag() {
        guard start != nil else { return }
        // Switching a recognizer off ends what it was doing.
        pan.isEnabled = false
        pan.isEnabled = true
        endDrag()
    }

    override var isUserInteractionEnabled: Bool {
        didSet { if !isUserInteractionEnabled { cancelDrag() } }
    }

    override func willMove(toWindow window: UIWindow?) {
        super.willMove(toWindow: window)
        if window == nil { cancelDrag() }
    }

    private func set(_ next: Int) {
        let next = min(100, max(0, next))
        guard next != level, let key else { return }
        level = next
        withoutAnimation(arrange)
        moveBubble()
        perform(.setLevel(key, next))
        // The ends can be felt without looking.
        if next == 0 || next == 100 { UIImpactFeedbackGenerator(style: .light, view: self).impactOccurred() }
    }

    private func grow(_ isLarge: Bool) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.15)
        knob.transform = isLarge ? CATransform3DMakeScale(1.15, 1.15, 1) : CATransform3DIdentity
        CATransaction.commit()
    }

    // MARK: Accessibility

    override func accessibilityIncrement() {
        set(level + 5)
    }

    override func accessibilityDecrement() {
        set(level - 5)
    }
}

private final class LevelBubble: UILabel {
    init() {
        super.init(frame: .zero)
        font = .monospacedDigitSystemFont(ofSize: 17, weight: .semibold)
        textAlignment = .center
        textColor = .label
        backgroundColor = .secondarySystemBackground
        layer.cornerRadius = 17
        layer.masksToBounds = true
        layer.borderWidth = 0.5
        layer.borderColor = UIColor.separator.cgColor
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError()
    }

    func show(_ level: Int, at point: CGPoint, in area: CGRect) {
        text = "\(level)%"
        bounds.size = CGSize(width: 68, height: 34)
        center = CGPoint(x: min(area.maxX - 40, max(area.minX + 40, point.x)), y: point.y)
    }

    func leave() {
        UIView.animate(withDuration: 0.15) { self.alpha = 0 } completion: { _ in self.removeFromSuperview() }
    }
}

/// A slider's level in words. Only this redraws while it moves.
struct LevelText: View {
    let key: RemoteLevel
    @Environment(MixerStore.self) private var store

    var body: some View {
        Text("\(store.level(key).value)%").monospacedDigit().lineLimit(1)
            // The slider says it already.
            .accessibilityHidden(true)
    }
}
