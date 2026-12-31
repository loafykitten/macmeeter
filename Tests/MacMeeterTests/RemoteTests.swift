import Foundation
@testable import MacMeeter
import MixerEngine
@testable import MixerRemote
import Network
import Testing

// A phone's client and a Mac's mixer, talking over this Mac's own loopback.

@MainActor
struct RemoteRig {
    let model: MixerModel
    let control: RemoteControl
    let defaults: UserDefaults
    private let suite = "MacMeeterTests." + UUID().uuidString

    init(_ profiles: Profiles = .demo(hardware: .fixture)) throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        let store = ProfileStore(defaults: defaults, preview: nil)
        store.save(profiles)
        let hardware = profiles.mix.hardware
        model = MixerModel(store: store, demo: true, readHardware: { hardware }, center: NotificationCenter())
        control = RemoteControl(model: model, defaults: defaults, isLocal: true)
    }

    func close() {
        control.shutDown()
        defaults.removePersistentDomain(forName: suite)
    }

    /// Pair a new phone the way a user does.
    func pair() async throws -> PairedMac {
        control.pairing.start()
        try await until { control.ports.pairing?.rawValue ?? 0 != 0 }
        let phone = PairingClient(deviceName: "Test iPhone")
        phone.pair(at: endpoint(control.ports.pairing), name: "Mac")
        try await until { if case .comparing = phone.state { true } else { false } }
        guard case let .comparing(_, code) = phone.state else { throw Failure.unexpected }
        try #require(control.pairing.state == .comparing(name: "Test iPhone", code: code))
        control.pairing.allow()
        try await until { if case .paired = phone.state { true } else { false } }
        guard case let .paired(mac) = phone.state else { throw Failure.unexpected }
        return mac
    }

    func connect(_ mac: PairedMac) async throws -> (client: RemoteClient, store: MixerStore) {
        try await until { control.ports.control?.rawValue ?? 0 != 0 }
        let store = MixerStore()
        let client = RemoteClient(mac, store: store)
        client.start(at: endpoint(control.ports.control))
        try await until { client.state == .connected && store.mix != nil }
        return (client, store)
    }

    func endpoint(_ port: NWEndpoint.Port?) -> NWEndpoint {
        .hostPort(host: "127.0.0.1", port: port ?? .any)
    }
}

private enum Failure: Error {
    case unexpected, timeout
}

@MainActor
func until(_ condition: () -> Bool) async throws {
    let start = ContinuousClock.now
    while !condition() {
        guard ContinuousClock.now - start < .seconds(10) else { throw Failure.timeout }
        try await Task.sleep(for: .milliseconds(5))
    }
}

