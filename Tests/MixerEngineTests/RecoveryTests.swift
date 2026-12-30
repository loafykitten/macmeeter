import AudioSimulation
import CoreAudio
@testable import MixerEngine
import MixerKernel
import Testing

@Test func refusedPlanLeavesTheLastMixPlaying() throws {
    let rig = Rig()
    let good = RoutePlan(sources: [app("music"), input("mic")], outputs: [output(desk, ["music": 1])])
    rig.engine.apply(good)
    rig.run(3)
    rig.mac.forget()
    let fourth = RoutePlan.Destination.device(uid: "fourth")
    let bad = [
        RoutePlan(sources: good.sources, outputs: [desk, room, headset, fourth].map { output($0, ["mic": 1]) }),
        RoutePlan(sources: good.sources, outputs: [output(desk, ["mic": 1, "ghost": 1])]),
        RoutePlan(sources: good.sources, outputs: [output(desk, ["mic": .nan])]),
        RoutePlan(sources: good.sources, outputs: [output(desk, ["mic": 2])]),
        RoutePlan(sources: good.sources + good.sources, outputs: [output(desk, ["mic": 1])]),
        RoutePlan(sources: good.sources, outputs: [
            RoutePlan.Output(id: "a", destination: desk, gain: 1, sends: [.init(source: "mic", gain: 1)]),
            RoutePlan.Output(id: "b", destination: desk, gain: 1, sends: [])
        ]),
        RoutePlan(sources: good.sources, outputs: [
            RoutePlan.Output(
                id: "a",
                destination: desk,
                gain: 1,
                excluded: ["mic"],
                sends: [.init(source: "mic", gain: 1)]
            )
        ])
    ]
    for plan in bad {
        rig.engine.apply(plan)
        #expect(rig.engine.status.refusal != nil)
    }
    rig.run(1)
    #expect(rig.mac.openInputs.isEmpty && rig.mac.log.isEmpty)
    #expect(try largestStep(#require(rig.mac.players[desk]?.left)) < 0.066)
    rig.engine.apply(good)
    #expect(rig.engine.status.refusal == nil)
}

@Test func switchingProfilesNeverLeaksAMicrophoneIntoTheNewMix() throws {
    let rig = Rig()
    let sources = [app("music"), input("mic")]
    let first = RoutePlan(sources: sources, outputs: [output(desk, ["music": 1]), output(stream, ["mic": 1])])
    let second = RoutePlan(sources: sources, outputs: [output(desk, ["music": 0.5]), output(stream, ["music": 1])])
    rig.engine.apply(first)
    rig.run(3)
    rig.mac.forget()
    rig.engine.apply(second)
    let fade = try #require(rig.mac.players[stream]?.left.count)
    rig.run(3)
    let after = rig.mac.players[stream]!.left.dropFirst(fade + 48)
    #expect(measure(after, frequency: 400, rate: 48000).amplitude < 0.002)
    #expect(rig.mac.openInputs.isEmpty)
    // The app stayed captured throughout, and neither device was reopened.
    #expect(!rig.mac.log.contains { $0.hasPrefix("tap") || $0.hasPrefix("open") })
    #expect(rig.hears(desk, 1000, at: 0.25) && rig.hears(stream, 1000, at: 0.5))
}

@Test func stoppingHandsEveryAppBack() {
    let rig = Rig()
    rig.engine.apply(RoutePlan(sources: [app("music"), app("chat"), input("mic")],
                               outputs: [output(desk, ["music": 1, "mic": 1]), output(room, ["chat": 1])]))
    rig.run(3)
    rig.mac.forget()
    let players = rig.mac.players
    rig.engine.stop()
    #expect(rig.mac.playsDirectly(10) && rig.mac.playsDirectly(20))
    #expect(rig.mac.openInputs.isEmpty && rig.mac.players.isEmpty)
    #expect(players[desk]?.left.last.map { abs($0) < 0.001 } == true)
    #expect(!rig.engine.status.isMixing && rig.engine.status.sources.isEmpty)
    #expect(rig.engine.meters.take() == MeterHub.Levels())
    rig.mac.wait(1)
    rig.engine.tick()
    #expect(rig.mac.players.isEmpty)
}

@Test func tapThatGoesSilentIsRebuiltButNotForever() {
    let rig = Rig()
    rig.engine.apply(RoutePlan(sources: [app("music")], outputs: [output(desk, ["music": 1])]))
    rig.run(35)
    rig.mac.forget()
    rig.mac.tapsAreStuck = true
    rig.run(7)
    #expect(rig.mac.log.isEmpty)
    rig.run(120)
    #expect(rig.mac.log.count { $0.hasPrefix("tap") } == 3)
    #expect(!rig.mac.playsDirectly(10))
    rig.mac.tapsAreStuck = false
    rig.run(10)
}

@Test func quietAppsAreLeftAlone() {
    let rig = Rig()
    rig.engine.apply(RoutePlan(sources: [app("music")], outputs: [output(desk, ["music": 1])]))
    rig.run(35)
    rig.mac.forget()
    rig.mac.apps[10]?.isPlaying = false
    rig.run(60)
    #expect(rig.mac.log.isEmpty)
    rig.mac.apps[10]?.isPlaying = true
    rig.run(3)
    #expect(rig.mac.log.isEmpty)
    #expect(rig.hears(desk, 1000, at: 0.5))
}

@Test func deviceThatStopsCallingBackIsReopened() throws {
    let rig = Rig()
    rig.engine.apply(RoutePlan(
        sources: [app("music")],
        outputs: [output(desk, ["music": 1]), output(room, ["music": 1])]
    ))
    rig.run(3)
    rig.mac.forget()
    try rig.mac.simulation.remove(#require(rig.mac.players[desk]))
    rig.run(6)
    #expect(rig.mac.log == ["close \(desk)", "open \(desk)"])
    rig.run(2)
    #expect(rig.hears(desk, 1000, at: 0.5))
}

@Test func audioServerRestartStartsOver() {
    let rig = Rig()
    rig.engine.apply(RoutePlan(sources: [app("music")], outputs: [output(desk, ["music": 1])]))
    rig.run(3)
    rig.mac.forget()
    rig.engine.reset()
    #expect(rig.mac.log.contains("tap [10] muting: false"))
    rig.run(3)
    #expect(rig.hears(desk, 1000, at: 0.5))
}

@Test func metersReadBeforeSendsAndAfterTheOutputLevel() {
    let rig = Rig()
    rig.engine.apply(RoutePlan(sources: [app("music")], outputs: [output(desk, gain: 0.5, ["music": 0.5])]))
    rig.run(3)
    _ = rig.engine.meters.take()
    rig.run(1)
    let levels = rig.engine.meters.take()
    #expect(abs((levels.sources["music"] ?? 0) - 0.5) < 0.001)
    #expect(abs((levels.outputs["\(desk)"] ?? 0) - 0.125) < 0.001)
}

@Test func manyInputsHaveNoFixedLimit() throws {
    let rig = Rig()
    let names = (0 ..< 40).map { "input-\($0)" }
    for name in names {
        rig.mac.inputDevices[name] = .init { _, _ in 0.01 }
    }
    rig.engine.apply(RoutePlan(sources: names.map { input($0) },
                               outputs: [output(desk, Dictionary(uniqueKeysWithValues: names.map { ($0, Float(1)) }))]))
    rig.run(3)
    #expect(try abs((#require(rig.mac.players[desk]?.left.last) ?? 0) - 0.4) < 0.001)
}
