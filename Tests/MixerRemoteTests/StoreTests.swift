import Foundation
@testable import MixerRemote
import Observation
import Testing

private let level = RemoteLevel.send(source: "app:music", output: "personal")

@MainActor
private func connectedStore() -> (store: MixerStore, sent: () -> [RemoteMessage]) {
    let store = MixerStore()
    final class Log {
        var messages: [RemoteMessage] = []
    }
    let log = Log()
    store.send = { log.messages.append($0) }
    store.receive(.mix(.demo, acknowledged: 0))
    return (store, { log.messages })
}

@MainActor
@Test func changesShowAtOnceAndSettleOnWhatTheMacSays() throws {
    let (store, sent) = connectedStore()
    try store.perform(.setLevel(level, 20), in: #require(store.latest?.place))
    try store.perform(.setSourceMuted("app:chat", true), in: #require(store.latest?.place))
    #expect(store.level(level).value == 20)
    #expect(store.mix?.source("app:chat")?.isMuted == true)
    #expect(sent() == [.command(.setLevel(level, 20), place: RemoteMix.demo.place, number: 1),
                       .command(.setSourceMuted("app:chat", true), place: RemoteMix.demo.place, number: 2)])

    // The Mac has only seen the first. The second stays on screen.
    store.receive(.levels([.init(key: level, level: 20)], acknowledged: 1))
    #expect(store.mix?.source("app:chat")?.isMuted == true)
    // It has seen both, and refused the second.
    store.receive(.levels([], acknowledged: 2))
    #expect(store.mix?.source("app:chat")?.isMuted == false)
    #expect(store.level(level).value == 20)
}

/// Unmuted by accident and muted again at once. It was muted before, so what the Mac last said is no proof.
@MainActor
@Test func onlyTheLastMuteCounts() {
    let (store, _) = connectedStore()
    let place = RemoteMix.demo.place
    var mix = RemoteMix.demo
    mix.apply(.setSourceMuted("input:mic", true))
    store.receive(.mix(mix, acknowledged: 0))
    store.perform(.setSourceMuted("input:mic", false), in: place)
    store.perform(.setSourceMuted("input:mic", true), in: place)
    #expect(store.unansweredMutes == ["input:mic"])
    mix.apply(.setSourceMuted("input:mic", false))
    store.receive(.mix(mix, acknowledged: 1))
    #expect(store.mix?.source("input:mic")?.isMuted == true && store.unansweredMutes == ["input:mic"])
    mix.apply(.setSourceMuted("input:mic", true))
    store.receive(.mix(mix, acknowledged: 2))
    #expect(store.mix?.source("input:mic")?.isMuted == true && store.unansweredMutes.isEmpty)
    // Only the mute that lasted was felt.
    #expect(store.doneMutes == ["input:mic": 1])

    // One that is lost isn't, and neither is one that is refused.
    store.perform(.setSourceMuted("input:mic", false), in: place)
    store.perform(.setSourceMuted("input:mic", true), in: place)
    store.disconnected()
    store.perform(.setOutputMuted("room", true), in: place)
    store.receive(.levels([], acknowledged: 5))
    #expect(store.unansweredMutes.isEmpty && store.doneMutes == ["input:mic": 1])
    // Nor one that was refused because of another profile, where it happens to be muted.
    store.perform(.setOutputMuted("room", true), in: place)
    mix.profile = mix.profiles[1].id
    mix.apply(.setOutputMuted("room", true))
    store.receive(.mix(mix, acknowledged: 6))
    #expect(store.doneMutes == ["input:mic": 1])
}

/// One hand holds a slider while the other works the mutes. A second tap has to undo the first.
@MainActor
@Test func mutesShowWhileASliderIsHeld() {
    let (store, _) = connectedStore()
    var mix = RemoteMix.demo
    store.hold()
    for isMuted in [true, false, true] {
        store.perform(.setSourceMuted("input:mic", isMuted), in: mix.place)
        #expect(store.mix?.source("input:mic")?.isMuted == isMuted)
        mix.apply(.setSourceMuted("input:mic", isMuted))
        store.receive(.mix(mix, acknowledged: store.lastNumber))
        #expect(store.mix?.source("input:mic")?.isMuted == isMuted)
    }
    // What an output carries depends on levels too.
    let send = RemoteLevel.send(source: "input:mic", output: "mic")
    func carriesMicrophone() -> Bool {
        store.mix.flatMap { mix in mix.output("mic").map { mix.summary(of: $0).contains("Microphone") } } ?? false
    }
    store.perform(.setSourceMuted("input:mic", false), in: mix.place)
    store.perform(.setLevel(send, 0), in: mix.place)
    #expect(!carriesMicrophone())
    store.perform(.setLevel(send, 60), in: mix.place)
    #expect(carriesMicrophone())
    store.perform(.stopSend(source: "input:mic", output: "mic"), in: mix.place)
    #expect(!carriesMicrophone())
    store.perform(.startSend(source: "input:mic", output: "mic"), in: mix.place)
    #expect(carriesMicrophone())
    // Someone mutes an output and renames it. Only the mute shows, because a name can move things.
    mix.apply(.setOutputMuted("personal", true))
    mix.outputs[0].name = "Cans"
    store.receive(.mix(mix, acknowledged: store.lastNumber))
    #expect(store.mix?.output("personal")?.isMuted == true && store.mix?.output("personal")?.name == "Headphones")
    store.release()
    #expect(store.mix?.output("personal")?.name == "Cans")
}

