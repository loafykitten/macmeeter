import AppKit
import SwiftUI

enum LevelKey: Hashable {
    case send(Source, Bus)
    case output(Bus)
}

/// Drawn in its own layer-backed view so dragging one slider never invalidates or redraws the rest of the mixer.
struct LevelControl: NSViewRepresentable {
    @Binding var level: Int
    let color: Color
    let name: String
    var isOutput = false
    var key: LevelKey?
    @Environment(MixerModel.self) private var model: MixerModel?

    func makeNSView(context _: Context) -> LevelSliderView {
        LevelSliderView(frame: .zero)
    }

    func updateNSView(_ view: LevelSliderView, context: Context) {
        let environment = context.environment
        view.configure(
            level: level,
            name: name,
            isOutput: isOutput,
            accent: color.resolve(in: environment).cgColor,
            halo: color.opacity(isOutput ? 0.32 : 0).resolve(in: environment).cgColor,
            track: Palette.track.resolve(in: environment).cgColor,
            text: Color.primary.resolve(in: environment).cgColor,
            onChange: { level = $0 }
        )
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
    private static let labelWidth: CGFloat = 39
    private static let labelSpacing: CGFloat = 8
    private static let labelFont = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
    private static let defaultScale = NSScreen.main?.backingScaleFactor ?? 2

    private let trackLayer = CALayer()
    private let fillLayer = CALayer()
    private let knobContainer = CALayer()
    private let haloLayer = CALayer()
    private let knobLayer = CALayer()
    private let textLayer = CATextLayer()

    private var displayedLevel = -1
    private var controlName = ""
    private var isOutput = false
    private var accentColor: CGColor?
    private var haloColor: CGColor?
    private var trackColor: CGColor?
    private var textColor: CGColor?
    private var onChange: ((Int) -> Void)?
    private weak var model: MixerModel?
    private var key: LevelKey?
    private var dragging = false
    private var hovering = false
    private var trackingArea: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        let root = layer
        root?.addSublayer(trackLayer)
        root?.addSublayer(fillLayer)
        knobContainer.addSublayer(haloLayer)
        knobLayer.backgroundColor = NSColor.white.cgColor
        knobLayer.borderColor = NSColor.black.withAlphaComponent(0.14).cgColor
        knobLayer.borderWidth = 0.5
        knobLayer.shadowColor = NSColor.black.cgColor
        knobLayer.shadowOpacity = 0.24
        knobLayer.shadowRadius = 1.5
        knobLayer.shadowOffset = CGSize(width: 0, height: -1)
        knobContainer.addSublayer(knobLayer)
        root?.addSublayer(knobContainer)

        textLayer.font = Self.labelFont
        textLayer.fontSize = 13
        textLayer.alignmentMode = .right
        textLayer.contentsScale = Self.defaultScale
        root?.addSublayer(textLayer)
        focusRingType = .default
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError()
    }

    override var isFlipped: Bool {
        true
    }

