import AudioSimulation
import CoreAudio
@testable import MixerEngine
import MixerKernel
import Testing

@Test func threeOutputsAndFourSourcesStayIndependent() {
    let rig = Rig()
    let sources = [app("music"), app("chat"), input("mic"), input("line", .mono(5))]
    rig.engine.apply(RoutePlan(sources: sources, outputs: [
        output(desk, ["music": 0.8, "chat": 0.2]),
        output(room, gain: 0.5, ["music": 0.5, "line": 0.6]),
        output(headset, ["chat": 0.9]),
        output(stream, ["mic": 1, "music": 0.1])
    ]))
    rig.run(6)
    #expect(rig.hears(desk, 1000, at: 0.4) && rig.hears(desk, 1500, at: 0.1) && rig.hears(desk, 400, at: 0))
    #expect(rig.hears(room, 1000, at: 0.125) && rig.hears(room, 600, at: 0.15) && rig.hears(room, 1500, at: 0))
    #expect(rig.hears(headset, 1500, at: 0.45) && rig.hears(headset, 1000, at: 0))
    #expect(rig.hears(stream, 400, at: 0.5) && rig.hears(stream, 1000, at: 0.05) && rig.hears(stream, 1500, at: 0))
    #expect(!rig.mac.playsDirectly(10) && !rig.mac.playsDirectly(20))
    #expect(rig.engine.status.sources.values.allSatisfy { $0 == .running })
    #expect(rig.engine.status.outputs.values.allSatisfy { $0 == .running })
}

@Test func changingOneRouteLeavesTheOthersUntouched() throws {
    let rig = Rig()
    // A steady level makes any interruption visible.
    rig.mac.apps[10]?.signal = { _, _ in 0.25 }
    let sources = [app("music"), app("chat"), input("mic")]
    func plan(_ chat: Float?, mic: Bool, roomToo: Bool) -> RoutePlan {
        RoutePlan(sources: sources, outputs: [output(desk, ["music": 1])] + (roomToo ? [
            output(room, ["chat": chat, "mic": mic ? 1 : nil].compactMapValues(\.self))
        ] : []))
    }
    rig.engine.apply(plan(0.5, mic: false, roomToo: true))
    rig.run(3)
    let unmoved = { rig.mac.players[desk]!.left.allSatisfy { abs($0 - 0.25) < 0.0001 } }
    rig.mac.forget()
    rig.engine.apply(plan(1, mic: true, roomToo: true))
    rig.run(1)
    rig.engine.apply(plan(nil, mic: false, roomToo: true))
    rig.run(1)
    rig.engine.apply(plan(nil, mic: false, roomToo: false))
    rig.run(1)
    rig.mac.apps[20] = nil
    rig.engine.refresh()
    rig.run(1)
    #expect(rig.mac.players[room] == nil)
    #expect(unmoved())
    #expect(try #require(rig.mac.players[desk]?.left.count) > 180_000)
    #expect(rig.engine.statistics(output: desk)?.routes.first?.send.starts == 1)
}

@Test func unpluggedOutputStaysSilentAndComesBack() throws {
    let rig = Rig()
    let plan = RoutePlan(sources: [app("music")], outputs: [output(desk, ["music": 0.5]), output(room, ["music": 1])])
    rig.engine.apply(plan)
    rig.run(3)
    rig.mac.forget()
    let device = rig.mac.outputDevices.removeValue(forKey: desk)
    rig.engine.refresh()
    rig.run(3)
    #expect(rig.engine.status.outputs["\(desk)"] == .disconnected)
    // Not sent anywhere else, and not handed back to the default speakers.
    #expect(!rig.mac.playsDirectly(10))
    #expect(rig.hears(room, 1000, at: 0.5))
    #expect(try largestStep(#require(rig.mac.players[room]?.left)) < 0.072)
    rig.mac.outputDevices[desk] = device
    rig.engine.refresh()
    rig.run(3)
    #expect(rig.engine.status.outputs["\(desk)"] == .running)
    #expect(rig.hears(desk, 1000, at: 0.25))
}

@Test func appsKeepPlayingNormallyUntilCaptureIsProven() throws {
    let rig = Rig()
    rig.mac.captureWorks = false
    rig.mac.apps[20]?.isPlaying = false
    rig.engine.apply(RoutePlan(sources: [app("music"), app("chat")], outputs: [output(desk, ["music": 1, "chat": 1])]))
    rig.run(1)
    #expect(rig.engine.status.sources["music"] == .waiting)
    rig.run(4)
    // Denied: still heard directly, never through the mixer as well, and told apart from an app that is just quiet.
    #expect(rig.mac.playsDirectly(10))
    #expect(try peak(#require(rig.mac.players[desk]?.left)) == 0)
    #expect(rig.engine.status.sources == ["music": .noSignal, "chat": .waiting])
    rig.mac.captureWorks = true
    rig.run(2)
    #expect(!rig.mac.playsDirectly(10))
    #expect(rig.hears(desk, 1000, at: 0.5))
    #expect(rig.engine.status.sources["music"] == .running)
}