@MainActor
@Test func draggingIsNotPulledBackByOlderAnswers() throws {
    let (store, _) = connectedStore()
    for value in 30 ... 40 {
        try store.perform(.setLevel(level, value), in: #require(store.latest?.place))
    }
    store.receive(.levels([.init(key: level, level: 33)], acknowledged: 4))
    #expect(store.level(level).value == 40)
    store.receive(.levels([.init(key: level, level: 40)], acknowledged: 11))
    #expect(store.level(level).value == 40)
    // Someone moves it on the Mac.
    store.receive(.levels([.init(key: level, level: 90)], acknowledged: 11))
    #expect(store.level(level).value == 90)
}

@MainActor
@Test func onlyTheSliderHearsOfItsLevel() throws {
    let (store, _) = connectedStore()
    nonisolated(unsafe) var redraws = 0
    withObservationTracking { _ = store.mix } onChange: { redraws += 1 }
    try store.perform(.setLevel(level, 20), in: #require(store.latest?.place))
    try store.perform(.setLevel(level, 21), in: #require(store.latest?.place))
    store.receive(.levels([.init(key: level, level: 21)], acknowledged: 2))
    #expect(redraws == 0)
    // At 0% it no longer counts as part of what the output plays, which shows elsewhere too.
    try store.perform(.setLevel(level, 0), in: #require(store.latest?.place))
    #expect(redraws == 1)
}

@MainActor
@Test func nothingIsDoneLaterThanTheUserMeantIt() throws {
    let (store, sent) = connectedStore()
    try store.perform(.setMixing(false), in: #require(store.latest?.place))
    store.send = nil
    store.disconnected()
    #expect(store.mix?.isMixing == true)
    let before = sent().count
    store.receive(.mix(.demo, acknowledged: 0))
    #expect(sent().count == before)
    // Nor does it look done while there is nobody to do it.
    try store.perform(.setSourceMuted("app:music", true), in: #require(store.latest?.place))
    #expect(store.mix?.source("app:music")?.isMuted == false)
}

@MainActor
@Test func demoKeepsItsChanges() throws {
    let store = MixerStore(demo: .busyDemo)
    try store.perform(.stopSend(source: "app:music", output: "room"), in: #require(store.latest?.place))
    try store.perform(.setLevel(.output("mic"), 250), in: #require(store.latest?.place))
    // The profile keeps this one out.
    try store.perform(.startSend(source: "app:chat", output: "mic2"), in: #require(store.latest?.place))
    #expect(store.latest?.source("app:music")?.send(to: "room") == RemoteSend(isOn: false, level: 45))
    #expect(store.level(.output("mic")).value == 100)
    #expect(store.mix?.source("app:chat")?.send(to: "mic2").isOn == false)
}

@MainActor
@Test func metersForAnotherOrderAreIgnored() {
    let (store, _) = connectedStore()
    var frames = 0
    store.onMeters = { _, _ in frames += 1 }
    store.receive(MeterFrame(layout: RemoteMix.demo.meterLayout, levels: Array(repeating: 9, count: 8)))
    store.receive(MeterFrame(layout: RemoteMix.busyDemo.meterLayout, levels: Array(repeating: 9, count: 8)))
    #expect(frames == 1)
}

@MainActor
@Test func nothingMovesUnderAFinger() {
    let (store, _) = connectedStore()
    store.hold()
    var other = RemoteMix.demo
    other.sources.removeFirst(2)
    other.outputs[0].level = 3
    store.receive(.mix(other, acknowledged: 0))
    #expect(store.mix?.sources.count == 5)
    #expect(store.level(.output("personal")).value == 3)
    store.release()
    #expect(store.mix?.sources.count == 3)

    // Another profile can't wait: its levels would land in this one's sliders.
    store.hold()
    other.profile = other.profiles[1].id
    store.receive(.mix(other, acknowledged: 0))
    #expect(store.mix?.profile == other.profile)
    store.release()
}

/// The slider under a finger has to let go when its output becomes another device.
@MainActor
@Test func dragsEndWithTheirDevice() throws {
    let (store, sent) = connectedStore()
    let before = try #require(store.mix?.place)
    store.hold()
    var other = RemoteMix.demo
    other.outputs[0].device = "speakers"
    store.receive(.mix(other, acknowledged: 0))
    #expect(store.mix?.output("personal")?.device == "speakers")
    store.perform(.setLevel(.output("personal"), 99), in: before)
    #expect(store.level(.output("personal")).value == 85)
    store.perform(.setMixing(false), in: before)
    #expect(store.refusal != nil && sent().isEmpty)
    // A mute only takes away, so it isn't held up.
    store.perform(.setSourceMuted("app:music", true), in: before)
    #expect(sent().count == 1)
    store.release()
}

@MainActor
@Test func onlyMatchingIconRedrawsOnArrival() {
    let store = MixerStore()
    var firstChanged = false
    var secondChanged = false
    withObservationTracking { _ = store.icon(for: "app.one").data } onChange: {
        MainActor.assumeIsolated { firstChanged = true }
    }
    withObservationTracking { _ = store.icon(for: "app.two").data } onChange: {
        MainActor.assumeIsolated { secondChanged = true }
    }
    store.receive(.icon(bundleID: "app.one", Data([1, 2, 3])))
    #expect(firstChanged && !secondChanged)
    #expect(store.icon(for: "app.one").data == Data([1, 2, 3]))
}
