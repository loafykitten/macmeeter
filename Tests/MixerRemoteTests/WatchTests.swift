import Foundation
@testable import MixerRemote
import Testing

private let level = RemoteLevel.output("personal")

/// A phone with a mixer of its own, and the watch that asks it.
@MainActor
private final class Pair {
    let phone = MixerStore(demo: .busyDemo)
    private(set) var desk: WatchDesk
    private(set) var watch: WatchConversation!
    var status = WatchUpdate.Status.connected(mac: "Mac")
    var isReachable = true
    private var isHeld = false
    /// Whether a question is on its way that `hold` keeps there.
    private var isAsking = false
    private(set) var requests: [WatchRequest] = []
    private(set) var updates: [WatchUpdate] = []

    init() {
        desk = WatchDesk(phone)
        // The last question can outlive the test.
        watch = WatchConversation { [weak self] request in
            while self?.isHeld == true {
                self?.isAsking = true
                try? await Task.sleep(for: .milliseconds(1))
            }
            self?.isAsking = false
            guard let self, self.isReachable else { return nil }
            self.requests.append(request)
            if request.isLast {
                self.desk = WatchDesk(self.phone)
                return nil
            }
            let update = self.desk.answer(request, status: self.status)
            self.updates.append(update)
            return update
        }
    }

    var place: RemotePlace {
        RemoteMix.busyDemo.place
    }

    /// Keep the next question on its way, as Bluetooth does, and wait until the watch has asked it.
    func hold() async throws {
        isHeld = true
        watch.hurry()
        try await until { isAsking }
    }

    func release() {
        isHeld = false
    }

