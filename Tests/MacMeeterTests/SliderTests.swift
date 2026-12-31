import AppKit
@testable import MacMeeter
import MixerEngine
import MixerRemote
import SwiftUI
import Testing

private final class NoEngine: EngineControl {
    func apply(_: RoutePlan?, endpoints _: [Endpoint]?) {}
    func retry() {}
    func reconnect(_: String) {}
    func setBufferFrames(_: Int) {}
    func shutDown(timeout _: Double) {}
}

/// Acts as the key window without being on screen, so focus works as it does in use.
private final class KeyWindow: NSWindow {
    override var canBecomeKey: Bool {
        true
    }

    override var isKeyWindow: Bool {
        true
    }

    override func constrainFrameRect(_ frame: NSRect, to _: NSScreen?) -> NSRect {
        frame
    }
}

@MainActor
private struct SliderRig {
    let suite = "MacMeeterTests." + UUID().uuidString
    let defaults: UserDefaults
    let window: NSWindow
    let model: MixerModel

    init() async throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        let store = ProfileStore(defaults: defaults, preview: nil)
        var profiles = Profiles.demo(hardware: .fixture)
        profiles.mix.configureVirtual(.virtual("b"), name: "Second mic")
        store.save(profiles)
        model = MixerModel(store: store, readHardware: { .fixture }, center: NotificationCenter())
        model.attach(NoEngine())
        window = KeyWindow(contentRect: NSRect(x: -6000, y: -6000, width: 1200, height: 640), styleMask: [.titled],
                           backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: MixerView(model: model)
            .frame(width: 1200, height: 640).defaultAppStorage(defaults))
        window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(400))
    }

    var level: Int {
        model.profiles.mix.send(.music, .personal).level
    }

    private func mouse(_ type: NSEvent.EventType, _ slider: LevelSliderView, at position: CGFloat) throws -> NSEvent {
        let point = slider.convert(NSPoint(x: position, y: slider.bounds.midY), to: nil)
        return try #require(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
    }

    /// Click the middle of a slider's track, as AppKit does once the window is active.
    func click(_ slider: LevelSliderView) throws {
        let event = try mouse(.leftMouseDown, slider, at: slider.bounds.midX - 24)
        slider.mouseDown(with: event)
        slider.mouseUp(with: event)
    }

    /// Press at the start of a slider's track.
    func press(_ slider: LevelSliderView) throws {
        try slider.mouseDown(with: mouse(.leftMouseDown, slider, at: 1))
    }

    /// Move the mouse there while it is down, from 0 to 1.
    func drag(_ slider: LevelSliderView, to position: CGFloat) throws {
        try slider.mouseDragged(with: mouse(.leftMouseDragged, slider, at: (slider.bounds.width - 47) * position))
    }

    func press(_ key: Int, _ code: UInt16, shift: Bool = false, isHeld: Bool = false) throws {
        let text = try String(#require(UnicodeScalar(key)))
        var flags: NSEvent.ModifierFlags = [.numericPad, .function]
        if shift { flags.insert(.shift) }
        // AppKit gives keys to the first responder of the key window, and this app is never active.
        try window.firstResponder?.keyDown(with: #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: isHeld, keyCode: code
        )))
    }

    /// Every slider in the window.
    var sliders: [LevelSliderView] {
        var found: [LevelSliderView] = [], queue = [window.contentView].compactMap(\.self)
        while let view = queue.popLast() {
            if let slider = view as? LevelSliderView { found.append(slider) }
            queue += view.subviews
        }
        return found
    }

    func slider(_ label: String) -> LevelSliderView? {
        sliders.first { $0.accessibilityLabel() == label }
    }

    func close() {
        window.orderOut(nil)
        window.contentView = nil
        UserDefaults().removePersistentDomain(forName: suite)
    }
}

@MainActor
@Test func arrowKeysMoveTheSliderThatWasClicked() async throws {
    let rig = try await SliderRig()
    defer { rig.close() }
    let slider = try #require(rig.slider("Music to Microphone"))
    try rig.click(slider)
    #expect(rig.window.firstResponder === slider)
    let start = rig.level
    try rig.press(NSRightArrowFunctionKey, 124)
    #expect(rig.level == start + 1)
    try rig.press(NSDownArrowFunctionKey, 125)
    try rig.press(NSLeftArrowFunctionKey, 123)
    #expect(rig.level == start - 1)
    try rig.press(NSUpArrowFunctionKey, 126, shift: true)
    #expect(rig.level == start + 9)
}

/// Otherwise the first arrow key after opening the window would change a volume nobody chose. With Full Keyboard Access
/// on, starting on a control is what people expect.
@MainActor
@Test(.enabled { await MainActor.run { !NSApplication.shared.isFullKeyboardAccessEnabled } })
func noSliderIsFocusedUntilItIsClicked() async throws {
    let rig = try await SliderRig()
    defer { rig.close() }
    rig.window.makeKeyAndOrderFront(nil)
    rig.window.selectNextKeyView(nil)
    try await Task.sleep(for: .milliseconds(200))
    #expect(!(rig.window.firstResponder is LevelSliderView))
    #expect(rig.sliders.allSatisfy { !$0.canBecomeKeyView && $0.acceptsFirstResponder })
}

@MainActor
@Test func voiceOverCanReadAndMoveEverySlider() async throws {
    let rig = try await SliderRig()
    defer { rig.close() }
    // Seven sends and four outputs.
    #expect(rig.sliders.count == 11)
    #expect(rig.sliders.allSatisfy { $0.isAccessibilityElement() && $0.accessibilityRole() == .slider })
    #expect(Set(rig.sliders.compactMap { $0.accessibilityLabel() }).count == 11)
    let slider = try #require(rig.slider("Music to Microphone"))
    #expect(slider.accessibilityValueDescription() == "65 percent")
    #expect(slider.accessibilityPerformIncrement() && rig.level == 66)
    #expect(slider.accessibilityPerformDecrement() && rig.level == 65)
    slider.setAccessibilityValue(NSNumber(value: 40))
    #expect(rig.level == 40 && slider.accessibilityValueDescription() == "40 percent")
}

