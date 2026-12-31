import Foundation
@testable import MixerRemote
import Testing

private let level = RemoteLevel.output("personal")

@MainActor
@Test func watchHearsOnlyWhatChanged() throws {
    var feed = WatchFeed()
    let watch = MixerStore()
    var mix = RemoteMix.busyDemo
    func tell() throws -> MacMessage? {
        let message = feed.next(mix)
        if let message { watch.receive(message) }
        return message
    }
    guard case .mix = try tell() else {
        Issue.record("It starts with everything")
        return
    }
    #expect(watch.mix?.sources.count == mix.sources.count)
    // Those are for a bigger screen.
    #expect(watch.mix?.notices.isEmpty == true)
    #expect(try tell() == nil)

    mix.apply(.setLevel(level, 12))
    mix.apply(.setLevel(.send(source: "app:music", output: "mic"), 99))
    guard case let .levels(changes, _) = try tell() else {
        Issue.record("Levels travel alone")
        return
    }
    #expect(changes.count == 2)
    #expect(watch.latest?.output("personal")?.level == 12)
    #expect(watch.latest?.source("app:music")?.send(to: "mic").level == 99)

    mix.apply(.setSourceMuted("app:music", true))
    guard case .mix = try tell() else {
        Issue.record("Anything else brings it all")
        return
    }
    // A new notice is no news here.
    mix.notices = []
    #expect(try tell() == nil)
}

@MainActor
@Test func watchLearnsThatACommandWasPassedOn() {
    var feed = WatchFeed()
    _ = feed.next(.demo)
    feed.acknowledge(3)
    #expect(feed.next(.demo) == .levels([], acknowledged: 3))
    #expect(feed.next(.demo) == nil)
}

/// The screen goes dark before a mute has been passed on.
@MainActor
@Test func watchForgetsWhatItNeverSent() {
    let watch = MixerStore()
    watch.send = { _ in }
    var feed = WatchFeed()
    if let message = feed.next(.demo) { watch.receive(message) }
    watch.perform(.setOutputMuted("personal", true))
    #expect(watch.mix?.output("personal")?.isMuted == true)
    watch.disconnected()
    feed = WatchFeed()
    if let message = feed.next(.demo) { watch.receive(message) }
    #expect(watch.mix?.output("personal")?.isMuted == false)
}

@Test func watchMessagesSurviveBluetooth() throws {
    let request = WatchRequest(messages: [.command(.setLevel(level, 4), profile: UUID(), number: 9)], needsAll: true)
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
