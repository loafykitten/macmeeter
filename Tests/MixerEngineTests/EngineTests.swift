import AudioSimulation
import CoreAudio
@testable import MixerEngine
import MixerKernel
import Testing

private let desk = RoutePlan.Destination.device(uid: "desk")
private let room = RoutePlan.Destination.device(uid: "room")
private let headset = RoutePlan.Destination.device(uid: "headset")
private let stream = RoutePlan.Destination.endpoint(id: "stream")

private func app(_ id: String, everyCopy: Bool = false) -> RoutePlan.Source {
    RoutePlan.Source(id: id, kind: .app(bundleID: id, everyCopy: everyCopy))
}

private func input(_ id: String, _ channels: InputChannels = .mono(0)) -> RoutePlan.Source {
    RoutePlan.Source(id: id, kind: .input(uid: id, channels: channels))
}

private func output(_ destination: RoutePlan.Destination, gain: Float = 1, _ sends: [String: Float]) -> RoutePlan.Output {
    RoutePlan.Output(id: "\(destination)", destination: destination, gain: gain,
                     sends: sends.sorted { $0.key < $1.key }.map { RoutePlan.Send(source: $0.key, gain: $0.value) })
}

private struct Rig {
    let mac = SimulatedMac()
    let engine: MixerEngine

    init() {
        engine = MixerEngine(backend: mac)
        mac.outputDevices = [desk: .init(drift: 35), room: .init(rate: 44100, drift: -50, block: 441),
                             headset: .init(rate: 96000, drift: 80, block: 1024), stream: .init(block: 256)]
        mac.inputDevices = ["mic": .init(drift: 20, signal: tone(400, 0.5)),
                            "line": .init(rate: 96000, channels: 8) { time, channel in
                                channel == 5 ? tone(600, 0.5)(time, 0) : 0.9
                            }]
        mac.apps = [10: .init("music", signal: tone(1000, 0.5)), 20: .init("chat", signal: tone(1500, 0.5))]
    }

    /// Run as the live engine does, ticking as often as it asks.
    func run(_ seconds: Double) {
        let end = mac.now + seconds
        while mac.now < end - 1e-9 {
            mac.wait(min(engine.tickInterval, end - mac.now))
            engine.tick()
        }
    }

    /// The level of a tone in the last second of an output.
    func level(_ destination: RoutePlan.Destination, _ frequency: Double) -> Double {
        guard let player = mac.players[destination] else { return 0 }
        return measure(player.left.suffix(Int(player.nominalRate)), frequency: frequency, rate: player.actualRate).amplitude
    }

    func hears(_ destination: RoutePlan.Destination, _ frequency: Double, at expected: Double) -> Bool {
        abs(level(destination, frequency) - expected) < 0.002
    }
}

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
    #expect(rig.engine.statistics(output: desk)?.sends.first?.starts == 1)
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
    rig.mac.captureAllowed = false
    rig.mac.apps[20]?.isPlaying = false
    rig.engine.apply(RoutePlan(sources: [app("music"), app("chat")], outputs: [output(desk, ["music": 1, "chat": 1])]))
    rig.run(1)
    #expect(rig.engine.status.sources["music"] == .waiting)
    rig.run(4)
    // Denied: still heard directly, never through the mixer as well, and told apart from an app that is just quiet.
    #expect(rig.mac.playsDirectly(10))
    #expect(try peak(#require(rig.mac.players[desk]?.left)) == 0)
    #expect(rig.engine.status.sources == ["music": .noSignal, "chat": .waiting])
    rig.mac.captureAllowed = true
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
            RoutePlan.Output(id: "a", destination: desk, gain: 1, excluded: ["mic"], sends: [.init(source: "mic", gain: 1)])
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
    rig.engine.apply(RoutePlan(sources: [app("music")], outputs: [output(desk, ["music": 1]), output(room, ["music": 1])]))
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

@Test func metersReadBeforeSendsAndAfterMasters() {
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
