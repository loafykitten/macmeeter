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
            RoutePlan.Output(id: "a", destination: desk, gain: 1,
                             sends: [.init(source: "mic", gain: 1), .init(source: "mic", gain: 1)])
        ]),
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

@Test func tapThatGoesSilentIsReplacedAndHeardAgain() {
    let rig = Rig()
    rig.engine.apply(RoutePlan(sources: [app("music")], outputs: [output(desk, ["music": 1])]))
    rig.run(35)
    rig.mac.forget()
    rig.mac.tapsAreStuck = true
    rig.run(7)
    #expect(rig.mac.log.isEmpty)
    rig.mac.tapsAreStuck = false
    rig.mac.stopHearing()
    rig.run(5)
    #expect(rig.mac.log == ["tap [10] muting: true"])
    #expect(!rig.mac.playsDirectly(10))
    #expect(rig.hears(desk, 1000, at: 0.5))
}

@Test func silentAppIsNotRebuiltForeverAndCanBeRetried() {
    let rig = Rig()
    rig.engine.apply(RoutePlan(sources: [app("music")], outputs: [output(desk, ["music": 1])]))
    rig.run(35)
    rig.mac.forget()
    rig.mac.tapsAreStuck = true
    rig.run(120)
    #expect(rig.mac.log.count { $0.hasPrefix("tap") } == 3)
    // It was heard before, so this is most likely a pause. It stays off its own output, and the user is told.
    #expect(!rig.mac.playsDirectly(10))
    #expect(rig.engine.status.sources["music"] == .quiet)
    rig.mac.tapsAreStuck = false
    rig.engine.retry()
    rig.run(3)
    #expect(rig.engine.status.sources["music"] == .running)
    #expect(rig.hears(desk, 1000, at: 0.5))
}

/// A browser, say, with one helper playing and another that only claims to be.
@Test func silentHelperIsNotRebuiltForeverBecauseAnotherIsPlaying() throws {
    let rig = Rig()
    rig.engine.apply(RoutePlan(sources: [app("music")], outputs: [output(desk, ["music": 1])]))
    rig.run(3)
    rig.mac.apps[11] = SimulatedMac.App("music") { _, _ in 0 }
    rig.engine.refresh()
    rig.mac.forget()
    rig.run(200)
    #expect(rig.mac.log == [String](repeating: "tap [11] muting: true", count: 3))
    #expect(rig.engine.status.sources["music"] == .running)
    // The one that plays was never touched.
    #expect(!rig.mac.playsDirectly(10) && !rig.mac.playsDirectly(11))
    #expect(try largestStep(#require(rig.mac.players[desk]?.left)) < 0.066)
    #expect(rig.hears(desk, 1000, at: 0.5))
    // When it does speak up, it gets its three tries back.
    rig.mac.apps[11]?.signal = tone(2000, 0.25)
    rig.run(3)
    #expect(rig.hears(desk, 2000, at: 0.25))
    rig.mac.apps[11]?.signal = { _, _ in 0 }
    rig.mac.forget()
    rig.run(60)
    #expect(rig.mac.log.count == 3)
}

@Test func eachAppPlaysAsUsualUntilItHasBeenHeard() {
    let rig = Rig()
    rig.engine.apply(RoutePlan(sources: [app("music")], outputs: [output(desk, ["music": 1])]))
    rig.run(2)
    // Capture works for one app. That says nothing about the next one's tap.
    rig.mac.tapsAreStuck = true
    rig.engine.apply(RoutePlan(sources: [app("music"), app("chat")], outputs: [output(desk, ["music": 1, "chat": 1])]))
    for _ in 0 ..< 200 {
        rig.run(0.1)
        #expect(rig.mac.playsDirectly(20))
    }
    #expect(rig.engine.status.sources["chat"] == .waiting)
    // When it can be heard after all, it is taken over.
    rig.mac.tapsAreStuck = false
    rig.run(3)
    #expect(!rig.mac.playsDirectly(20) && rig.engine.status.sources["chat"] == .running)
    #expect(rig.hears(desk, 1500, at: 0.5))
}

