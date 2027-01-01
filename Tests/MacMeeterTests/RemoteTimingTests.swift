import Foundation
@testable import MacMeeter
@testable import MixerRemote
import Network
import Testing

// What the Mac makes of messages that come late or close together. These speak for the phone, word by word.

@MainActor
private final class Speaker {
    let channel: RemoteChannel
    private(set) var mix: RemoteMix?
    private(set) var acknowledged = 0
    /// How often the Mac said that something was done, without saying how things are now.
    private(set) var earlyAnswers = 0
    private(set) var isOver = false
    private var start = ContinuousClock.now

    init(_ rig: RemoteRig) async throws {
        let mac = try await rig.pair()
        try await until { rig.control.ports.control?.rawValue ?? 0 != 0 }
        channel = RemoteChannel(NWConnection(to: rig.endpoint(rig.control.ports.control),
                                             using: RemoteService.parameters(keys: [(mac.phone, mac.key)])))
        channel.onReady = { [weak channel] in
            channel?.send(RemoteMessage.hello(version: remoteProtocolVersion, device: mac.phone))
        }
        channel.onFrame = { [weak self] in self?.hear($0) }
        channel.onEnd = { [weak self] _ in self?.isOver = true }
        channel.start()
        try await until { self.mix != nil }
    }

    func say(_ message: RemoteMessage, late: Double = 0) {
        let end = ContinuousClock.now + .seconds(TimedMessage.patience - late)
        channel.send(TimedMessage(message, expires: (end - start) / .seconds(1)))
    }

    private func hear(_ frame: Frame) {
        guard case let .message(data) = frame, let message = try? JSONDecoder().decode(MacMessage.self, from: data)
        else { return }
        switch message {
        case let .welcome(_, _, time): start = .now - .seconds(time)
        case let .mix(mix, number): (self.mix, acknowledged) = (mix, number)
        case let .levels(_, number):
            if number != acknowledged { earlyAnswers += 1 }
            acknowledged = number
        default: break
        }
    }
}

/// The phone has shown long ago that it wasn't done. What comes after it may count on it, so that isn't done either.
@MainActor
@Test func macDoesNothingLate() async throws {
    let rig = try RemoteRig()
    defer { rig.close() }
    rig.model.profiles.mix.toggleMute(.personal)
    let phone = try await Speaker(rig)
    let place = try #require(phone.mix?.place)
    phone.say(.command(.setLevel(.output("personal"), 40), place: place, number: 1), late: 1)
    try await until { phone.acknowledged == 1 }
    #expect(rig.model.level(.output(.personal)) == 40)
    phone.say(.command(.setLevel(.output("personal"), 5), place: place, number: 2), late: TimedMessage.patience + 0.1)
    phone.say(.command(.setOutputMuted("personal", false), place: place, number: 3))
    try await until { phone.isOver }
    #expect(rig.model.level(.output(.personal)) == 40)
    #expect(rig.model.profiles.mix.busMix(.personal).muted)
    try await until { rig.control.remotes.isEmpty }
}

/// The answer to one message can go out while the next is being done.
@MainActor
@Test func nothingCountsAsDoneBeforeItShows() async throws {
    let rig = try RemoteRig()
    defer { rig.close() }
    let phone = try await Speaker(rig)
    defer { phone.channel.close() }
    let place = try #require(phone.mix?.place)
    for number in 1 ... 40 {
        let mute = number % 2 == 1
        phone.say(.icon(bundleID: "demo.music"))
        phone.say(.command(.setOutputMuted("personal", mute), place: place, number: number))
        try await until { phone.acknowledged == number && phone.mix?.output("personal")?.isMuted == mute }
    }
    #expect(phone.earlyAnswers == 0)
}

/// Watch, phone and Mac, all three. What the watch shows as done has been done on the Mac.
@MainActor
@Test func watchHearsFromTheMacWhatWasDone() async throws {
    let rig = try RemoteRig()
    defer { rig.close() }
    let (client, phone) = try await rig.connect(rig.pair())
    defer { client.stop() }
    let desk = WatchDesk(phone)
    let watch = WatchConversation { desk.answer($0, status: .connected(mac: "Mac")) }
    watch.start()
    defer { watch.stop() }
    try await until { watch.isConnected }
    let mic = try #require(watch.store.mix?.sources.first { $0.kind == .input }), source = Source(rawValue: mic.id)
    for isMuted in [true, false, true] {
        try watch.store.perform(.setSourceMuted(mic.id, isMuted), in: #require(watch.store.mix?.place))
        #expect(watch.store.mix?.source(mic.id)?.isMuted == isMuted)
        #expect(watch.store.unansweredMutes == [mic.id])
        try await until { watch.store.unansweredMutes.isEmpty }
        #expect(watch.store.mix?.source(mic.id)?.isMuted == isMuted)
        #expect(rig.model.profiles.mix.channels[source]?.muted == isMuted)
    }
    for level in 20 ... 40 {
        try watch.store.perform(.setLevel(.output("personal"), level), in: #require(watch.store.mix?.place))
    }
    try await until { !watch.store.isWaiting }
    #expect(rig.model.level(.output(.personal)) == 40 && watch.store.level(.output("personal")).value == 40)
}

@MainActor
@Test func remoteIconsLoadOffMainThreadAndCache() async throws {
    RemoteIcons.resetCache()
    var first: Data?
    var second: Data?
    var missing: Data? = Data([1])
    var done = 0
    RemoteIcons.load(for: "com.apple.finder") { first = $0; done += 1 }
    RemoteIcons.load(for: "com.apple.finder") { second = $0; done += 1 }
    RemoteIcons.load(for: "no.such.macmeeter.app") { missing = $0; done += 1 }
    try await until { done == 3 }
    let png = try #require(first)
    #expect(png.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
    #expect(second == png)
    #expect(missing == nil)

    // A cached icon answers right away, without another trip off the main thread.
    var immediate: Data?
    RemoteIcons.load(for: "com.apple.finder") { immediate = $0 }
    #expect(immediate == png)
}

/// While the watch's wrist is down, the phone turns off meter streaming from the Mac.
@MainActor
@Test func dimmedWatchStopsMacMeterStreaming() async throws {
    let rig = try RemoteRig()
    defer { rig.close() }
    let (client, phone) = try await rig.connect(rig.pair())
    defer { client.stop() }
    let desk = WatchDesk(phone)
    var frames = 0
    phone.onMeters = { _, frame in
        frames += 1
        desk.meters = frame
    }
    let watch = WatchConversation { request in
        client.showMeters(request.wantsMeters)
        return desk.answer(request, status: .connected(mac: "Mac"))
    }
    watch.start()
    defer { watch.stop() }
    try await until { watch.isConnected && frames >= 3 }
    #expect(rig.control.demoTimer != nil)

    // Wrist down: Mac stops its meter timer and sends 0 frames while dimmed.
    watch.isDimmed = true
    try await until { rig.control.demoTimer == nil }
    let atDim = frames
    try await Task.sleep(for: .milliseconds(350))
    #expect(frames == atDim)

    // Wrist up: Mac resumes streaming meters immediately.
    watch.isDimmed = false
    try await until { rig.control.demoTimer != nil && frames > atDim + 2 }
}
