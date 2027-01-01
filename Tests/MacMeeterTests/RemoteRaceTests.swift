import Foundation
@testable import MacMeeter
import MixerEngine
@testable import MixerRemote
import Testing

// What a remote shows is always a little behind. These change something on the Mac between the question and the answer.

@MainActor
final class RaceRig {
    let model: MixerModel
    var hardware: Hardware
    private let defaults: UserDefaults
    private let suite = "MacMeeterTests." + UUID().uuidString

    init(_ profiles: Profiles = .demo(hardware: .fixture)) throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        let store = ProfileStore(defaults: defaults, preview: nil)
        store.save(profiles)
        hardware = profiles.mix.hardware
        nonisolated(unsafe) var read: () -> Hardware = { Hardware() }
        // Not the demo, whose notices are made up. Without an engine it makes no sound either.
        let first = hardware
        read = { first }
        model = MixerModel(store: store, demo: false, readHardware: { read() }, center: NotificationCenter())
        read = { [unowned self] in MainActor.assumeIsolated { self.hardware } }
    }

    func close() {
        defaults.removePersistentDomain(forName: suite)
    }

    /// What a remote that has just been told everything sees.
    var seen: RemoteMix {
        RemoteMix(model)
    }

    /// Ask as someone who sees the mixer as it is.
    func now(_ command: RemoteCommand) -> String? {
        model.perform(command, in: model.place)
    }

    func connect(_ hardware: Hardware) {
        self.hardware = hardware
        model.refreshDevices()
    }

    /// Unplug the capture card and plug in another of the same kind.
    func swapCapture(for id: String) -> Device {
        var hardware = Hardware.fixture
        let device = Device(id: id, name: Device.capture.name)
        hardware.inputs.removeAll { $0.id == Device.capture.id }
        hardware.inputs.append(device)
        hardware.channelNames[id] = hardware.channelNames[Device.capture.id]
        connect(hardware)
        return device
    }

    /// Every microphone there can be, but as many.
    func fillMicrophones(leaving free: Int) {
        for number in model.profiles.endpoints.count ..< VirtualAudio.limit - free {
            model.profiles.mix.configureVirtual(.virtual("\(number)"), name: "Mic \(number)")
        }
    }
}

let capture = Source.input(.capture)

// MARK: Another device in the same place

@MainActor
@Test func lateAnswersNeverReachAnotherDevice() throws {
    let rig = try RaceRig()
    defer { rig.close() }
    let microphone = Source.input(.line)
    rig.model.profiles.mix.addInput(.line)
    rig.model.profiles.mix.toggleMute(.personal)
    rig.model.profiles.mix.setLevel(0, capture, .personal)
    let seen = rig.seen.place
    #expect(seen == rig.model.place)
    // While the phone shows the headphones, someone picks other speakers on the Mac.
    rig.model.profiles.mix.assign(.display, to: .personal)
    let before = rig.model.profiles.mix
    for command: RemoteCommand in [
        .startSend(source: microphone.rawValue, output: "personal"),
        .setOutputMuted("personal", false),
        .setSourceMuted(Source.music.rawValue, false),
        .setLevel(.send(source: capture.rawValue, output: "personal"), 90),
        .setLevel(.output("personal"), 99),
        .addDesktop,
        .addApp(bundleID: AppInfo.gameApp.bundleID),
        .editPhysicalOutput("personal", name: "Cans", symbol: "headphones"),
        .setDevice(output: "personal", device: Device.speakers.id),
        .removeOutput("personal")
    ] {
        #expect(rig.model.perform(command, in: seen) != nil, "\(command)")
    }
    #expect(rig.model.profiles.mix == before)
    // What only takes sound away is done all the same.
    #expect(rig.model.perform(.setSourceMuted(Source.music.rawValue, true), in: seen) == nil)
    #expect(rig.model.perform(.stopSend(source: Source.chat.rawValue, output: "personal"), in: seen) == nil)
    // Asked again about the new one, it works.
    #expect(rig.now(.startSend(source: microphone.rawValue, output: "personal")) == nil)
}

/// An interface has several microphones, and the mixer shows them all as one input.
@MainActor
@Test func lateAnswersNeverOpenAnotherMicrophone() throws {
    var hardware = Hardware.fixture
    hardware.channelNames[Device.capture.id] = ["Vocal", "Room"]
    var profiles = Profiles(hardware: hardware)
    profiles.mix.addInput(.capture)
    let rig = try RaceRig(profiles)
    defer { rig.close() }
    let seen = rig.seen.place
    #expect(seen == rig.model.place)
    rig.model.profiles.mix.setInputChannels(.mono(1), of: capture)
    #expect(rig.seen.place == rig.model.place)
    #expect(rig.model.perform(.startSend(source: capture.rawValue, output: "personal"), in: seen) != nil)
    #expect(rig.model.profiles.mix.gain(capture, .personal) == 0)
    // The same number, on an interface that now has another microphone there.
    let second = rig.seen.place
    hardware.channelNames[Device.capture.id] = ["Loopback", "Vocal", "Room"]
    rig.connect(hardware)
    rig.model.profiles.mix.setInputChannels(.mono(1), of: capture)
    #expect(rig.model.perform(.startSend(source: capture.rawValue, output: "personal"), in: second) != nil)
    #expect(rig.now(.startSend(source: capture.rawValue, output: "personal")) == nil)
}