@MainActor
@Test func pairedPhoneControlsTheMixer() async throws {
    let rig = try RemoteRig()
    defer { rig.close() }
    let mac = try await rig.pair()
    let (client, store) = try await rig.connect(mac)
    defer { client.stop() }
    #expect(rig.control.connected.count == 1)
    #expect(store.latest == RemoteMix(rig.model))
    try await until { !store.options.apps.isEmpty }
    #expect(store.options == RemoteOptions(rig.model))

    let level = RemoteLevel.send(source: Source.music.rawValue, output: "personal")
    try store.perform(.setLevel(level, 12), in: #require(store.latest?.place))
    try store.perform(.setSourceMuted(Source.chat.rawValue, true), in: #require(store.latest?.place))
    try store.perform(.stopSend(source: Source.music.rawValue, output: "room"), in: #require(store.latest?.place))
    try await until { rig.model.profiles.mix.channels[.chat]?.muted == true }
    #expect(rig.model.profiles.mix.send(.music, .personal).level == 12)
    try await until { !rig.model.profiles.mix.send(.music, .room).enabled }

    // And the other way round: a slider moves on the Mac.
    let shown = store.level(level)
    rig.model.setLevel(77, for: .send(.music, .personal))
    rig.model.profiles.mix.addDesktop()
    try await until { store.mix?.source("desktop") != nil }
    #expect(shown.value == 77)
}

@MainActor
@Test func commandsForAnotherProfileAreRefused() async throws {
    let rig = try RemoteRig()
    defer { rig.close() }
    let mac = try await rig.pair()
    let (client, store) = try await rig.connect(mac)
    defer { client.stop() }
    let first = rig.model.profiles.selected
    // The Mac moves on while the phone still shows the first.
    rig.model.profiles.create("Second", copyCurrent: true)
    try store.perform(.setSourceMuted(Source.music.rawValue, true), in: #require(store.latest?.place))
    try await until { store.refusal != nil && store.mix?.profile == rig.model.profiles.selected }
    #expect(rig.model.profiles.mix.channels[.music]?.muted == false)
    #expect(store.mix?.source(Source.music.rawValue)?.isMuted == false)
    try store.perform(.selectProfile(first), in: #require(store.latest?.place))
    try await until { rig.model.profiles.selected == first }
}

@MainActor
@Test func removedPhoneIsForgottenAndOthersComeBack() async throws {
    let rig = try RemoteRig()
    defer { rig.close() }
    let first = try await rig.pair(), second = try await rig.pair()
    #expect(rig.control.devices.count == 2)
    let (gone, _) = try await rig.connect(first), (kept, _) = try await rig.connect(second)
    defer { gone.stop(); kept.stop() }
    let old = rig.control.ports.control
    let removed = try #require(rig.control.devices.first { $0.id == first.phone })
    rig.control.remove(removed)
    try await until { rig.control.ports.control.map { $0.rawValue != 0 && $0 != old } ?? false }
    // Without Bonjour the clients can't learn the new port by themselves.
    gone.stop()
    kept.stop()
    gone.start(at: rig.endpoint(rig.control.ports.control))
    kept.start(at: rig.endpoint(rig.control.ports.control))
    try await until { gone.state == .forgotten && kept.state == .connected }
}

@MainActor
@Test func strangersGetNowhere() async throws {
    let rig = try RemoteRig()
    defer { rig.close() }
    let mac = try await rig.pair()
    try await until { rig.control.ports.control?.rawValue ?? 0 != 0 }
    let guess = PairedMac(mac: mac.mac, phone: mac.phone, key: Data(repeating: 1, count: 32))
    let client = RemoteClient(guess, store: MixerStore())
    client.start(at: rig.endpoint(rig.control.ports.control))
    defer { client.stop() }
    try await until { client.state == .forgotten }
    #expect(rig.control.connected.isEmpty)
    // Turned off, there is nothing to connect to.
    rig.control.setOn(false)
    #expect(rig.control.ports.control == nil)
}

@MainActor
@Test func refusedPhoneIsTold() async throws {
    let rig = try RemoteRig()
    defer { rig.close() }
    rig.control.pairing.start()
    try await until { rig.control.ports.pairing?.rawValue ?? 0 != 0 }
    let phone = PairingClient(deviceName: "Stranger")
    phone.pair(at: rig.endpoint(rig.control.ports.pairing), name: "Mac")
    try await until { if case .comparing = rig.control.pairing.state { true } else { false } }
    rig.control.pairing.refuse()
    #expect(!rig.control.isOn)
    try await until { phone.state == .failed(.declined(mac: "Mac")) }
    #expect(rig.control.devices.isEmpty)
    #expect(rig.control.pairing.state == .waiting)
}

@MainActor
@Test func levelsAreReadOnlyWhileARemoteShowsThem() async throws {
    let rig = try RemoteRig()
    defer { rig.close() }
    let mac = try await rig.pair()
    let (client, store) = try await rig.connect(mac)
    defer { client.stop() }
    var frames = 0
    store.onMeters = { _, _ in frames += 1 }
    client.showMeters(true)
    try await until { frames > 5 }
    client.showMeters(false)
    try await Task.sleep(for: .milliseconds(200))
    let last = frames
    try await Task.sleep(for: .milliseconds(300))
    #expect(frames == last)
}

/// Everything a remote can ask for besides levels, straight to the model.
@MainActor
@Test func editsFollowTheWindowsRules() throws {
    let rig = try RemoteRig()
    defer { rig.close() }
    let model = rig.model
    func perform(_ command: RemoteCommand) -> String? {
        model.perform(command, in: model.place)
    }
    #expect(perform(.createProfile(name: "  Untitled ")) != nil)
    #expect(perform(.createProfile(name: " ")) != nil)
    #expect(perform(.duplicateProfile(name: "Evening")) == nil)
    #expect(model.profiles.current.name == "Evening")
    #expect(perform(.renameProfile(name: "Night")) == nil)
    #expect(perform(.deleteProfile(model.profiles.selected)) == nil)
    #expect(perform(.deleteProfile(model.profiles.selected)) != nil)

    #expect(perform(.addApp(bundleID: "not.running")) != nil)
    #expect(perform(.addApp(bundleID: AppInfo.gameApp.bundleID)) == nil)
    #expect(perform(.removeSource(Source.gameApp.rawValue)) == nil)
    #expect(perform(.removeSource(Source.gameApp.rawValue)) != nil)

    #expect(perform(.addVirtualOutput(name: "Calls", shared: nil, excluded: [Source.chat.rawValue])) == nil)
    let calls = try #require(model.profiles.mix.virtualBuses.last)
    #expect(perform(.startSend(source: Source.chat.rawValue, output: calls.key)) == nil)
    #expect(!model.profiles.mix.send(.chat, calls).enabled)
    #expect(perform(.editVirtualOutput(calls.key, name: "Virtual Mic", exclude: [], include: [])) != nil)
    #expect(perform(.editVirtualOutput(calls.key, name: "Meetings", exclude: [], include: [])) == nil)
    #expect(model.profiles.mix.busMix(calls).name == "Meetings")
    #expect(perform(.removeOutput(calls.key)) == nil)
    #expect(perform(.editPhysicalOutput("personal", name: "Cans", symbol: "headphones")) == nil)
    #expect(model.profiles.mix.busMix(.personal).name == "Cans")

    // Switches say what they should become, so asking twice changes nothing.
    #expect(perform(.setOutputMuted("room", true)) == nil)
    #expect(perform(.setOutputMuted("room", true)) == nil)
    #expect(model.profiles.mix.busMix(.room).muted)
}

@MainActor
@Test func channelsPickedFromAnOldListAreRefused() throws {
    let rig = try RemoteRig()
    defer { rig.close() }
    let input = try #require(rig.model.profiles.mix.sources.first { $0.isInput })
    let device = try #require(rig.model.profiles.mix.channels[input]?.device)
    let names = try #require(rig.model.profiles.mix.hardware.channelNames[device.id])
    func edit(_ names: [String]) -> String? {
        rig.model.perform(.editInput(source: input.rawValue, name: "Mic", symbol: "mic.fill",
                                     channels: .init(channels: [0], names: names),
                                     heardIn: Set(rig.model.profiles.mix.buses.map(\.key))),
                          in: rig.model.place)
    }
    #expect(edit(names + ["Loopback"]) != nil)
    #expect(rig.model.profiles.mix.name(input) != "Mic")
    #expect(edit(names) == nil)
    #expect(rig.model.profiles.mix.channels[input]?.inputChannels == .mono(0))
}

@MainActor
@Test func secondPhoneGetsANameOfItsOwn() async throws {
    let rig = try RemoteRig()
    defer { rig.close() }
    _ = try await rig.pair()
    _ = try await rig.pair()
    #expect(rig.control.devices.map(\.name.name) == ["Test iPhone", "Test iPhone 2"])
}

@Test func longNamesAreToldApart() throws {
    let suite = "MacMeeterTests." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    var settings = RemoteSettings(defaults: defaults)
    let long = String(repeating: "A", count: 60)
    let names = (0 ..< 12)
        .map { _ in settings.add(PairedDevice(name: PairedName(id: UUID(), name: long), key: Data())) }
    #expect(Set(names).count == 12)
    #expect(settings.devices.map(\.name.name) == names)
}

/// Someone without a key can connect, but that is all.
@MainActor
@Test func silentStrangerDoesNotStay() async throws {
    let rig = try RemoteRig()
    defer { rig.close() }
    _ = try await rig.pair()
    try await until { rig.control.ports.control?.rawValue ?? 0 != 0 }
    let connection = NWConnection(to: rig.endpoint(rig.control.ports.control), using: .tcp)
    nonisolated(unsafe) var isOver = false
    connection.start(queue: .main)
    connection.receive(minimumIncompleteLength: 1, maximumLength: 10) { _, _, isComplete, error in
        isOver = isComplete || error != nil
    }
    let start = ContinuousClock.now
    while !isOver, ContinuousClock.now - start < .seconds(15) {
        try await Task.sleep(for: .milliseconds(50))
    }
    #expect(isOver)
}

/// The only one there is. With nobody left to let in, the Mac stops listening, so it can't be turned away later.
@MainActor
@Test func removedPhoneIsToldAtOnce() async throws {
    let rig = try RemoteRig()
    defer { rig.close() }
    let mac = try await rig.pair()
    let (client, store) = try await rig.connect(mac)
    defer { client.stop() }
    let device = try #require(rig.control.devices.first)
    rig.control.remove(device)
    try await until { client.state == .forgotten }
    let before = store.latest
    try store.perform(.setSourceMuted(Source.music.rawValue, true), in: #require(store.latest?.place))
    #expect(store.latest == before)
}

@MainActor
@Test func cancellingLeavesRemoteControlOff() async throws {
    let rig = try RemoteRig()
    defer { rig.close() }
    _ = try await rig.pair()
    rig.control.setOn(false)
    rig.control.pairing.start()
    #expect(!rig.control.isOn)
    rig.control.pairing.stop()
    #expect(!rig.control.isOn && rig.control.ports.control == nil)
}

/// Says hello, and then only what a test tells it to.
@MainActor
private final class SlowMac {
    let listener: NWListener
    private(set) var channel: RemoteChannel?
    private(set) var received: [TimedMessage] = []
    private let start = ContinuousClock.now

    init(for mac: PairedMac) throws {
        let parameters = RemoteService.parameters(keys: [(mac.phone, mac.key)])
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated { self?.accept(RemoteChannel(connection)) }
        }
        listener.start(queue: .main)
    }

    var time: Double {
        (ContinuousClock.now - start) / .seconds(1)
    }

    func close() {
        listener.cancel()
        channel?.close()
    }

    private func accept(_ new: RemoteChannel) {
        channel = new
        new.onFrame = { [weak self] in self?.hear($0) }
        new.start()
    }

    private func hear(_ frame: Frame) {
        guard case let .message(data) = frame else { return }
        if case .hello = try? JSONDecoder().decode(RemoteMessage.self, from: data) {
            channel?.send(MacMessage.welcome(version: remoteProtocolVersion, name: "Slow Mac", time: time))
        } else if let message = try? JSONDecoder().decode(TimedMessage.self, from: data) {
            received.append(message)
        }
    }
}

/// After a break, what the phone still shows is from before. Nobody may act on that.
@MainActor
@Test func nothingWorksUntilTheMacHasSaidHowThingsAre() async throws {
    let rig = try RemoteRig()
    defer { rig.close() }
    let mac = try await rig.pair()
    let (client, store) = try await rig.connect(mac)
    client.stop()
    defer { client.stop() }
    let slow = try SlowMac(for: mac)
    defer { slow.close() }
    try await until { slow.listener.port?.rawValue ?? 0 != 0 }
    client.start(at: rig.endpoint(slow.listener.port))
    try await until { client.macName == "Slow Mac" }
    #expect(client.state == .connecting && store.mix != nil && !store.isLive)
    try store.perform(.setMixing(false), in: #require(store.latest?.place))
    #expect(store.latest?.isMixing == true)
    slow.channel?.send(MacMessage.mix(.demo, acknowledged: 0))
    try await until { client.state == .connected }
    #expect(slow.received.isEmpty && store.isLive)

    // It gives up on a silent Mac after three seconds, so the Mac may not do this any later than that.
    client.showMeters(true)
    let end = slow.time + TimedMessage.patience
    try await Task.sleep(for: .seconds(1))
    try store.perform(.setMixing(false), in: #require(store.latest?.place))
    try await until { slow.received.count == 2 }
    #expect(abs(slow.received[1].expires - end) < 0.3)
}
