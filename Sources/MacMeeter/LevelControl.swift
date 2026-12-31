import AppKit
import MixerRemote
import SwiftUI

enum LevelKey: Hashable {
    case send(Source, Bus)
    case output(Bus)
}

/// A level slider. AppKit draws it, so dragging one never redraws the rest of the mixer.
struct LevelControl: NSViewRepresentable {
    let key: LevelKey
    let color: Color
    let name: String
    @Environment(MixerModel.self) private var model

    func makeNSView(context _: Context) -> LevelSliderView {
        LevelSliderView()
    }

    func updateNSView(_ view: LevelSliderView, context: Context) {
        func resolve(_ color: Color) -> CGColor {
            color.resolve(in: context.environment).cgColor
        }
        view.name = name
        view.colors = .init(level: resolve(color), track: resolve(Palette.track), text: resolve(.primary))
        view.follow(model, key: key)
    }

    static func dismantleNSView(_ view: LevelSliderView, coordinator _: ()) {
        view.stopFollowing()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView _: LevelSliderView, context _: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 140, height: 28)
    }
}

final class LevelSliderView: NSView {
    struct Colors: Equatable {
        let level, track, text: CGColor
    }

    private static let labelWidth: CGFloat = 39
    private static let labelSpacing: CGFloat = 8

    var name = ""
    var colors: Colors? {
        didSet {
            guard colors != oldValue else { return }
            withoutAnimation {
                trackLayer.backgroundColor = colors?.track
                fillLayer.backgroundColor = colors?.level
                haloLayer.backgroundColor = colors?.level
                textLayer.foregroundColor = colors?.text
            }
        }
    }

    private let trackLayer = CALayer()
    private let fillLayer = CALayer()
    private let knob = CALayer()
    private let haloLayer = CALayer()
    private let knobLayer = CALayer()
    private let textLayer = CATextLayer()

