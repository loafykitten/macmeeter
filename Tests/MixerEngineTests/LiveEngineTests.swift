import AudioSimulation
import Foundation
@testable import MixerEngine
import MixerKernel
import Testing

// The real queue, with simulated devices. No audio is opened.

/// Everything here runs on the engine's queue, or while it is idle.
private final class LiveRig: @unchecked Sendable {
    let mac: SimulatedMac
    let live: LiveEngine

    init() {
        let mac = Rig().mac
        self.mac = mac
        live = LiveEngine(bufferFrames: 512, backend: { _ in mac }, onReport: { _ in })
    }

    func apply(_ plan: RoutePlan?, thenRun seconds: Double = 0) {
        live.apply(plan, endpoints: nil)
        live.onQueue { _ in mac.wait(seconds) }
    }

    /// What an output has played of the microphone since it was last forgotten.
    func heard(on destination: RoutePlan.Destination) -> Float {
        live.onQueue { _ in peak(mac.players[destination]?.left ?? []) }
    }
}

private func call(_ microphone: Float?, on channels: InputChannels = .mono(0), with apps: [String] = []) -> RoutePlan {
    RoutePlan(sources: [input("mic", channels)] + apps.map { app($0) },
              outputs: [output(stream, microphone.map { ["mic": $0] } ?? [:]),
                        output(desk, Dictionary(uniqueKeysWithValues: apps.map { ($0, 1) }))])
}

/// Opening an app can wait for a permission prompt, for as long as nobody answers it.
@Test func muteWorksWhileTheEngineIsBusy() {
    for hush in [call(0, with: ["music"]), call(nil, with: ["music"]), RoutePlan(), nil] {
        let rig = LiveRig()
        rig.apply(call(1), thenRun: 1)
        #expect(rig.heard(on: stream) > 0.49)
        nonisolated(unsafe) var whileMuted: Float = 1, afterwards: Float = 0, turnedUp: Float = 1
        rig.mac.whileOpeningTap = { [unowned rig] in
            rig.mac.whileOpeningTap = {}
            func listen(_ plan: RoutePlan?) -> Float {
                rig.live.apply(plan, endpoints: nil)
                // The fade, and what is still in the limiter.
                rig.mac.wait(0.03)
                rig.mac.players[stream]?.forget()
                rig.mac.wait(1)
                return peak(rig.mac.players[stream]?.left ?? [])
            }
            whileMuted = listen(hush)
            afterwards = listen(call(1, with: ["music"]))
            turnedUp = listen(call(0.5, with: ["music"]))
        }
        // The tap for this app opens slowly.
        rig.apply(call(1, with: ["music"]))
        #expect(whileMuted == 0 && afterwards > 0.49 && abs(turnedUp - 0.25) < 0.01)
        rig.apply(call(1, with: ["music"]), thenRun: 1)
        #expect(rig.live.onQueue { $0.status.sources["mic"] } == .running)
    }
}

/// The engine goes on with the older plan until it is done, and sets every level that one names.
@Test func olderPlansCannotUndoAMute() {
    let rig = LiveRig()
    rig.apply(call(0.5), thenRun: 1)
    nonisolated(unsafe) var opened = 0, whileMuted: Float = 1
    rig.mac.whileOpeningTap = { [unowned rig] in
        opened += 1
        if opened == 1 { rig.live.apply(call(0, with: ["music", "chat"]), endpoints: nil) }
        guard opened == 2 else { return }
        // The first tap was connected just now, and the older plan turns the microphone up at the same time.
        rig.mac.wait(0.03)
        rig.mac.players[stream]?.forget()
        rig.mac.wait(1)
        whileMuted = peak(rig.mac.players[stream]?.left ?? [])
    }
    rig.apply(call(1, with: ["music", "chat"]))
    #expect(opened >= 2 && whileMuted == 0)
}