@MainActor
@Test func newAppsNeverStartOnAnotherOutput() throws {
    let rig = try RaceRig()
    defer { rig.close() }
    let seen = rig.seen.place
    rig.model.profiles.mix.removeOutput(.personal)
    #expect(rig.model.perform(.addDesktop, in: seen) != nil)
    #expect(!rig.model.profiles.mix.hasDesktop)
}

/// Whatever is plugged in next would play it, and nobody has agreed to that.
@MainActor
@Test func nothingIsSentToAnOutputWithoutADevice() throws {
    let nothing = Hardware(inputs: [.interface], channelNames: [Device.interface.id: ["Mic"]])
    var profiles = Profiles(hardware: nothing)
    profiles.mix.addInput(.interface)
    let rig = try RaceRig(profiles)
    defer { rig.close() }
    let input = Source.input(.interface)
    #expect(rig.now(.startSend(source: input.rawValue, output: "personal")) != nil)
    // New apps come in, but don't start there either. The same goes for those added in the window.
    #expect(rig.now(.addDesktop) == nil)
    rig.model.profiles.mix.add(.music)
    // Versions before this one did start them there, and saved that.
    rig.model.profiles.mix.setEnabled(true, .music, .personal)
    let sources = rig.model.profiles.mix.sources
    #expect(sources.count == 3)
    var hardware = nothing
    hardware.outputs = [.speakers]
    rig.connect(hardware)
    #expect(rig.model.profiles.mix.busMix(.personal).device == .speakers)
    for source in sources {
        #expect(rig.model.profiles.mix.gain(source, .personal) == 0)
        #expect(rig.now(.startSend(source: source.rawValue, output: "personal")) == nil)
    }
}

@MainActor
@Test func oldOfferNeverOpensAnotherMicrophone() throws {
    let rig = try RaceRig()
    defer { rig.close() }
    _ = rig.swapCapture(for: "hdmi-b")
    let offer = try #require(rig.seen.notices.first { $0.actions == ["Use for input"] })
    _ = rig.swapCapture(for: "hdmi-c")
    #expect(rig.now(.answer(notice: offer.id, action: "Use for input")) != nil)
    #expect(rig.model.profiles.mix.channels[capture] != nil)
    #expect(rig.model.profiles.mix.channels[Source(rawValue: "input:hdmi-c")] == nil)
}

/// The offer is for where the input went when it was made.
@MainActor
@Test func oldOfferNeverPlaysAnInputElsewhere() throws {
    let rig = try RaceRig()
    defer { rig.close() }
    rig.model.profiles.mix.setEnabled(false, capture, .room)
    _ = rig.swapCapture(for: "hdmi-b")
    let offer = try #require(rig.seen.notices.first { $0.actions == ["Use for input"] })
    let row = SourceState(source: capture, mix: rig.model.profiles.mix, animate: false)
    #expect(row.replacement != nil && !row.listeners.contains { $0.bus == .room })
    // Another device in the same output is somewhere else too.
    var moved = rig.model.profiles.mix
    moved.assign(.display, to: .personal)
    #expect(!moved.listeners(to: capture).isSubset(of: row.listeners))
    rig.model.profiles.mix.setEnabled(true, capture, .room)
    #expect(rig.now(.answer(notice: offer.id, action: "Use for input")) != nil)
    let next = try #require(rig.seen.notices.first { $0.actions == ["Use for input"] })
    #expect(rig.now(.answer(notice: next.id, action: "Use for input")) == nil)
}

/// The menu of an output on the Mac compares what it was opened with.
@MainActor
@Test func outputsKnowWhichMicrophoneTheyPlay() throws {
    let rig = try RaceRig()
    defer { rig.close() }
    rig.model.profiles.mix.setInputChannels(.mono(0), of: capture)
    rig.model.profiles.mix.setEnabled(true, capture, .personal)
    let before = rig.model.profiles.mix.inputs(heardIn: .personal)
    rig.model.profiles.mix.setInputChannels(.mono(1), of: capture)
    #expect(!rig.model.profiles.mix.inputs(heardIn: .personal).isSubset(of: before))
    // The same number after the interface has changed is another one too.
    rig.hardware.channelNames[Device.capture.id] = ["Loopback", "Left", "Right"]
    rig.connect(rig.hardware)
    rig.model.profiles.mix.setInputChannels(.mono(0), of: capture)
    #expect(!rig.model.profiles.mix.inputs(heardIn: .personal).isSubset(of: before))
}

@MainActor
@Test func startingNeverStartsAnotherProfile() throws {
    let rig = try RaceRig()
    defer { rig.close() }
    rig.model.setMixing(false)
    let first = rig.seen.place
    rig.model.profiles.create("Other", copyCurrent: true)
    #expect(rig.model.perform(.setMixing(true), in: first) != nil)
    #expect(!rig.model.isMixing)
    #expect(rig.now(.setMixing(true)) == nil)
    // Nor does stopping, which lets every app go back to its own volume.
    #expect(rig.model.perform(.setMixing(false), in: first) != nil)
    // Not even a mute lands in another profile.
    #expect(rig.model.perform(.setSourceMuted(Source.music.rawValue, true), in: first) != nil)
    // These say which one they mean.
    #expect(rig.model.perform(.selectProfile(first.profile), in: first) == nil)
    #expect(rig.model.profiles.selected == first.profile)
}