    private var level = 0
    private weak var model: MixerModel?
    private var key: LevelKey?
    private var dragging = false
    /// The mixer the drag began on, or the key was pressed on. Once a remote has put other speakers in this output, it
    /// is over.
    private var place: RemotePlace?

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        haloLayer.opacity = 0.32
        knobLayer.backgroundColor = .white
        knobLayer.borderColor = CGColor(gray: 0, alpha: 0.14)
        knobLayer.borderWidth = 0.5
        knobLayer.shadowOpacity = 0.24
        knobLayer.shadowRadius = 1.5
        knobLayer.shadowOffset = CGSize(width: 0, height: -1)
        knob.sublayers = [haloLayer, knobLayer]
        textLayer.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        textLayer.fontSize = 13
        textLayer.alignmentMode = .right
        [trackLayer, fillLayer, knob, textLayer].forEach { layer?.addSublayer($0) }
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self
        ))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError()
    }

    // MARK: Level

    func follow(_ model: MixerModel, key: LevelKey) {
        guard self.model !== model || self.key != key else { return }
        stopFollowing()
        self.model = model
        self.key = key
        model.add(self, for: key)
        level = model.level(key)
        withoutAnimation(arrange)
    }

    func stopFollowing() {
        if let model, let key { model.remove(self, for: key) }
        model = nil
        key = nil
    }

    func show(_ level: Int) {
        guard level != self.level else { return }
        self.level = level
        withoutAnimation(arrange)
        NSAccessibility.post(element: self, notification: .valueChanged)
    }

    private func setLevel(_ next: Int) {
        guard let model, let key, next.clampedToPercent != level else { return }
        model.setLevel(next.clampedToPercent, for: key)
    }

    // MARK: Drawing

    private var isOutput: Bool {
        if case .output = key { true } else { false }
    }

    private var radius: CGFloat {
        isOutput ? 7 : 6
    }

    private var trackWidth: CGFloat {
        max(1, bounds.width - Self.labelWidth - Self.labelSpacing)
    }

    /// How far the knob can move.
    private var travel: CGFloat {
        max(1, trackWidth - 2 * radius)
    }

    override var isFlipped: Bool {
        true
    }

    override func layout() {
        super.layout()
        withoutAnimation(arrange)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        withoutAnimation { textLayer.contentsScale = window?.backingScaleFactor ?? 2 }
    }

    private func arrange() {
        let thickness: CGFloat = isOutput ? 7 : 5
        let position = travel * CGFloat(level) / 100 + radius
        let track = CGRect(x: 0, y: bounds.midY - thickness / 2, width: trackWidth, height: thickness)
        trackLayer.frame = track
        fillLayer.frame = CGRect(origin: track.origin, size: CGSize(width: position, height: thickness))
        trackLayer.cornerRadius = thickness / 2
        fillLayer.cornerRadius = thickness / 2
        knob.position = CGPoint(x: position, y: bounds.midY)
        haloLayer.isHidden = !isOutput
        for (layer, radius) in [(haloLayer, radius + 2), (knobLayer, radius)] {
            layer.frame = CGRect(x: -radius, y: -radius, width: 2 * radius, height: 2 * radius)
            layer.cornerRadius = radius
        }
        textLayer.string = "\(level)%"
        textLayer.frame = CGRect(
            x: trackWidth + Self.labelSpacing,
            y: bounds.midY - 8,
            width: Self.labelWidth,
            height: 17
        )
    }

    private func withoutAnimation(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }

    // MARK: Mouse and keyboard

    override var acceptsFirstResponder: Bool {
        true
    }

    /// Focus only on a click, unless the user moves around by keyboard. AppKit would otherwise start on the first
    /// slider
    /// when the window opens, and the next arrow key would change a volume nobody chose.
    override var canBecomeKeyView: Bool {
        super.canBecomeKeyView && NSApp.isFullKeyboardAccessEnabled
    }

    override var focusRingMaskBounds: NSRect {
        bounds
    }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 2), xRadius: 6, yRadius: 6).fill()
    }

    override func mouseDown(with event: NSEvent) {
        dragging = convert(event.locationInWindow, from: nil).x <= trackWidth
        guard dragging else { return }
        place = model?.place
        window?.makeFirstResponder(self)
        mouseDragged(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        if model?.place != place { dragging = false }
        guard dragging else { return }
        let position = convert(event.locationInWindow, from: nil).x - radius
        setLevel(Int((position / travel * 100).rounded()))
    }

    override func mouseEntered(with _: NSEvent) {
        withoutAnimation { knob.transform = CATransform3DMakeScale(1.18, 1.18, 1) }
    }

    override func mouseExited(with _: NSEvent) {
        withoutAnimation { knob.transform = CATransform3DIdentity }
    }

    override func keyDown(with event: NSEvent) {
        if !event.isARepeat { place = model?.place }
        guard place == model?.place else { return }
        let step = event.modifierFlags.contains(.shift) ? 10 : 1
        switch event.specialKey {
        case .leftArrow, .downArrow: setLevel(level - step)
        case .rightArrow, .upArrow: setLevel(level + step)
        default: super.keyDown(with: event)
        }
    }
}

// MARK: Accessibility

extension LevelSliderView {
    override func isAccessibilityElement() -> Bool {
        true
    }

    override func accessibilityRole() -> NSAccessibility.Role? {
        .slider
    }

    override func accessibilityLabel() -> String? {
        name
    }

    override func accessibilityMinValue() -> Any? {
        0
    }

    override func accessibilityMaxValue() -> Any? {
        100
    }

    override func accessibilityValue() -> Any? {
        level
    }

    override func accessibilityValueDescription() -> String? {
        "\(level) percent"
    }

    override func setAccessibilityValue(_ value: Any?) {
        if let value = value as? NSNumber { setLevel(value.intValue) }
    }

    override func accessibilityPerformIncrement() -> Bool {
        setLevel(level + 1)
        return true
    }

    override func accessibilityPerformDecrement() -> Bool {
        setLevel(level - 1)
        return true
    }
}