/// The number and the level are the same, but it is another microphone now.
@Test func anotherChannelIsNotTheSameSource() {
    let rig = LiveRig()
    rig.mac.inputDevices["mic"]?.channels = 2
    let layout = ["", ""]
    func plan(_ channel: Int, with apps: [String] = []) -> RoutePlan {
        let source = RoutePlan.Source(id: "mic", kind: .input(uid: "mic", channels: .mono(channel), layout: layout))
        let plan = call(1, with: apps)
        return RoutePlan(sources: [source] + apps.map { app($0) }, outputs: plan.outputs)
    }
    rig.apply(plan(0), thenRun: 1)
    #expect(rig.heard(on: stream) > 0.49)
    nonisolated(unsafe) var meanwhile: Float = 1
    rig.mac.whileOpeningTap = { [unowned rig] in
        rig.mac.whileOpeningTap = {}
        rig.live.apply(plan(1, with: ["music"]), endpoints: nil)
        rig.mac.wait(0.03)
        rig.mac.players[stream]?.forget()
        rig.mac.wait(1)
        meanwhile = peak(rig.mac.players[stream]?.left ?? [])
    }
    rig.apply(plan(0, with: ["music"]))
    #expect(meanwhile == 0)
}

@Test func refusedPlanLeavesLevelsAlone() {
    let rig = LiveRig()
    rig.apply(call(1), thenRun: 1)
    let bad = RoutePlan(sources: [], outputs: [output(stream, ["mic": 0])])
    #expect(bad.problem != nil)
    rig.apply(bad)
    rig.live.onQueue { _ in
        rig.mac.players[stream]?.forget()
        rig.mac.wait(1)
    }
    #expect(rig.heard(on: stream) > 0.49)
}

/// Both arrive while the engine is busy, so only one of them can be waiting.
@Test func refusedPlanDoesNotReplaceAGoodOne() {
    let rig = LiveRig()
    rig.apply(call(1), thenRun: 1)
    rig.mac.whileOpeningTap = { [unowned rig] in
        rig.mac.whileOpeningTap = {}
        rig.live.apply(call(0, with: ["music"]), endpoints: nil)
        rig.live.apply(call(2, with: ["music"]), endpoints: nil)
    }
    rig.apply(call(1, with: ["music"]), thenRun: 0.1)
    #expect(rig.live.onQueue { $0.plan } == call(0, with: ["music"]))
    #expect(rig.live.onQueue { $0.status.refusal } != nil)
    rig.apply(call(0.5, with: ["music"]), thenRun: 0.5)
    rig.live.onQueue { _ in
        rig.mac.players[stream]?.forget()
        rig.mac.wait(1)
    }
    #expect(abs(rig.heard(on: stream) - 0.25) < 0.01)
    #expect(rig.live.onQueue { $0.status.refusal } == nil)
}

@Test func changedDevicesAreReported() {
    let mac = Rig().mac
    nonisolated(unsafe) var changes = 0
    let live = LiveEngine(bufferFrames: 512, backend: { _ in mac }, onReport: { changes = $0.deviceChanges })
    live.apply(call(1), endpoints: nil)
    live.onQueue { _ in
        mac.wait(1)
        // Everything open on the device hears of it.
        (0 ..< 5).forEach { _ in mac.onChange() }
    }
    #expect(live.onQueue { _ in changes } == 1)
    live.onQueue { _ in mac.onChange() }
    #expect(live.onQueue { _ in changes } == 2)
}

@Test func laterPlanTakesTheRefusalBack() {
    let rig = LiveRig()
    rig.apply(call(1), thenRun: 1)
    rig.mac.whileOpeningTap = { [unowned rig] in
        rig.mac.whileOpeningTap = {}
        for level: Float in [0, 2, 0.5] {
            rig.live.apply(call(level, with: ["music"]), endpoints: nil)
        }
    }
    rig.apply(call(1, with: ["music"]), thenRun: 0.1)
    #expect(rig.live.onQueue { $0.plan } == call(0.5, with: ["music"]))
    #expect(rig.live.onQueue { $0.status.refusal } == nil)
}