    override var acceptsFirstResponder: Bool {
        true
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: 28)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? Self.defaultScale
        withoutAnimation { textLayer.contentsScale = scale }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: NSRect(x: 0, y: 0, width: trackWidth, height: bounds.height),
            options: [.mouseEnteredAndExited, .activeInKeyWindow],
            owner: self
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func layout() {
        super.layout()
        updateTrackingAreas()
        positionLayers()
    }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 2), xRadius: 6, yRadius: 6).fill()
    }

    override var focusRingMaskBounds: NSRect {
        bounds
    }

    func follow(_ model: MixerModel?, key: LevelKey?) {
        guard self.model !== model || self.key != key else { return }
        stopFollowing()
        self.model = model
        self.key = key
        if let model, let key { model.addLevelView(self, for: key) }
    }

    func stopFollowing() {
        if let model, let key { model.removeLevelView(self, for: key) }
        model = nil
        key = nil
    }

    func showLevel(_ level: Int) {
        guard level != displayedLevel else { return }
        displayedLevel = level
        withoutAnimation {
            textLayer.string = "\(level)%"
            positionLayersUnwrapped()
        }
    }

    // swiftlint:disable:next function_parameter_count
    func configure(
        level: Int,
        name: String,
        isOutput: Bool,
        accent: CGColor,
        halo: CGColor,
        track: CGColor,
        text: CGColor,
        onChange: @escaping (Int) -> Void
    ) {
        self.onChange = onChange
        controlName = name
        let levelChanged = displayedLevel != level
        let styleChanged = self.isOutput != isOutput
        let colorsChanged = accentColor != accent || haloColor != halo || trackColor != track || textColor != text
        guard levelChanged || styleChanged || colorsChanged else { return }
        displayedLevel = level
        self.isOutput = isOutput
        accentColor = accent
        haloColor = halo
        trackColor = track
        textColor = text
        withoutAnimation {
            if colorsChanged {
                trackLayer.backgroundColor = track
                fillLayer.backgroundColor = accent
                haloLayer.backgroundColor = halo
                textLayer.foregroundColor = text
            }
            if levelChanged { textLayer.string = "\(level)%" }
            if levelChanged || styleChanged { positionLayersUnwrapped() }
        }
    }

    // MARK: Interaction

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard point.x <= trackWidth else { return }
        dragging = true
        window?.makeFirstResponder(self)
        applyMouseX(point.x)
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragging else { return }
        let point = convert(event.locationInWindow, from: nil)
        applyMouseX(point.x)
    }

    override func mouseUp(with _: NSEvent) {
        dragging = false
    }

    override func mouseEntered(with _: NSEvent) {
        setHovering(true)
    }

    override func mouseExited(with _: NSEvent) {
        setHovering(false)
    }

    override func keyDown(with event: NSEvent) {
        let direction = switch event.keyCode {
        case 123, 125: -1
        case 124, 126: 1
        default: 0
        }
        guard direction != 0 else {
            super.keyDown(with: event)
            return
        }
        let step = event.modifierFlags.contains(.shift) ? 10 : 1
        setLevel((displayedLevel + direction * step).clampedToPercent)
    }

    // MARK: Layout

    private var trackWidth: CGFloat {
        max(1, bounds.width - Self.labelWidth - Self.labelSpacing)
    }

    private var knobRadius: CGFloat {
        isOutput ? 7 : 6
    }

    private func applyMouseX(_ position: CGFloat) {
        let radius = knobRadius
        let usable = max(1, trackWidth - 2 * radius)
        let fraction = (position - radius) / usable
        setLevel(Int((fraction * 100).rounded()).clampedToPercent)
    }

    fileprivate func setLevel(_ next: Int) {
        guard next != displayedLevel else { return }
        showLevel(next)
        onChange?(next)
    }

    private func setHovering(_ value: Bool) {
        guard hovering != value else { return }
        hovering = value
        let scale: CGFloat = value ? 1.18 : 1
        withoutAnimation {
            knobContainer.transform = CATransform3DMakeScale(scale, scale, 1)
        }
    }

    private func positionLayers() {
        withoutAnimation { positionLayersUnwrapped() }
    }

    private func positionLayersUnwrapped() {
        let width = trackWidth
        let radius = knobRadius
        let thickness: CGFloat = isOutput ? 7 : 5
        let usable = max(1, width - 2 * radius)
        let clamped = max(0, displayedLevel)
        let position = usable * CGFloat(clamped) / 100
        let midY = bounds.midY

        trackLayer.frame = CGRect(x: 0, y: midY - thickness / 2, width: width, height: thickness)
        trackLayer.cornerRadius = thickness / 2

        fillLayer.frame = CGRect(x: 0, y: midY - thickness / 2, width: position + radius, height: thickness)
        fillLayer.cornerRadius = thickness / 2

        let diameter = radius * 2
        let haloDiameter = diameter + 4
        knobContainer.bounds = CGRect(x: 0, y: 0, width: haloDiameter, height: haloDiameter)
        knobContainer.position = CGPoint(x: position + radius, y: midY)
        haloLayer.frame = knobContainer.bounds
        haloLayer.cornerRadius = haloDiameter / 2
        haloLayer.isHidden = !isOutput
        knobLayer.frame = CGRect(x: 2, y: 2, width: diameter, height: diameter)
        knobLayer.cornerRadius = radius

        let lineHeight: CGFloat = 17
        textLayer.frame = CGRect(
            x: width + Self.labelSpacing,
            y: midY - lineHeight / 2 + 0.5,
            width: Self.labelWidth,
            height: lineHeight
        )
    }

    private func withoutAnimation(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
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
        controlName
    }

    override func accessibilityMinValue() -> Any? {
        0
    }

    override func accessibilityMaxValue() -> Any? {
        100
    }

    override func accessibilityValue() -> Any? {
        NSNumber(value: displayedLevel)
    }

    override func accessibilityValueDescription() -> String? {
        "\(displayedLevel) percent"
    }

    override func setAccessibilityValue(_ value: Any?) {
        guard let number = value as? NSNumber else { return }
        setLevel(number.intValue.clampedToPercent)
    }

    override func accessibilityPerformIncrement() -> Bool {
        setLevel((displayedLevel + 1).clampedToPercent)
        return true
    }

    override func accessibilityPerformDecrement() -> Bool {
        setLevel((displayedLevel - 1).clampedToPercent)
        return true
    }
}
