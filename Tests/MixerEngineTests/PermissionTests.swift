import AudioSimulation
import CoreAudio
@testable import MixerEngine
import MixerKernel
import Testing

// Muting an app before it has been heard, or after permission is gone, would silence it.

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

/// What was heard before permission went away proves nothing about what a new tap will hear.
@Test func soundFromBeforeLosingPermissionMutesNobody() {
    let rig = Rig()
    rig.mac.captureAllowed = true
    rig.engine.apply(RoutePlan(sources: [app("music")], outputs: [output(desk, ["music": 1])]))
    // It is heard, but the tap that would take over won't open, so the listening one stays.
    rig.mac.failing = ["tap"]
    rig.run(1)
    #expect(rig.mac.playsDirectly(10))
    rig.mac.captureAllowed = false
    rig.mac.captureWorks = false
    rig.mac.failing = []
    for _ in 0 ..< 100 {
        rig.run(0.1)
        #expect(rig.mac.playsDirectly(10))
    }
    #expect(rig.engine.status.sources["music"] == .noSignal)
    #expect(!rig.mac.log.contains("tap [10] muting: true"))
    rig.mac.captureAllowed = true
    rig.mac.captureWorks = true
    rig.run(3)
    #expect(!rig.mac.playsDirectly(10) && rig.hears(desk, 1000, at: 0.5))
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
