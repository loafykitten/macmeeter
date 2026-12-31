import AudioSimulation
@testable import MixerEngine
import Testing

@Test func desktopIsEverythingWithoutASourceOfItsOwn() {
    let rig = Rig()
    rig.mac.apps[30] = .init("alerts", isApp: false, signal: tone(2000, 0.2))
    rig.engine.apply(RoutePlan(sources: [ownApp("music"), desktop], outputs: [
        output(desk, gain: 0.5, ["app:music": 1, "desktop": 0.8]), output(room, ["desktop": 0.5]), output(stream, [:])
    ]))
    rig.run(3)
    #expect(rig.hears(desk, 1000, at: 0.25) && rig.hears(desk, 1500, at: 0.2) && rig.hears(desk, 2000, at: 0.08))
    #expect(rig.hears(room, 1000, at: 0) && rig.hears(room, 1500, at: 0.25) && rig.hears(room, 2000, at: 0.1))
    #expect([10, 20, 30].allSatisfy { !rig.mac.playsDirectly($0) })
    #expect(rig.engine.status.sources == ["app:music": .running, "desktop": .running])
    rig.engine.stop()
    #expect([10, 20, 30].allSatisfy(rig.mac.playsDirectly))
    #expect(rig.engine.status.sources.isEmpty)
}

/// Most processes that could make a sound never do, and each tap costs something.
@Test func desktopCapturesOnlyWhatHasPlayed() {
    let rig = Rig()
    rig.mac.apps[20]?.isPlaying = false
    rig.engine.apply(RoutePlan(sources: [desktop], outputs: [output(desk, ["desktop": 1])]))
    rig.run(2)
    #expect(rig.mac.watchesProcesses)
    #expect(rig.mac.log.filter { $0.hasPrefix("tap") } == ["tap [10] muting: false", "tap [10] muting: true"])
    // It stays captured while paused, so nothing of the next sound is heard outside the mix.
    rig.mac.apps[10]?.isPlaying = false
    rig.engine.somethingChanged()
    rig.run(2)
    rig.mac.apps[10]?.isPlaying = true
    #expect(!rig.mac.playsDirectly(10))
    // One that starts to play is taken over as soon as macOS says so.
    rig.mac.apps[20]?.isPlaying = true
    rig.engine.somethingChanged()
    rig.run(0.2)
    #expect(!rig.mac.playsDirectly(20))
    // One that has been heard is muted as soon as it is back, before it plays.
    let chat = rig.mac.apps.removeValue(forKey: 20)
    rig.engine.refresh()
    chat?.isPlaying = false
    rig.mac.apps[21] = chat
    rig.engine.refresh()
    chat?.isPlaying = true
    #expect(!rig.mac.playsDirectly(21))
    rig.engine.apply(RoutePlan(sources: [], outputs: [output(desk, [:])]))
    #expect(!rig.mac.watchesProcesses)
}

@Test func givingAnAppItsOwnSourceDisturbsNothing() throws {
    let rig = Rig()
    // Steady levels make any interruption visible.
    rig.mac.apps[10]?.signal = { _, _ in 0.25 }
    rig.mac.apps[20]?.signal = { _, _ in 0.125 }
    func plan(_ sources: [RoutePlan.Source], _ sends: [String: Float]) -> RoutePlan {
        RoutePlan(sources: sources, outputs: [output(desk, sends)])
    }
    rig.engine.apply(plan([desktop], ["desktop": 1]))
    rig.run(3)
    rig.mac.forget()
    rig.engine.apply(plan([ownApp("music"), desktop], ["app:music": 1, "desktop": 1]))
    rig.run(1)
    rig.engine.apply(plan([desktop], ["desktop": 1]))
    rig.run(1)
    let left = try #require(rig.mac.players[desk]?.left)
    #expect(left.count > 90000 && left.allSatisfy { abs($0 - 0.375) < 0.0001 })
    #expect(rig.mac.log.isEmpty)
    // Only the app that moved gets the new level.
    rig.engine.apply(plan([ownApp("music"), desktop], ["app:music": 0.5, "desktop": 1]))
    rig.run(1)
    #expect(rig.mac.players[desk]?.left.last.map { abs($0 - 0.25) < 0.0001 } == true)
    #expect(!rig.mac.playsDirectly(10) && !rig.mac.playsDirectly(20))
}

/// Otherwise everyone on a call would hear themselves come back.
@Test func desktopNeverSendsAnAppToAMicrophoneItIsRecording() {
    let rig = Rig()
    rig.mac.outputDevices[.endpoint(id: "other")] = .init()
    rig.engine.apply(RoutePlan(sources: [desktop], outputs: [
        output(desk, ["desktop": 1]), output(stream, ["desktop": 1]), output(.endpoint(id: "other"), ["desktop": 1])
    ]))
    rig.run(3)
    #expect(rig.hears(stream, 1000, at: 0.5) && rig.hears(stream, 1500, at: 0.5))
    rig.mac.apps[20]?.listensTo = "stream"
    rig.engine.somethingChanged()
    rig.run(0.05)
    rig.mac.forget()
    rig.run(1.2)
    #expect(rig.hears(stream, 1000, at: 0.5) && rig.level(stream, 1500) < 0.0001)
    #expect(rig.hears(desk, 1500, at: 0.5) && rig.hears(.endpoint(id: "other"), 1500, at: 0.5))
    #expect(!rig.mac.playsDirectly(20))
    rig.mac.apps[20]?.listensTo = nil
    rig.engine.somethingChanged()
    rig.run(1.2)
    #expect(rig.hears(stream, 1500, at: 0.5))
}