@Test func losingPermissionReleasesAppsEvenIfNoTapWillOpen() {
    let rig = Rig()
    rig.mac.captureAllowed = true
    rig.engine.apply(RoutePlan(sources: [app("music"), app("chat")], outputs: [output(desk, ["music": 1, "chat": 1])]))
    rig.run(3)
    #expect(!rig.mac.playsDirectly(10) && !rig.mac.playsDirectly(20))
    rig.mac.captureAllowed = false
    rig.mac.captureWorks = false
    rig.mac.failing = ["tap"]
    rig.run(2)
    #expect(rig.mac.playsDirectly(10) && rig.mac.playsDirectly(20))
}

/// Two apps that have been heard and have since gone quiet.
private func quietRig() -> Rig {
    let rig = Rig()
    rig.engine.apply(RoutePlan(sources: [app("music"), app("chat")], outputs: [output(desk, ["music": 1, "chat": 1])]))
    rig.run(3)
    rig.mac.captureWorks = false
    rig.run(60)
    #expect(rig.engine.status.sources == ["music": .quiet, "chat": .quiet])
    #expect(!rig.mac.playsDirectly(10) && !rig.mac.playsDirectly(20))
    return rig
}

@Test func reconnectingOneAppLeavesOthersMuted() {
    let rig = quietRig()
    rig.engine.reconnect("music")
    #expect(rig.mac.playsDirectly(10) && rig.engine.status.sources["music"] == .waiting)
    #expect(!rig.mac.playsDirectly(20))
    rig.mac.captureWorks = true
    rig.run(3)
    #expect(!rig.mac.playsDirectly(10) && rig.hears(desk, 1000, at: 0.5))
}

/// Waking the Mac, answering a prompt and pressing Try again all come through here.
@Test func tryingEverythingAgainReleasesNobody() {
    let rig = quietRig()
    rig.mac.forget()
    rig.engine.retry()
    for _ in 0 ..< 100 {
        rig.run(0.1)
        #expect(!rig.mac.playsDirectly(10) && !rig.mac.playsDirectly(20))
    }
    // They did get new taps.
    #expect(rig.mac.log.contains("tap [10] muting: true") && rig.mac.log.contains("tap [20] muting: true"))
}

@Test func failedReconnectStillLetsTheAppPlay() {
    let rig = quietRig()
    rig.mac.failing = ["tap"]
    rig.engine.reconnect("music")
    #expect(rig.mac.playsDirectly(10))
    // Nothing is proven for this app any more, but the other is still muted when permission turns out to be gone.
    rig.mac.captureAllowed = false
    rig.run(2)
    #expect(rig.mac.playsDirectly(10) && rig.mac.playsDirectly(20))
}

@Test func reconnectReplacesATapThatNeverWorked() {
    let rig = Rig()
    rig.mac.captureAllowed = true
    rig.engine.apply(RoutePlan(sources: [app("music")], outputs: [output(desk, ["music": 1])]))
    // This tap is broken for good. A new one would work.
    rig.mac.stopHearing()
    rig.run(30)
    #expect(rig.engine.status.sources["music"] == .waiting && rig.mac.playsDirectly(10))
    rig.engine.reconnect("music")
    rig.run(3)
    #expect(rig.engine.status.sources["music"] == .running && rig.hears(desk, 1000, at: 0.5))
}

@Test func losingPermissionLetsEveryAppPlay() {
    let rig = Rig()
    rig.mac.captureAllowed = true
    rig.engine.apply(RoutePlan(sources: [app("music")], outputs: [output(desk, ["music": 1])]))
    rig.run(3)
    #expect(!rig.mac.playsDirectly(10))
    rig.mac.captureAllowed = false
    rig.mac.captureWorks = false
    rig.run(2)
    #expect(rig.mac.log.last == "tap [10] muting: false")
    #expect(rig.mac.playsDirectly(10) && rig.engine.status.sources["music"] == .noSignal)
    rig.mac.captureAllowed = true
    rig.mac.captureWorks = true
    rig.run(3)
    #expect(!rig.mac.playsDirectly(10) && rig.hears(desk, 1000, at: 0.5))
}

