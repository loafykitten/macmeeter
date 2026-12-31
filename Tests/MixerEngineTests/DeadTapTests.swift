import AudioSimulation
import CoreAudio
@testable import MixerEngine
import MixerKernel
import Testing

// A tap can break, stop, or take its time. Its app must not go silent with it.

/// It can't hear the app any more, but it would go on muting it. A silent app is worse than one outside the mix.
@Test(arguments: ["broken", "frozen"])
func appPlaysAsUsualWhileItsDeadTapCannotBeReplaced(how: String) {
    let rig = Rig()
    rig.engine.apply(RoutePlan(sources: [app("music")], outputs: [output(desk, ["music": 1])]))
    rig.run(3)
    #expect(!rig.mac.playsDirectly(10))
    rig.mac.failing = ["tap"]
    if how == "broken" { rig.mac.breakTaps() } else { rig.mac.freezeTaps() }
    rig.run(5)
    for _ in 0 ..< 60 {
        rig.run(1)
        #expect(rig.mac.playsDirectly(10))
    }
    #expect(rig.engine.status.sources["music"] == .failed("The tap would not open."))
    rig.mac.failing = []
    rig.run(35)
    #expect(!rig.mac.playsDirectly(10) && rig.hears(desk, 1000, at: 0.5))
}

/// New taps open, but none of them ever calls back.
@Test func appPlaysAsUsualIfNoTapEverWorks() {
    let rig = Rig()
    rig.engine.apply(RoutePlan(sources: [app("music")], outputs: [output(desk, ["music": 1])]))
    rig.run(3)
    rig.mac.newTapsAreFrozen = true
    rig.mac.freezeTaps()
    rig.run(5)
    for _ in 0 ..< 60 {
        rig.run(1)
        #expect(rig.mac.playsDirectly(10))
    }
    rig.mac.newTapsAreFrozen = false
    rig.run(10)
    #expect(!rig.mac.playsDirectly(10) && rig.hears(desk, 1000, at: 0.5))
}

/// The same, when something else failed just before, so that it isn't time to try again yet.
@Test func deadTapIsLetGoWithoutWaitingToTryAgain() {
    let rig = Rig()
    rig.engine.apply(RoutePlan(sources: [app("music")], outputs: [output(desk, ["music": 1])]))
    rig.run(3)
    rig.mac.failing = ["tap"]
    rig.mac.apps[11] = .init("music", signal: tone(700, 0.1))
    rig.run(40)
    #expect(!rig.mac.playsDirectly(10))
    rig.mac.breakTaps()
    rig.run(1.1)
    #expect(rig.mac.playsDirectly(10) && rig.mac.playsDirectly(11))
}

/// Opening one tap can take a while. An app that is muted already must be in the mix by then.
@Test func slowTapDoesNotSwallowAnotherAppsFirstSound() throws {
    let rig = Rig()
    rig.engine.apply(RoutePlan(sources: [app("music"), app("chat")],
                               outputs: [output(desk, ["music": 1, "chat": 1]), output(stream, ["music": 1])]))
    rig.run(3)
    rig.mac.apps[10]?.signal = { _, _ in 0 }
    rig.mac.apps[20]?.signal = { _, _ in 0 }
    rig.run(1)
    // Both get a new helper at the same moment. One plays a short sound right away.
    let start = rig.mac.now
    rig.mac.apps[11] = .init("music") { _, _ in 0 }
    rig.mac.apps[21] = .init("chat") { _, _ in 0 }
    var opened = 0
    rig.mac.whileOpeningTap = {
        opened += 1
        // The first tap is open by the time the second begins to open.
        if opened == 1 { rig.mac.apps[11]?.signal = { time, _ in time < 0.08 ? 0.4 : 0 } }
        if opened == 2 { rig.mac.wait(0.15) }
    }
    rig.mac.forget()
    rig.run(1.5)
    #expect(opened == 2 && rig.mac.now - start >= 1.5)
    for destination in [desk, stream] {
        let player = try #require(rig.mac.players[destination])
        let heard = Double(player.left.count { $0 > 0.1 }) / player.nominalRate
        #expect(heard > 0.05, "\(destination) heard \(heard) s of 0.08")
    }
}