/// Whatever changes a level, the slider has to show it.
@MainActor
@Test func slidersShowChangesMadeElsewhere() async throws {
    let rig = try await SliderRig()
    defer { rig.close() }
    func shown() async throws -> String? {
        try await Task.sleep(for: .milliseconds(100))
        return rig.slider("Music to Microphone")?.accessibilityValueDescription()
    }
    rig.model.profiles.mix.setLevel(20, .music, .personal)
    #expect(try await shown() == "20 percent")
    let first = rig.model.profiles.selected
    rig.model.profiles.create("Second", copyCurrent: true)
    rig.model.profiles.mix.setLevel(80, .music, .personal)
    #expect(try await shown() == "80 percent")
    rig.model.profiles.select(first)
    #expect(try await shown() == "20 percent")
}

@MainActor
@Test func outputSlidersSetTheOutput() async throws {
    let rig = try await SliderRig()
    defer { rig.close() }
    let key = LevelKey.output(.personal)
    let start = rig.model.level(key)
    let slider = try #require(rig.sliders.first { $0.accessibilityLabel() == "Microphone output" })
    #expect(slider.accessibilityPerformIncrement() && slider.accessibilityPerformIncrement())
    #expect(rig.model.level(key) == start + 2)
    #expect(rig.model.profiles.mix.busMix(.personal).level == start + 2)
    #expect(slider.accessibilityValueDescription() == "\(start + 2) percent")
}

/// Dragging must stay cheap, but what an output says it carries leaves out sources at 0%.
@MainActor
@Test func onlyReachingZeroRedrawsTheWindow() async throws {
    let rig = try await SliderRig()
    defer { rig.close() }
    func redraws(settingLevel level: Int) -> Bool {
        let redrawn = Flag()
        withObservationTracking { _ = rig.model.profiles } onChange: { redrawn.isSet = true }
        rig.model.setLevel(level, for: .send(.music, .personal))
        return redrawn.isSet
    }
    #expect(!redraws(settingLevel: 64))
    #expect(redraws(settingLevel: 0))
    #expect(redraws(settingLevel: 10))
    #expect(!redraws(settingLevel: 90))
}

private final class Flag: @unchecked Sendable {
    var isSet = false
}

@MainActor
@Test func slidersFollowLightAndDark() async throws {
    let rig = try await SliderRig()
    defer { rig.close() }
    func colors(_ appearance: String) async throws -> [LevelSliderView.Colors] {
        rig.defaults.set(appearance, forKey: "appearance")
        try await Task.sleep(for: .milliseconds(300))
        return rig.sliders.compactMap(\.colors)
    }
    let light = try await colors("Light"), dark = try await colors("Dark")
    #expect(light.count == 11 && dark.count == 11)
    #expect(zip(light, dark).allSatisfy { $0.level != $1.level && $0.track != $1.track && $0.text != $1.text })
}

@MainActor
@Test func mutingDoesNotBringBackAnOldClipLight() {
    let store = MeterStore(hub: MeterHub())
    let bar = MeterBar(frame: NSRect(x: 0, y: 0, width: 104, height: 5))
    bar.follow(store, key: .output(.personal))
    bar.show(level: 2, elapsed: 0.033, now: 100)
    #expect(bar.isClipped)
    bar.show(level: 0.5, elapsed: 0.033, now: 102)
    #expect(!bar.isClipped)
    bar.follow(store, key: nil)
    #expect(!bar.isClipped)
    // Muted while it is lit.
    bar.follow(store, key: .output(.personal))
    bar.show(level: 2, elapsed: 0.033, now: 200)
    bar.follow(store, key: nil)
    #expect(!bar.isClipped)
}

/// A remote puts other speakers in the output while someone drags its slider. Their loudness is nobody's wish yet.
@MainActor
@Test func dragsEndWhenTheOutputBecomesAnother() async throws {
    let rig = try await SliderRig()
    defer { rig.close() }
    let slider = try #require(rig.slider("Music to Microphone"))
    try rig.press(slider)
    try rig.drag(slider, to: 0.2)
    let level = rig.level
    #expect((15 ... 25).contains(level))
    #expect(rig.model.perform(.setDevice(output: "personal", device: Device.display.id), in: rig.model.place) == nil)
    try await Task.sleep(for: .milliseconds(200))
    for position in [0.9, 1] {
        try rig.drag(slider, to: position)
    }
    #expect(rig.level == level)
    try rig.press(slider)
    try rig.drag(slider, to: 0.5)
    #expect(rig.level != level)
}

@MainActor
@Test func heldKeysStopWhenTheOutputBecomesAnother() async throws {
    let rig = try await SliderRig()
    defer { rig.close() }
    try rig.click(#require(rig.slider("Music to Microphone")))
    let start = rig.level
    try rig.press(NSRightArrowFunctionKey, 124)
    try rig.press(NSRightArrowFunctionKey, 124, isHeld: true)
    #expect(rig.level == start + 2)
    #expect(rig.model.perform(.setDevice(output: "personal", device: Device.display.id), in: rig.model.place) == nil)
    try await Task.sleep(for: .milliseconds(200))
    for _ in 1 ... 3 {
        try rig.press(NSRightArrowFunctionKey, 124, isHeld: true)
    }
    #expect(rig.level == start + 2)
    try rig.press(NSRightArrowFunctionKey, 124)
    #expect(rig.level == start + 3)
}