@Test func firstSoundIsHandedOverOnce() throws {
    let rig = Rig()
    rig.mac.apps[10]?.isPlaying = false
    rig.engine.apply(RoutePlan(sources: [app("music")], outputs: [output(desk, ["music": 1])]))
    rig.run(2)
    rig.mac.apps[10]?.isPlaying = true
    var handedOver = 0.0
    var both = 0
    for step in 0 ..< 400 {
        rig.mac.forget()
        rig.run(0.0125)
        let direct = rig.mac.playsDirectly(10)
        let mixed = try peak(#require(rig.mac.players[desk]?.left)) > 0.001
        if direct, mixed { both += 1 }
        if direct { handedOver = Double(step + 1) * 0.0125 }
    }
    #expect(both == 0)
    #expect(handedOver < 0.1)
    #expect(!rig.mac.playsDirectly(10))
    #expect(rig.hears(desk, 1000, at: 0.5) || rig.mac.players[desk]!.left.count < 48000)
}

@Test func relaunchedAppsAndNewHelpersAreCapturedBeforeTheyAreHeard() throws {
    let rig = Rig()
    rig.engine.apply(RoutePlan(sources: [app("music")], outputs: [output(desk, ["music": 0.5])]))
    rig.run(2)
    let music = try #require(rig.mac.apps[10])
    rig.mac.apps[10] = nil
    rig.engine.refresh()
    #expect(rig.engine.status.sources["music"] == .notRunning)
    rig.run(1)
    rig.mac.apps[11] = music
    rig.engine.refresh()
    #expect(!rig.mac.playsDirectly(11))
    rig.run(2)
    #expect(rig.hears(desk, 1000, at: 0.25))
    // A second process of the same app joins without disturbing the first.
    rig.mac.forget()
    rig.mac.apps[12] = SimulatedMac.App("music", signal: tone(2000, 0.5))
    rig.engine.refresh()
    #expect(!rig.mac.playsDirectly(12))
    rig.run(2)
    #expect(rig.mac.log == ["tap [12] muting: true"])
    #expect(rig.hears(desk, 1000, at: 0.25) && rig.hears(desk, 2000, at: 0.25))
}

@Test func anotherCopyOfAnAppNeedsReview() {
    let rig = Rig()
    rig.engine.apply(RoutePlan(sources: [app("music")], outputs: [output(desk, ["music": 1])]))
    rig.run(2)
    rig.mac.apps[30] = SimulatedMac.App("music", copy: "/Beta", signal: tone(2000))
    rig.engine.refresh()
    rig.run(1)
    #expect(rig.engine.status.sources["music"] == .severalCopies(2))
    #expect(rig.mac.playsDirectly(10) && rig.mac.playsDirectly(30))
    rig.engine.apply(RoutePlan(sources: [app("music", everyCopy: true)], outputs: [output(desk, ["music": 1])]))
    rig.run(2)
    #expect(!rig.mac.playsDirectly(10) && !rig.mac.playsDirectly(30))
    #expect(rig.hears(desk, 1000, at: 0.5) && rig.hears(desk, 2000, at: 0.5))
}

@Test func microphonesOpenOnlyWhenSomethingCanHearThem() {
    let rig = Rig()
    let sources = [input("mic"), input("line")]
    rig.engine.apply(RoutePlan(sources: sources, outputs: [output(desk, [:]), output(stream, [:])]))
    rig.run(1)
    #expect(rig.mac.openInputs.isEmpty)
    #expect(rig.engine.status.sources["mic"] == .idle)
    rig.engine.apply(RoutePlan(sources: sources, outputs: [output(desk, [:]), output(stream, ["mic": 1])]))
    #expect(rig.mac.openInputs == ["mic"])
    rig.mac.outputDevices[stream] = nil
    rig.engine.refresh()
    #expect(rig.mac.openInputs.isEmpty)
    rig.mac.microphoneAllowed = false
    rig.mac.outputDevices[stream] = .init()
    rig.engine.refresh()
    #expect(rig.mac.openInputs.isEmpty)
    #expect(rig.engine.status.sources["mic"] == .needsMicrophoneAccess)
}

@Test func devicesOpenOnlyWhenSomethingCanUseThem() {
    let rig = Rig()
    rig.engine.apply(RoutePlan(sources: [app("music"), app("closed"), input("mic")], outputs: [
        output(desk, [:]), output(room, ["closed": 1]), output(headset, ["music": 1])
    ]))
    rig.run(1)
    #expect(Set(rig.mac.players.keys) == [headset])
    #expect(rig.engine.status.outputs == ["\(desk)": .idle, "\(room)": .idle, "\(headset)": .running])
    // Captured, but sent nowhere open yet: the app that is running stays off its own output.
    #expect(!rig.mac.playsDirectly(10))
    rig.mac.apps[40] = SimulatedMac.App("closed", signal: tone(700, 0.5))
    rig.engine.refresh()
    rig.run(2)
    #expect(rig.hears(room, 700, at: 0.5))
    rig.mac.apps[40] = nil
    rig.engine.refresh()
    #expect(Set(rig.mac.players.keys) == [headset])
}

@Test func failedOutputNeverOpensAMicrophone() {
    let rig = Rig()
    rig.mac.failing = ["\(stream)"]
    rig.engine.apply(RoutePlan(sources: [input("mic"), app("music")],
                               outputs: [output(stream, ["mic": 1]), output(desk, ["music": 1])]))
    rig.run(3)
    #expect(rig.mac.openInputs.isEmpty)
    #expect(rig.engine.status.outputs["\(stream)"] == .failed("The output would not open."))
    #expect(rig.hears(desk, 1000, at: 0.5))
    rig.mac.failing = []
    rig.engine.refresh()
    #expect(rig.mac.openInputs == ["mic"])
    #expect(rig.engine.status.outputs["\(stream)"] == .running)
}