    func until(_ condition: () -> Bool) async throws {
        let start = ContinuousClock.now
        while !condition() {
            try #require(ContinuousClock.now - start < .seconds(5))
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

@MainActor
@Test func watchHearsOnlyWhatChanged() async throws {
    let pair = Pair()
    #expect(!pair.watch.isConnected)
    pair.watch.start()
    defer { pair.watch.stop() }
    try await pair.until { pair.watch.isConnected }
    #expect(pair.watch.store.mix?.sources.count == RemoteMix.busyDemo.sources.count)
    // Those are for a bigger screen.
    #expect(pair.watch.store.mix?.notices.isEmpty == true)
    try await pair.until { pair.updates.count > 2 }
    #expect(pair.updates.dropFirst().allSatisfy { $0.messages.isEmpty })

    // Someone moves a slider on the phone.
    pair.phone.perform(.setLevel(level, 12), in: pair.place)
    try await pair.until { pair.watch.store.level(level).value == 12 }
    guard case .levels = pair.updates.last(where: { !$0.messages.isEmpty })?.messages.first else {
        Issue.record("Levels travel alone")
        return
    }
    pair.phone.perform(.setSourceMuted("app:music", true), in: pair.place)
    try await pair.until { pair.watch.store.mix?.source("app:music")?.isMuted == true }
}

@MainActor
@Test func watchChangesWhatThePhoneShows() async throws {
    let pair = Pair()
    pair.watch.start()
    defer { pair.watch.stop() }
    try await pair.until { pair.watch.isConnected }
    try await pair.hold()
    // A turn of the crown while an answer is on its way.
    for value in 20 ... 40 {
        pair.watch.store.perform(.setLevel(level, value), in: pair.place)
    }
    pair.watch.store.perform(.setOutputMuted("personal", true), in: pair.place)
    #expect(pair.watch.store.level(level).value == 40)
    pair.release()
    try await pair.until { pair.phone.mix?.output("personal")?.isMuted == true && !pair.watch.store.isWaiting }
    #expect(pair.phone.level(level).value == 40)
    #expect(pair.requests.flatMap { $0.messages }.count == 2)
}

/// Turned down and then unmuted mustn't become unmuted and then turned down. Nor may one slider overtake another: an
/// output that went down before its source went up would play at full level for a moment.
@MainActor
@Test func watchKeepsTheOrderOfWhatMatters() async throws {
    let pair = Pair()
    pair.phone.perform(.setOutputMuted("personal", true), in: pair.place)
    pair.watch.start()
    defer { pair.watch.stop() }
    try await pair.until { pair.watch.isConnected }
    try await pair.hold()
    let wishes: [RemoteCommand] = [
        .setLevel(level, 9), .setLevel(level, 5), .setLevel(.send(source: "app:music", output: "personal"), 100),
        .setLevel(level, 6), .setOutputMuted("personal", false), .setLevel(level, 11), .setLevel(level, 12)
    ]
    for wish in wishes {
        pair.watch.store.perform(wish, in: pair.place)
    }
    pair.release()
    try await pair.until { pair.phone.level(level).value == 12 }
    let heard: [RemoteCommand] = pair.requests.flatMap(\.messages).compactMap { message in
        guard case let .command(command, _, _) = message else { return nil }
        return command
    }
    #expect(heard == [wishes[1], wishes[2], wishes[3], wishes[4], wishes[6]])
}

/// A view can still act while it leaves the screen. By the next time, nobody remembers asking.
@MainActor
@Test func watchIgnoresWhatIsAskedWhileItIsAway() async throws {
    let pair = Pair()
    pair.phone.perform(.setOutputMuted("personal", true), in: pair.place)
    pair.watch.store.wantIcon("demo.music")
    pair.watch.store.perform(.setOutputMuted("personal", false), in: pair.place)
    pair.watch.start()
    try await pair.until { pair.watch.isConnected }
    pair.watch.stop()
    pair.watch.store.perform(.setOutputMuted("personal", false), in: pair.place)
    #expect(!pair.watch.store.isWaiting && !pair.watch.store.isLive)
    pair.watch.start()
    defer { pair.watch.stop() }
    try await pair.until { pair.watch.isConnected && pair.requests.count { $0.messages.isEmpty } > 3 }
    #expect(pair.phone.mix?.output("personal")?.isMuted == true)
    // Icons are no surprise.
    #expect(pair.requests.flatMap(\.messages).allSatisfy { $0 == .icon(bundleID: "demo.music") })
    #expect(!pair.requests.flatMap(\.messages).isEmpty)
}

/// The screen goes dark before a mute has been passed on.
@MainActor
@Test func watchForgetsWhatItNeverSent() async throws {
    let pair = Pair()
    pair.watch.start()
    try await pair.until { pair.watch.isConnected }
    try await pair.hold()
    pair.watch.store.perform(.setOutputMuted("personal", true), in: pair.place)
    #expect(pair.watch.store.mix?.output("personal")?.isMuted == true)
    pair.watch.stop()
    #expect(!pair.watch.isConnected)
    #expect(pair.watch.store.mix?.output("personal")?.isMuted == false)
    pair.release()
    pair.watch.start()
    defer { pair.watch.stop() }
    try await pair.until { pair.watch.isConnected }
    #expect(pair.phone.mix?.output("personal")?.isMuted == false)
    #expect(pair.watch.store.mix?.output("personal")?.isMuted == false)
}

@MainActor
@Test func watchSaysWhenThePhoneOrTheMacIsGone() async throws {
    let pair = Pair()
    pair.watch.start()
    defer { pair.watch.stop() }
    try await pair.until { pair.watch.isConnected }
    pair.status = .connecting(mac: "Mac")
    try await pair.until { pair.watch.state == .connecting(mac: "Mac") }
    pair.isReachable = false
    try await pair.until { pair.watch.state == .noPhone }
    pair.phone.perform(.setSourceMuted("app:game", true), in: pair.place)
    pair.isReachable = true
    pair.status = .connected(mac: "Mac")
    try await pair.until { pair.watch.isConnected }
    // It missed an answer, so it asked for everything.
    #expect(pair.watch.store.mix?.source("app:game")?.isMuted == true)
}

@MainActor
@Test func watchDoesNotWaitForEver() async throws {
    var asked = 0
    let watch = WatchConversation(patience: .milliseconds(50)) { _ in
        asked += 1
        // The first one never comes back.
        if asked == 1 { try? await Task.sleep(for: .seconds(60)) }
        return WatchUpdate(status: .connected(mac: "Mac"), messages: [.mix(.demo, acknowledged: 0)])
    }
    watch.start()
    defer { watch.stop() }
    let start = ContinuousClock.now
    while !watch.isConnected {
        try #require(ContinuousClock.now - start < .seconds(5))
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(asked > 1)
}

/// The phone was slow to wake up. By now the user has long put their arm down.
@MainActor
@Test func oldWishesAreDropped() {
    let phone = MixerStore(demo: .demo)
    var request = WatchRequest(messages: [.command(.setMixing(false), place: RemoteMix.demo.place, number: 3)])
    request.date = .now - 60
    #expect(WatchDesk(phone).answer(request, status: .connected(mac: "Mac")).wasLate)
    #expect(phone.mix?.isMixing == true)
    request.date = .now
    #expect(!WatchDesk(phone).answer(request, status: .connected(mac: "Mac")).wasLate)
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
    let down = RemoteMessage.command(.setLevel(level, 5), place: mix.place, number: 1)
    _ = desk.answer(WatchRequest(messages: [down], needsAll: true), status: status)
    #expect(sent == [down])
    // Back before the watch asks again.
    phone.disconnected()
    phone.receive(.mix(mix, acknowledged: 0))
    let unmute = RemoteMessage.command(.setOutputMuted("personal", false), place: mix.place, number: 2)
    let update = desk.answer(WatchRequest(messages: [unmute]), status: status)
    #expect(update.wasLate && sent == [down])
    #expect(update.messages == [.levels([.init(key: level, level: 85)], acknowledged: 2)])
    // Now that it knows, it can ask again.
    #expect(!desk.answer(WatchRequest(messages: [unmute]), status: status).wasLate)
    #expect(sent.count == 2)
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
    let late = RemoteMessage.command(.setOutputMuted("personal", false), place: seen, number: 5)
    let update = WatchDesk(phone).answer(WatchRequest(messages: [late], needsAll: true), status: .connected(mac: "Mac"))
    #expect(sent.isEmpty && phone.refusal == nil)
    #expect(phone.mix?.output("personal")?.isMuted == true)
    // It hears that the command is over, and how things are.
    var shown = mix
    shown.footnote = ""
    #expect(update.messages == [.mix(shown, acknowledged: 5)])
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
