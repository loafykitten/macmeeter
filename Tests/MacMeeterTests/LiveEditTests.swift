import AppKit
import Foundation
@testable import MacMeeter
import SwiftUI
import Testing

@MainActor
@Test func uiEditFollowedImmediatelyByTerminateIsSaved() async throws {
    let suite = "MacMeeterTests." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let center = NotificationCenter()

    var initial = Profiles.demo(hardware: .fixture)
    initial.mix.configureVirtual(.virtual("b"), name: "Second mic")
    ProfileStore(defaults: defaults, preview: nil).save(initial)

    let host = HostedMixer(defaults: defaults, center: center)
    defer { host.close() }
    try? await Task.sleep(for: .milliseconds(300))

    // Drag Music -> Output 1 slider, then immediately post willTerminate before any redraw or sleep.
    try host.mouse(.leftMouseDown, at: CGPoint(x: 369, y: 226))
    try host.mouse(.leftMouseDragged, at: CGPoint(x: 300, y: 226))
    center.post(name: NSApplication.willTerminateNotification, object: nil)
    try host.mouse(.leftMouseUp, at: CGPoint(x: 300, y: 226))

    let saved = try #require(savedLevel(in: defaults))
    #expect(saved < 50)
}

@MainActor
@Test func savesTheLatestEditOnceEditingPauses() async throws {
    let suite = "MacMeeterTests." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let saver = ProfileSaver(
        store: ProfileStore(defaults: defaults, preview: nil), delay: .milliseconds(50), maxDelay: .seconds(60),
        center: NotificationCenter()
    )
    for level in [10, 20] {
        saver.schedule(profiles(level: level))
        #expect(savedLevel(in: defaults) == nil)
    }
    #expect(await eventually { savedLevel(in: defaults) != nil })
    #expect(savedLevel(in: defaults) == 20)
}

@MainActor
@Test func continuousEditsStillSaveWithinTheCap() async throws {
    let suite = "MacMeeterTests." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let saver = ProfileSaver(
        store: ProfileStore(defaults: defaults, preview: nil), delay: .seconds(60), maxDelay: .milliseconds(200),
        center: NotificationCenter()
    )
    #expect(await eventually {
        saver.schedule(profiles(level: 10))
        return savedLevel(in: defaults) == 10
    })
}

@MainActor
@Test func lifecycleEventsSaveImmediately() throws {
    let suite = "MacMeeterTests." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let center = NotificationCenter()
    let saver = ProfileSaver(
        store: ProfileStore(defaults: defaults, preview: nil),
        delay: .seconds(60),
        maxDelay: .seconds(60),
        center: center
    )
    let events = [
        NSApplication.willTerminateNotification,
        NSApplication.willResignActiveNotification,
        NSWindow.willCloseNotification
    ]
    for (level, event) in events.enumerated() {
        saver.schedule(profiles(level: level))
        #expect(savedLevel(in: defaults) != level)
        center.post(name: event, object: nil)
        #expect(savedLevel(in: defaults) == level)
    }
}

private func profiles(level: Int) -> Profiles {
    var profiles = Profiles.demo(hardware: .fixture)
    profiles.mix.setLevel(level, .music, .personal)
    return profiles
}

/// Nil until something has been saved.
private func savedLevel(in defaults: UserDefaults) -> Int? {
    guard defaults.data(forKey: ProfileStore.key) != nil else { return nil }
    return ProfileStore(defaults: defaults, preview: nil).load(hardware: .fixture).profiles.mix.send(.music, .personal)
        .level
}

@MainActor
private func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0 ..< 250 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return false
}

@MainActor
private final class HostedMixer {
    let window: NSWindow

    init(defaults: UserDefaults, center: NotificationCenter) {
        _ = NSApplication.shared
        window = NSWindow(
            contentRect: NSRect(x: -6000, y: -6000, width: 1200, height: 640),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: MixerView(model: MixerModel(
                store: ProfileStore(defaults: defaults, preview: nil), demo: true, readHardware: { .fixture },
                center: center
            )).frame(width: 1200, height: 640)
        )
        window.orderFrontRegardless()
    }

    func mouse(_ type: NSEvent.EventType, at point: CGPoint) throws {
        let event = try #require(NSEvent.mouseEvent(
            with: type,
            location: NSPoint(x: point.x, y: 640 - point.y),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        window.sendEvent(event)
    }

    func close() {
        window.orderOut(nil)
        window.contentView = nil
    }
}

@MainActor
@Test func twoLevelChangesBeforeRedrawReadLiveModel() async throws {
    // Direct check on SendView's live level binding without rebuilding the view between edits.
    var mix = Mix.demo(using: .fixture)
    let liveMix = LiveMix(get: { mix }, update: { $0(&mix) })
    let source = SourceState(source: .music, mix: mix, animate: false)
    let state = SendState(source: source, bus: .personal, mix: mix, compact: false)
    let binding = SendView(state: state, liveMix: liveMix) {}.levelBinding
    #expect(binding.wrappedValue == 65)
    binding.wrappedValue += 1
    binding.wrappedValue += 1
    #expect(mix.send(.music, .personal).level == 67)
    binding.wrappedValue = 65
    #expect(mix.send(.music, .personal).level == 65)

    // End-to-end UI check: two drags (away and back) in MixerView before any redraw.
    let suite = "MacMeeterTests." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let center = NotificationCenter()

    var initial = Profiles.demo(hardware: .fixture)
    initial.mix.configureVirtual(.virtual("b"), name: "Second mic")
    ProfileStore(defaults: defaults, preview: nil).save(initial)

    let host = HostedMixer(defaults: defaults, center: center)
    defer { host.close() }
    try? await Task.sleep(for: .milliseconds(300))

    try host.mouse(.leftMouseDown, at: CGPoint(x: 369, y: 226))
    try host.mouse(.leftMouseDragged, at: CGPoint(x: 300, y: 226))
    center.post(name: NSApplication.willTerminateNotification, object: nil)
    let away = try #require(savedLevel(in: defaults))
    #expect(away < 50)
    try host.mouse(.leftMouseDragged, at: CGPoint(x: 369, y: 226))
    center.post(name: NSApplication.willTerminateNotification, object: nil)
    try host.mouse(.leftMouseUp, at: CGPoint(x: 369, y: 226))

    let back = try #require(savedLevel(in: defaults))
    #expect(back > 50)
}

@MainActor
@Test func outputLevelBindingReadsLiveModelBeforeRedraw() {
    var mix = Mix.demo(using: .fixture)
    let liveMix = LiveMix(get: { mix }, update: { $0(&mix) })
    let state = OutputState(bus: .personal, mix: mix, animate: true, compact: false)
    let binding = OutputView(state: state, liveMix: liveMix) {}.levelBinding
    #expect(binding.wrappedValue == 85)
    binding.wrappedValue += 1
    binding.wrappedValue += 1
    #expect(mix.busMix(.personal).level == 87)
    binding.wrappedValue = 85
    #expect(mix.busMix(.personal).level == 85)
}
