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
    rig.run(40)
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

/// As when someone takes a while to answer the permission prompt. News of the new device arrives before its first
/// callback does.
@Test func tapThatTookLongToOpenIsKept() {
    let rig = Rig()
    rig.mac.whileOpeningTap = { [unowned mac = rig.mac] in mac.wait(5) }
    rig.engine.apply(RoutePlan(sources: [app("music")], outputs: [output(desk, ["music": 1])]))
    rig.engine.refresh()
    #expect(rig.engine.status.sources["music"] == .waiting)
    rig.mac.whileOpeningTap = {}
    #expect(rig.mac.log.count { $0.hasPrefix("tap") } == 1)
    rig.run(1)
    #expect(rig.engine.status.sources["music"] == .running && !rig.mac.playsDirectly(10))
}

/// A slow one must not make the devices opened after it look as if they had stopped.
@Test func slowTapDoesNotCondemnWhatOpensAfterIt() {
    let rig = Rig()
    rig.engine.apply(RoutePlan(sources: [app("music"), app("chat")],
                               outputs: [output(desk, ["music": 1, "chat": 1, "mic": 1].filter { $0.key != "mic" })]))
    rig.run(3)
    rig.mac.apps[21] = .init("chat", signal: tone(900, 0.1))
    rig.mac.apps[11] = .init("music", signal: tone(700, 0.1))
    rig.mac.whileOpeningTap = { [unowned mac = rig.mac] in mac.wait(4) }
    rig.engine.apply(RoutePlan(sources: [app("music"), app("chat"), input("mic")],
                               outputs: [output(desk, ["music": 1, "chat": 1]), output(stream, ["mic": 1])]))
    rig.mac.whileOpeningTap = {}
    rig.mac.forget()
    for _ in 0 ..< 5 {
        rig.engine.refresh()
    }
    #expect(rig.mac.log.isEmpty, "\(rig.mac.log)")
    #expect([10, 11, 20, 21].allSatisfy { !rig.mac.playsDirectly($0) })
}

/// Its other tap works, and stays. This helper has to be heard by itself before it is muted again.
@Test func helperWhoseTapsNeverWorkPlaysAsUsual() {
    let rig = Rig()
    rig.engine.apply(RoutePlan(sources: [app("music")], outputs: [output(desk, ["music": 1])]))
    rig.run(3)
    rig.mac.newTapsAreFrozen = true
    rig.mac.apps[11] = .init("music", signal: tone(700, 0.1))
    rig.run(5)
    rig.mac.forget()
    for _ in 0 ..< 120 {
        rig.run(0.5)
        #expect(rig.mac.playsDirectly(11) && !rig.mac.playsDirectly(10))
        guard case .partial = rig.engine.status.sources["music"] else {
            Issue.record("Part of it is outside the mix.")
            return
        }
    }
    #expect(rig.hears(desk, 1000, at: 0.5))
    // It doesn't keep trying every few seconds either.
    #expect(rig.mac.log.count { $0.hasPrefix("tap") } < 8)
    rig.mac.newTapsAreFrozen = false
    rig.run(40)
    #expect(!rig.mac.playsDirectly(11) && rig.hears(desk, 700, at: 0.1))
    #expect(rig.engine.status.sources["music"] == .running)
}

/// It opens every time, and fails at once.
@Test(arguments: ["output", "input", "tap"])
func deviceThatKeepsStoppingIsGivenARest(kind: String) {
    let rig = Rig()
    let plan = RoutePlan(sources: [app("music"), input("mic")],
                         outputs: [output(desk, ["music": 1]), output(stream, ["mic": 1])])
    rig.engine.apply(plan)
    rig.run(20)
    rig.mac.forget()
    for _ in 0 ..< 300 {
        switch kind {
        case "output": rig.mac.breakOutput(stream)
        case "input": rig.mac.breakInputs()
        default: rig.mac.breakTaps()
        }
        rig.engine.somethingChanged()
        rig.run(0.1)
    }
    let opened = rig.mac.log.count { kind == "tap" ? $0.hasPrefix("tap") : $0.hasPrefix("open") }
    #expect((3 ... 14).contains(opened), "opened \(opened) times in 30 s")
    rig.run(60)
    #expect(rig.hears(desk, 1000, at: 0.5) && rig.hears(stream, 400, at: 0.5))
}

/// Permission can go while an app is let go anyway. That is the thing to tell people about, because they can fix it.
@Test(arguments: [false, nil] as [Bool?])
func lostPermissionIsReportedEvenAfterAStall(answer: Bool?) {
    let rig = Rig()
    rig.mac.captureAllowed = answer == nil ? nil : true
    rig.engine.apply(RoutePlan(sources: [app("music")], outputs: [output(desk, ["music": 1])]))
    rig.run(3)
    rig.mac.freezeTaps()
    rig.run(4.2)
    #expect(rig.engine.status.sources["music"] == .failed("Its capture stopped."))
    rig.mac.captureAllowed = answer
    rig.mac.captureWorks = false
    rig.run(10)
    #expect(rig.engine.status.sources["music"] == .noSignal && rig.mac.playsDirectly(10))
    rig.mac.captureAllowed = answer == nil ? nil : true
    rig.mac.captureWorks = true
    rig.run(5)
    #expect(rig.engine.status.sources["music"] == .running && !rig.mac.playsDirectly(10))
}

/// macOS won't say whether capture is allowed. While another app is heard it clearly is, however quiet this one stays.
@Test func quietAppIsNotTakenForALostPermission() {
    let rig = Rig()
    rig.engine.apply(RoutePlan(sources: [app("music"), app("chat")], outputs: [output(desk, ["music": 1, "chat": 1])]))
    rig.run(3)
    rig.mac.apps[20]?.signal = { _, _ in 0 }
    rig.mac.freezeTaps()
    rig.run(12)
    #expect(rig.engine.status.sources == ["music": .running, "chat": .waiting])
}
