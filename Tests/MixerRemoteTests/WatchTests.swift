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
                _ = self.desk.answer(request, status: self.status)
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

/// The wrist goes down just after a question was asked. The phone hears of it with the very next one.
@MainActor
@Test func watchSaysAtOnceWhenTheWristMoves() async throws {
    let pair = Pair()
    pair.watch.start()
    defer { pair.watch.stop() }
    try await pair.until { pair.watch.isConnected }
    let mix = RemoteMix.busyDemo
    let loud = MeterFrame(layout: mix.meterLayout,
                          levels: Array(repeating: 200, count: mix.sources.count + mix.outputs.count))
    pair.watch.store.receive(loud)
    #expect(!pair.watch.meters.isEmpty)
    for isDown in [true, false] {
        try await pair.hold()
        let asked = pair.requests.count
        pair.watch.isDimmed = isDown
        #expect(pair.watch.meters.isEmpty)
        pair.release()
        let start = ContinuousClock.now
        try await pair.until { pair.requests.count > asked + 1 }
        #expect(ContinuousClock.now - start < .milliseconds(500))
        #expect(pair.requests.last?.wantsMeters == !isDown)
        // Late ones don't bring the last levels back.
        if isDown { pair.watch.store.receive(loud) }
        #expect(pair.watch.meters.isEmpty)
    }
}

/// Down and up again while an answer is on its way. What it says about levels is old by then.
@MainActor
@Test func watchDropsLevelsFromBeforeTheWristMoved() async throws {
    let store = MixerStore(demo: .busyDemo), desk = WatchDesk(store)
    let mix = RemoteMix.busyDemo
    var watch: WatchConversation!
    var moves = 0
    watch = WatchConversation { request in
        if moves == 0, !request.needsAll {
            moves += 1
            desk.meters = MeterFrame(layout: mix.meterLayout,
                                     levels: Array(repeating: 200, count: mix.sources.count + mix.outputs.count))
            watch.isDimmed = true
            watch.isDimmed = false
        } else if moves > 0 {
            moves += 1
        }
        return desk.answer(request, status: .connected(mac: "Mac"))
    }
    watch.start()
    defer { watch.stop() }
    let start = ContinuousClock.now
    while moves < 3 {
        try #require(ContinuousClock.now - start < .seconds(5))
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(watch.isConnected && watch.meters.isEmpty)

    // Nobody would send the demo's again.
    let demo = WatchConversation(demo: mix)
    demo.isDimmed = true
    demo.isDimmed = false
    #expect(!demo.meters.isEmpty)
}

/// The screen goes dark before anything has been passed on.
@MainActor
@Test func watchForgetsWhatItNeverSent() async throws {
    let pair = Pair()
    pair.watch.start()
    try await pair.until { pair.watch.isConnected }
    pair.phone.perform(.setOutputMuted("room", true), in: pair.place)
    try await pair.until { pair.watch.store.mix?.output("room")?.isMuted == true }
    try await pair.hold()
    pair.watch.store.perform(.setOutputMuted("room", false), in: pair.place)
    pair.watch.store.perform(.setSourceMuted("input:mic", true), in: pair.place)
    #expect(pair.watch.store.mix?.output("room")?.isMuted == false)
    // It looks done, but the watch knows that it isn't.
    #expect(pair.watch.store.mix?.source("input:mic")?.isMuted == true)
    #expect(pair.watch.store.unansweredMutes == ["input:mic", "room"])
    pair.watch.stop()
    #expect(!pair.watch.isConnected)
    #expect(pair.watch.store.mix?.output("room")?.isMuted == true)
    pair.release()
    pair.watch.start()
    defer { pair.watch.stop() }
    try await pair.until { pair.watch.isConnected }
    // Someone who puts their arm down after a mute counts on it. Anything else would be a surprise by now.
    #expect(pair.phone.mix?.source("input:mic")?.isMuted == true)
    #expect(pair.phone.mix?.output("room")?.isMuted == true)
    #expect(pair.watch.store.mix?.source("input:mic")?.isMuted == true && pair.watch.store.unansweredMutes.isEmpty)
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