/// Both mixes are silent, one because the source is muted and the other because the output is.
@Test func swappingWhichMuteIsOnNeverLetsSoundThrough() throws {
    let rig = Rig()
    rig.mac.inputDevices["mic"]?.signal = { _, _ in 1 }
    let mutedOutput = RoutePlan(sources: [input("mic")], outputs: [output(stream, gain: 0, ["mic": 1])])
    let mutedSource = RoutePlan(sources: [input("mic")], outputs: [output(stream, gain: 1, ["mic": 0])])
    rig.engine.apply(mutedOutput)
    rig.run(2)
    rig.mac.forget()
    for plan in [mutedSource, mutedOutput, mutedSource, mutedOutput] {
        rig.engine.apply(plan)
        rig.run(0.0137)
    }
    rig.run(1)
    #expect(try #require(rig.mac.players[stream]?.left.count) > 48000)
    #expect(try peak(#require(rig.mac.players[stream]?.left)) == 0)
}

@Test func revokedSendsAreSilentBeforeAnythingSlowHappens() {
    let rig = Rig()
    rig.mac.inputDevices["mic"]?.signal = { _, _ in 0.5 }
    rig.engine.apply(RoutePlan(
        sources: [input("mic")],
        outputs: [output(desk, ["mic": 1]), output(stream, ["mic": 1])]
    ))
    rig.run(2)
    rig.mac.forget()
    // The new profile keeps the microphone on one output only, and adds an app that takes a second to open.
    rig.mac.whileOpeningTap = { rig.mac.wait(1) }
    rig.engine.apply(RoutePlan(sources: [input("mic"), app("music")],
                               outputs: [output(desk, ["mic": 1]), output(stream, ["music": 0])]))
    let after = rig.mac.players[stream]!.left.dropFirst(48000 / 50)
    #expect(after.count > 40000 && peak(after) == 0)
}

@Test func changingLatencyKeepsAppsMuted() throws {
    let rig = Rig()
    rig.engine.apply(RoutePlan(sources: [app("music"), input("mic")], outputs: [output(desk, ["music": 1, "mic": 1])]))
    rig.run(3)
    let before = try #require(rig.engine.statistics(output: desk)?.routes[0].send.delay)
    for frames in [128, 1024, 512] {
        rig.mac.forget()
        rig.engine.setBufferFrames(frames)
        #expect(!rig.mac.playsDirectly(10))
        rig.run(2)
        // Nothing was closed or reopened, and the change made no click.
        #expect(rig.mac.log.isEmpty)
        #expect(try largestStep(#require(rig.mac.players[desk]?.left)) < 0.1)
        #expect(rig.hears(desk, 1000, at: 0.5) && rig.hears(desk, 400, at: 0.5))
        let send = try #require(rig.engine.statistics(output: desk)?.routes[0].send)
        #expect(send.dropouts == 0 && (frames < 512) == (send.delay < before - 0.005))
    }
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
    // Process numbers mean something else now. The app was heard before, so it stays off its own output.
    #expect(rig.mac.log.first == "forget processes")
    #expect(rig.mac.log.contains("tap [10] muting: true"))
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

/// After a restart, the audio server may give an app's old number to another app.
@Test func reusedProcessNumberIsNotTheSameApp() {
    let rig = Rig()
    rig.engine.apply(RoutePlan(sources: [app("music")], outputs: [output(desk, ["music": 1])]))
    rig.run(3)
    rig.mac.apps[10] = SimulatedMac.App("stranger", signal: tone(3000, 0.5))
    rig.engine.refresh()
    #expect(rig.mac.playsDirectly(10))
    #expect(rig.engine.status.sources["music"] == .notRunning)
    rig.run(2)
    #expect(rig.hears(desk, 3000, at: 0) || rig.mac.players[desk] == nil)
}

/// Two processes shared a tap. One number now belongs to a different app.
@Test func tapIsClosedWhenOneOfItsProcessesBecomesAnotherApp() {
    let rig = Rig()
    rig.mac.apps[11] = SimulatedMac.App("music", signal: tone(2000, 0.5))
    rig.engine.apply(RoutePlan(sources: [app("music")], outputs: [output(desk, ["music": 0.5])]))
    rig.run(3)
    #expect(!rig.mac.playsDirectly(10) && !rig.mac.playsDirectly(11))
    rig.mac.apps[11] = SimulatedMac.App("stranger", signal: tone(3000, 0.5))
    rig.engine.refresh()
    #expect(!rig.mac.playsDirectly(10) && rig.mac.playsDirectly(11))
    rig.run(2)
    #expect(rig.hears(desk, 1000, at: 0.25) && rig.hears(desk, 3000, at: 0))
}
