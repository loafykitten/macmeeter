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
@Test func changesShowAtOnceAndSettleOnWhatTheMacSays() {
    let (store, sent) = connectedStore()
    store.perform(.setLevel(level, 20))
    store.perform(.setSourceMuted("app:chat", true))
    #expect(store.level(level).value == 20)
    #expect(store.mix?.source("app:chat")?.isMuted == true)
    #expect(sent() == [.command(.setLevel(level, 20), profile: RemoteMix.demo.profile, number: 1),
                       .command(.setSourceMuted("app:chat", true), profile: RemoteMix.demo.profile, number: 2)])

    // The Mac has only seen the first. The second stays on screen.
    store.receive(.levels([.init(key: level, level: 20)], acknowledged: 1))
    #expect(store.mix?.source("app:chat")?.isMuted == true)
    // It has seen both, and refused the second.
    store.receive(.levels([], acknowledged: 2))
    #expect(store.mix?.source("app:chat")?.isMuted == false)
    #expect(store.level(level).value == 20)
}

@MainActor
@Test func draggingIsNotPulledBackByOlderAnswers() {
    let (store, _) = connectedStore()
    for value in 30 ... 40 {
        store.perform(.setLevel(level, value))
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
@Test func onlyTheSliderHearsOfItsLevel() {
    let (store, _) = connectedStore()
    nonisolated(unsafe) var redraws = 0
    withObservationTracking { _ = store.mix } onChange: { redraws += 1 }
    store.perform(.setLevel(level, 20))
    store.perform(.setLevel(level, 21))
    store.receive(.levels([.init(key: level, level: 21)], acknowledged: 2))
    #expect(redraws == 0)
    // At 0% it no longer counts as part of what the output plays, which shows elsewhere too.
    store.perform(.setLevel(level, 0))
    #expect(redraws == 1)
}

@MainActor
@Test func nothingIsDoneLaterThanTheUserMeantIt() {
    let (store, sent) = connectedStore()
    store.perform(.setMixing(false))
    store.send = nil
    store.disconnected()
    #expect(store.mix?.isMixing == true)
    let before = sent().count
    store.receive(.mix(.demo, acknowledged: 0))
    #expect(sent().count == before)
    // Nor does it look done while there is nobody to do it.
    store.perform(.setSourceMuted("app:music", true))
    #expect(store.mix?.source("app:music")?.isMuted == false)
}

@MainActor
@Test func demoKeepsItsChanges() {
    let store = MixerStore(demo: .busyDemo)
    store.perform(.stopSend(source: "app:music", output: "room"))
    store.perform(.setLevel(.output("mic"), 250))
    // The profile keeps this one out.
    store.perform(.startSend(source: "app:chat", output: "mic2", device: nil))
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
