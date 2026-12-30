import AppKit
import Foundation
@testable import MacMeeter
import MixerEngine
import SwiftUI
import Testing

/// Time the interface in a release build:
///
///     scripts/benchmark.sh
private let enabled = ProcessInfo.processInfo.environment["BENCHMARK"] != nil

@MainActor
@Suite(.serialized, .enabled(if: enabled))
struct InterfaceBenchmarks {
    /// One step of a slider drag: the mouse event, the new layout and the drawing.
    @Test(arguments: [5, 21])
    func sliderDragStep(sources: Int) async throws {
        let rig = try BenchmarkRig(sources: sources)
        defer { rig.close() }
        try await Task.sleep(for: .milliseconds(500))
        try rig.mouse(.leftMouseDown, at: 330)
        var times: [Double] = []
        for step in 0 ..< 400 {
            let start = ContinuousClock.now
            try rig.mouse(.leftMouseDragged, at: 300 + CGFloat(step % 80))
            rig.draw()
            times.append((ContinuousClock.now - start).milliseconds)
            if step % 20 == 0 { try await Task.sleep(for: .milliseconds(1)) }
        }
        try rig.mouse(.leftMouseUp, at: 330)
        report("slider-drag-step-\(sources)-sources", times, "ms")
    }

    @Test func compileRoutePlan() {
        let mix = BenchmarkRig.mix(sources: 21)
        let times = (0 ..< 2000).map { _ in
            let start = ContinuousClock.now
            let plan = mix.routePlan
            let elapsed = (ContinuousClock.now - start).milliseconds * 1000
            precondition(plan.sources.count == 21)
            return elapsed
        }
        report("compile-route-plan-21-sources", times, "µs")
    }

    @Test func saveProfiles() throws {
        let suite = "MacMeeterTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ProfileStore(defaults: defaults, preview: nil)
        var profiles = Profiles(starting: Profile("One", mix: BenchmarkRig.mix(sources: 21)))
        for index in 2 ... 5 {
            profiles.create("Profile \(index)", copyCurrent: true)
        }
        let times = (0 ..< 200).map { _ in
            let start = ContinuousClock.now
            store.save(profiles)
            return (ContinuousClock.now - start).milliseconds
        }
        report("save-5-profiles-21-sources", times, "ms")
    }

    @Test func drawLiveMeters() {
        let hub = MeterHub()
        let store = MeterStore(hub: hub)
        let bars = (0 ..< 26).map { index in
            let bar = MeterBar(frame: NSRect(x: 0, y: 0, width: 104, height: 5))
            bar.follow(store, key: .source(.app("app-\(index)")))
            return bar
        }
        let times = (0 ..< 5000).map { step in
            let start = ContinuousClock.now
            for (index, bar) in bars.enumerated() {
                bar.show(level: Double((step + index) % 20) / 20, elapsed: 0.033, now: Double(step))
            }
            return (ContinuousClock.now - start).milliseconds * 1000
        }
        report("update-26-meters", times, "µs")
    }

    @Test func openWindow() throws {
        var times: [Double] = []
        for _ in 0 ..< 15 {
            let start = ContinuousClock.now
            let rig = try BenchmarkRig(sources: 21)
            rig.draw()
            times.append((ContinuousClock.now - start).milliseconds)
            rig.close()
        }
        report("open-window-21-sources", times, "ms")
    }
}

private func report(_ name: String, _ times: [Double], _ unit: String) {
    let sorted = times.sorted()
    func at(_ fraction: Double) -> Double {
        sorted[min(sorted.count - 1, Int(Double(sorted.count) * fraction))]
    }
    print("BENCHMARK \(name): median \(at(0.5).formatted(.number.precision(.fractionLength(3)))) \(unit), "
        + "p95 \(at(0.95).formatted(.number.precision(.fractionLength(3)))) \(unit), n \(times.count)")
}

private extension Duration {
    var milliseconds: Double {
        Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15
    }
}

private final class SilentEngine: EngineControl {
    func apply(_: RoutePlan?, endpoints _: [Endpoint]?) {}
    func retry() {}
    func reconnect(_: String) {}
    func setBufferFrames(_: Int) {}
    func shutDown(timeout _: Double) {}
}

@MainActor
private struct BenchmarkRig {
    let suite = "MacMeeterTests." + UUID().uuidString
    let window: NSWindow
    let model: MixerModel

    static func mix(sources: Int) -> Mix {
        var mix = Mix(hardware: .fixture)
        mix.configureVirtual(.virtual("b"), name: "Second mic")
        for index in 0 ..< sources {
            let app = AppInfo(bundleID: "benchmark.\(index)", name: "App \(index)")
            mix.add(app)
            mix.setEnabled(true, .app(app.bundleID), .virtualMic)
        }
        return mix
    }

    init(sources: Int) throws {
        let store = try ProfileStore(defaults: #require(UserDefaults(suiteName: suite)), preview: nil)
        store.save(Profiles(starting: Profile("Benchmark", mix: Self.mix(sources: sources))))
        model = MixerModel(store: store, readHardware: { .fixture }, center: NotificationCenter())
        model.attach(SilentEngine())
        window = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: 1200, height: 640), styleMask: [.borderless],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: MixerView(model: model).frame(width: 1200, height: 640))
        window.orderFrontRegardless()
    }

    func mouse(_ type: NSEvent.EventType, at position: CGFloat) throws {
        try window.sendEvent(#require(NSEvent.mouseEvent(
            with: type, location: NSPoint(x: position, y: 640 - 226), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0,
            clickCount: 1, pressure: 1
        )))
    }

    func draw() {
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
    }

    func close() {
        window.orderOut(nil)
        window.contentView = nil
        UserDefaults().removePersistentDomain(forName: suite)
    }
}
