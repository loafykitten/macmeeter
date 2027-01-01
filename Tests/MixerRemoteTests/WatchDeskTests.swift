import Foundation
@testable import MixerRemote
import Testing

// The phone's side of the watch: what it passes on, and what it says became of it.

private let level = RemoteLevel.output("personal")

/// The phone was slow to wake up. By now the user has long put their arm down.
@MainActor
@Test func oldWishesAreDropped() {
    let phone = MixerStore(demo: .demo)
    let desk = WatchDesk(phone), status = WatchUpdate.Status.connected(mac: "Mac")
    var request = WatchRequest(messages: [.command(.setMixing(false), place: RemoteMix.demo.place, number: 3)])
    // A desk that has just been set up doesn't know what the watch has seen.
    #expect(desk.answer(request, status: status).startsOver)
    request.date = .now - 60
    #expect(desk.answer(request, status: status).startsOver)
    #expect(phone.mix?.isMixing == true)
    request.date = .now
    #expect(!desk.answer(request, status: status).startsOver)
    #expect(phone.mix?.isMixing == false)
}

/// Someone turns an output down, which takes seconds to arrive, and unmutes it meanwhile. That would be too loud.
@MainActor
@Test func lateWishesTakeLaterOnesAlong() async throws {
    let phone = MixerStore(demo: .demo), desk = WatchDesk(phone), place = RemoteMix.demo.place
    phone.perform(.setOutputMuted("personal", true), in: place)
    var watch: WatchConversation!
    var asked = 0, late = 0
    watch = WatchConversation { request in
        var request = request
        asked += 1
        if !request.messages.isEmpty, late == 0 {
            late = asked
            watch.store.perform(.setOutputMuted("personal", false), in: place)
            request.date -= WatchRequest.limit + 0.1
        }
        return desk.answer(request, status: .connected(mac: "Mac"))
    }
    func until(_ condition: () -> Bool) async throws {
        let start = ContinuousClock.now
        while !condition() {
            try #require(ContinuousClock.now - start < .seconds(5))
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    watch.start()
    defer { watch.stop() }
    try await until { watch.isConnected }
    watch.store.perform(.setLevel(level, 3), in: place)
    try await until { late > 0 && asked > late + 2 }
    for store in [phone, watch.store] {
        #expect(store.level(level).value == 85)
        #expect(store.mix?.output("personal")?.isMuted == true)
    }
    #expect(watch.isConnected && watch.store.isLive && !watch.store.isWaiting)
}

/// The watch has been told that an output went down, but the phone lost its connection before the Mac heard of it.
@MainActor
@Test func watchCannotCountOnWhatTheMacNeverHeard() {
    let phone = MixerStore(), desk = WatchDesk(phone), status = WatchUpdate.Status.connected(mac: "Mac")
    var mix = RemoteMix.demo
    mix.outputs[0].isMuted = true
    var sent: [RemoteMessage] = []
    phone.receive(.mix(mix, acknowledged: 0))
    phone.send = { sent.append($0) }
    _ = desk.answer(WatchRequest(needsAll: true), status: status)
    let down = RemoteMessage.command(.setLevel(level, 5), place: mix.place, number: 1)
    // It isn't done until the Mac says so.
    #expect(desk.answer(WatchRequest(messages: [down]), status: status).messages.isEmpty)
    #expect(sent == [down])
    // Back before the watch asks again.
    phone.disconnected()
    phone.receive(.mix(mix, acknowledged: 0))
    let unmute = RemoteMessage.command(.setOutputMuted("personal", false), place: mix.place, number: 2)
    let update = desk.answer(WatchRequest(messages: [unmute]), status: status)
    #expect(update.startsOver && sent == [down])
    // Now that it knows, it can ask again.
    #expect(!desk.answer(WatchRequest(messages: [unmute]), status: status).startsOver)
    #expect(sent.count == 2)
    mix.outputs[0].isMuted = false
    phone.receive(.mix(mix, acknowledged: 2))
    guard case .mix(_, acknowledged: 2) = desk.answer(WatchRequest(), status: status).messages.first else {
        Issue.record("The watch waits for ever")
        return
    }
}

/// The phone knows more than the watch: another device is in that output now.
@MainActor
@Test func watchCannotUnmuteAnotherDevice() {
    let phone = MixerStore()
    var sent: [RemoteMessage] = []
    phone.send = { sent.append($0) }
    var mix = RemoteMix.demo
    mix.outputs[0].device = "headphones"
    mix.outputs[0].isMuted = true
    let seen = mix.place
    mix.outputs[0].device = "speakers"
    phone.receive(.mix(mix, acknowledged: 0))
    let desk = WatchDesk(phone)
    var shown = mix
    shown.notices = []
    shown.footnote = ""
    #expect(desk.answer(WatchRequest(needsAll: true), status: .connected(mac: "Mac")).messages
        == [.mix(shown, acknowledged: 0)])
    let late = RemoteMessage.command(.setOutputMuted("personal", false), place: seen, number: 5)
    let update = desk.answer(WatchRequest(messages: [late]), status: .connected(mac: "Mac"))
    #expect(sent.isEmpty && phone.refusal == nil)
    #expect(phone.mix?.output("personal")?.isMuted == true)
    // It hears that the command is over.
    #expect(update.messages == [.levels([], acknowledged: 5)])
}

/// It is started again while the phone still remembers the last time, and counts from 1 again.
@MainActor
@Test func restartedWatchIsNotAnsweredForTheLastOne() {
    let phone = MixerStore(), desk = WatchDesk(phone), status = WatchUpdate.Status.connected(mac: "Mac")
    var mix = RemoteMix.demo
    phone.receive(.mix(mix, acknowledged: 0))
    phone.send = { _ in }
    func ask(_ commands: (RemoteCommand, Int)..., needsAll: Bool = false) -> [MacMessage] {
        let messages = commands.map { RemoteMessage.command($0, place: mix.place, number: $1) }
        return desk.answer(WatchRequest(messages: messages, needsAll: needsAll), status: status).messages
    }
    _ = ask(needsAll: true)
    _ = ask((.setOutputMuted("room", true), 9))
    mix.outputs[1].isMuted = true
    phone.receive(.mix(mix, acknowledged: 1))
    _ = ask()

    let watch = MixerStore()
    ask(needsAll: true).forEach(watch.receive)
    watch.send = { _ in }
    watch.perform(.setOutputMuted("personal", true), in: mix.place)
    mix.outputs[1].level = 10
    phone.receive(.mix(mix, acknowledged: 1))
    ask((.setOutputMuted("personal", true), 1)).forEach(watch.receive)
    #expect(watch.isWaiting && watch.unansweredMutes == ["personal"])
    mix.outputs[0].isMuted = true
    phone.receive(.mix(mix, acknowledged: 2))
    ask().forEach(watch.receive)
    #expect(!watch.isWaiting && watch.mix?.output("personal")?.isMuted == true)
}

@Test func watchMessagesSurviveBluetooth() throws {
    let request = WatchRequest(
        messages: [.command(.setLevel(level, 4), place: RemoteMix.demo.place, number: 9)],
        needsAll: true
    )
    #expect(try WatchCoder.decode(WatchRequest.self, from: #require(WatchCoder.encode(request))) == request)
    let frame = MeterFrame(layout: 7, levels: [1, 2, 255])
    let update = WatchUpdate(
        status: .connected(mac: "Mac"),
        messages: [.mix(.busyDemo, acknowledged: 1)],
        meters: frame
    )
    let data = try #require(WatchCoder.encode(update))
    #expect(WatchCoder.decode(WatchUpdate.self, from: data) == update)
    #expect(WatchCoder.decode(WatchUpdate.self, from: data)?.meters == frame)
    // Well under what WatchConnectivity takes in one message.
    #expect(data.count < 4000)
    #expect(WatchCoder.decode(WatchUpdate.self, from: Data([1, 2, 3])) == nil)
}