/// Opening another app's tap can take a while, and mustn't hold that up.
@Test func appThatStartsRecordingIsTurnedDownFirst() {
    let rig = Rig()
    rig.engine.apply(RoutePlan(
        sources: [desktop],
        outputs: [output(desk, ["desktop": 1]), output(stream, ["desktop": 1])]
    ))
    rig.run(3)
    rig.mac.apps[20]?.listensTo = "stream"
    rig.mac.apps[30] = .init("game", signal: tone(700, 0.2))
    var heard = 1.0
    rig.mac.whileOpeningTap = {
        rig.mac.wait(0.05)
        rig.mac.forget()
        rig.mac.wait(1.2)
        heard = rig.level(stream, 1500)
        rig.mac.whileOpeningTap = {}
    }
    rig.engine.somethingChanged()
    #expect(heard < 0.0001)
}

@Test func exclusionsCoverAppsInTheDesktop() {
    let rig = Rig()
    func plan(_ sources: [RoutePlan.Source], excluded: Set<String>) -> RoutePlan {
        RoutePlan(sources: sources, outputs: [output(desk, ["desktop": 1]), RoutePlan.Output(
            id: "call", destination: stream, gain: 1, excluded: excluded,
            sends: excluded.contains("desktop") ? [] : [.init(source: "desktop", gain: 1)]
        )])
    }
    // The app had a source of its own once. The exclusion is still there.
    rig.engine.apply(plan([desktop], excluded: ["app:chat"]))
    rig.run(3)
    #expect(rig.hears(stream, 1000, at: 0.5) && rig.level(stream, 1500) < 0.0001)
    #expect(rig.hears(desk, 1500, at: 0.5))
    // A new limit holds before the engine gets to it.
    rig.engine.levels.limit(to: plan([desktop], excluded: ["app:chat", "app:music"]))
    rig.mac.wait(0.05)
    rig.mac.forget()
    rig.mac.wait(1)
    #expect(rig.level(stream, 1000) < 0.0001 && rig.hears(desk, 1000, at: 0.5))
}

/// The engine can be busy when a source is added or taken away, and limits can't wait for it.
@Test func limitsKnowWhatTheDesktopStandsFor() {
    let rig = Rig()
    func plan(_ sources: [RoutePlan.Source], _ sends: [String: Float]) -> RoutePlan {
        RoutePlan(sources: sources, outputs: [output(stream, sends)])
    }
    func hears(_ music: Double, _ chat: Double, after plan: RoutePlan) -> Bool {
        rig.engine.levels.limit(to: plan)
        rig.mac.wait(1.2)
        return rig.hears(stream, 1000, at: music) && rig.hears(stream, 1500, at: chat)
    }
    rig.engine.apply(plan([desktop], ["desktop": 1]))
    rig.run(3)
    #expect(hears(0.25, 0.25, after: plan([desktop], ["desktop": 0.5])))
    #expect(hears(0, 0.5, after: plan([ownApp("music"), desktop], ["desktop": 1])))
    #expect(hears(0.1, 0.5, after: plan([ownApp("music"), desktop], ["app:music": 0.2, "desktop": 1])))
    #expect(hears(0.1, 0, after: plan([ownApp("music")], ["app:music": 0.2])))
    #expect(hears(0, 0, after: RoutePlan()))
}

@Test func desktopSaysWhatIsGoingOn() {
    let rig = Rig()
    var state: EngineStatus.SourceState? {
        rig.engine.status.sources["desktop"]
    }
    rig.mac.apps[10]?.isPlaying = false
    rig.mac.apps[20]?.isPlaying = false
    rig.engine.apply(RoutePlan(sources: [desktop], outputs: [output(desk, ["desktop": 1])]))
    rig.run(1)
    #expect(state == .waiting)
    rig.mac.captureAllowed = false
    rig.run(1)
    #expect(state == .noSignal)
    rig.mac.captureAllowed = true
    rig.mac.apps[10]?.isPlaying = true
    rig.engine.somethingChanged()
    rig.run(1)
    #expect(state == .running)
    rig.mac.failing = ["tap"]
    rig.mac.apps[20]?.isPlaying = true
    rig.engine.somethingChanged()
    #expect(state == .partial("The tap would not open."))
    #expect(rig.mac.playsDirectly(20))
    rig.mac.failing = []
    rig.engine.refresh()
    rig.run(1)
    #expect(state == .running && !rig.mac.playsDirectly(20))
    // Starting over lets everything play as usual until it is heard again.
    rig.mac.captureWorks = false
    rig.engine.reconnect("desktop")
    #expect(rig.mac.playsDirectly(10) && rig.mac.playsDirectly(20))
    rig.mac.captureWorks = true
    rig.run(1)
    #expect(!rig.mac.playsDirectly(10) && !rig.mac.playsDirectly(20))
}

@Test func metersShowTheWholeDesktop() {
    let rig = Rig()
    rig.engine.apply(RoutePlan(sources: [ownApp("music"), desktop],
                               outputs: [output(desk, ["app:music": 1, "desktop": 1])]))
    rig.mac.apps[30] = .init("browser", signal: tone(700, 0.25))
    rig.run(3)
    _ = rig.engine.meters.take()
    rig.run(0.5)
    let levels = rig.engine.meters.take().sources
    #expect(Set(levels.keys) == ["app:music", "desktop"])
    #expect(abs((levels["desktop"] ?? 0) - 0.5) < 0.01)
}

@Test func onlyOneDesktop() {
    let two = [desktop, RoutePlan.Source(id: "another", kind: .desktop)]
    #expect(RoutePlan(sources: two).problem != nil)
    #expect(RoutePlan(sources: [desktop]).problem == nil)
}
