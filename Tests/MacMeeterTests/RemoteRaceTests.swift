import Foundation
@testable import MacMeeter
import MixerEngine
@testable import MixerRemote
import Testing

// What a remote shows is always a little behind. These change something on the Mac between the question and the answer.

@MainActor
private final class Rig {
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

private let capture = Source.input(.capture)

// MARK: Another device in the same place

@MainActor
@Test func lateAnswersNeverReachAnotherDevice() throws {
    let rig = try Rig()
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
    let rig = try Rig(profiles)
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
    let rig = try Rig()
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
    let rig = try Rig(profiles)
    defer { rig.close() }
    let input = Source.input(.interface)
    #expect(rig.now(.startSend(source: input.rawValue, output: "personal")) != nil)
    // Nor does a new app start there.
    #expect(rig.now(.addDesktop) != nil)
    #expect(rig.now(.addApp(bundleID: AppInfo.gameApp.bundleID)) != nil)
    #expect(rig.model.profiles.mix.sources == [input])
    var hardware = nothing
    hardware.outputs = [.speakers]
    rig.connect(hardware)
    #expect(rig.model.profiles.mix.busMix(.personal).device == .speakers)
    #expect(rig.model.profiles.mix.gain(input, .personal) == 0)
}

@MainActor
@Test func oldOfferNeverOpensAnotherMicrophone() throws {
    let rig = try Rig()
    defer { rig.close() }
    _ = rig.swapCapture(for: "hdmi-b")
    let offer = try #require(rig.seen.notices.first { $0.actions == ["Use for input"] })
    _ = rig.swapCapture(for: "hdmi-c")
    #expect(rig.now(.answer(notice: offer.id, action: "Use for input")) != nil)
    #expect(rig.model.profiles.mix.channels[capture] != nil)
    #expect(rig.model.profiles.mix.channels[Source(rawValue: "input:hdmi-c")] == nil)
}

@MainActor
@Test func startingNeverStartsAnotherProfile() throws {
    let rig = try Rig()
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

// MARK: Sheets

@MainActor
@Test func renamingAMicrophoneKeepsExclusionsMadeMeanwhile() throws {
    let rig = try Rig()
    defer { rig.close() }
    let bus = Bus.virtualMic
    rig.model.profiles.mix.addDesktop()
    // Excluded on the Mac after the phone opened its sheet, and only known by that.
    rig.model.profiles.mix.configureVirtual(bus, name: "Virtual Mic", excluding: [.music])
    rig.model.profiles.mix.remove(.music)
    #expect(rig.now(.editVirtualOutput(bus.key, name: "Calls", exclude: [Source.chat.rawValue], include: [])) == nil)
    #expect(rig.model.profiles.mix.busMix(bus).name == "Calls")
    #expect(rig.model.profiles.mix.busMix(bus).exclusions == [.music, .chat])
}

/// Someone renames things while a sheet shows their old names. Saving something else there must not bring those back.
@MainActor
@Test func sheetsLeaveNamesAndIconsNobodyTouched() throws {
    let rig = try Rig()
    defer { rig.close() }
    let microphone = Bus.virtualMic
    var drafts = [Editor.virtual(microphone), .input(capture), .output(.personal)].map {
        Draft($0, of: rig.model.profiles)
    }
    #expect(rig.now(.editVirtualOutput(microphone.key, name: "Private", exclude: [], include: [])) == nil)
    #expect(rig.now(.editInput(source: capture.rawValue, name: "Guest", symbol: "music.note", channels: nil)) == nil)
    #expect(rig.now(.editPhysicalOutput("personal", name: "Cans", symbol: "waveform")) == nil)
    drafts[0].exclusions = [.music]
    drafts[1].inputChannels = .mono(1)
    drafts[2].icon = .cable
    for index in drafts.indices {
        #expect(drafts[index].isValid)
        #expect(drafts[index].save(to: &rig.model.profiles) == .saved(new: nil))
    }
    let mix = rig.model.profiles.mix
    #expect(mix.busMix(microphone).name == "Private" && mix.busMix(microphone).exclusions == [.music])
    #expect(mix.name(capture) == "Guest" && mix.channels[capture]?.icon?.rawValue == "music.note")
    #expect(mix.usableChannels(capture) == .mono(1))
    #expect(mix.busMix(.personal).name == "Cans" && mix.busMix(.personal).icon == .cable)

    // The same from a remote, which says so by leaving them out.
    let exclude: Set = [Source.chat.rawValue]
    #expect(rig.now(.editVirtualOutput(microphone.key, name: nil, exclude: exclude, include: [])) == nil)
    #expect(rig.now(.editInput(source: capture.rawValue, name: nil, symbol: "waveform", channels: nil)) == nil)
    #expect(rig.now(.editPhysicalOutput("personal", name: "Headphones", symbol: nil)) == nil)
    let after = rig.model.profiles.mix
    #expect(after.busMix(microphone).name == "Private" && after.busMix(microphone).exclusions == [.music, .chat])
    #expect(after.name(capture) == "Guest" && after.channels[capture]?.icon?.rawValue == "waveform")
    #expect(after.busMix(.personal).name == "Headphones" && after.busMix(.personal).icon == .cable)
}

/// A sheet is open on the Mac while a remote excludes something. Its first try is refused for another reason.
@MainActor
@Test func refusedSheetsStillChangeOnlyWhatTheUserChanged() throws {
    let rig = try Rig()
    defer { rig.close() }
    let bus = Bus.virtualMic
    rig.model.profiles.mix.addDesktop()
    var draft = Draft(.virtual(bus), of: rig.model.profiles)
    draft.name = "Calls"
    draft.exclusions = [.browser]
    #expect(rig
        .now(.editVirtualOutput(bus.key, name: "Virtual Mic", exclude: [Source.music.rawValue], include: [])) == nil)
    #expect(rig.now(.addVirtualOutput(name: "Calls", shared: nil, excluded: [])) == nil)
    #expect(draft.save(to: &rig.model.profiles) == .refused)
    draft.name = "Calls 2"
    #expect(draft.save(to: &rig.model.profiles) == .saved(new: nil))
    #expect(rig.model.profiles.mix.busMix(bus).exclusions == [.music, .browser])

    // The same with an input's channels.
    rig.model.profiles.mix.setInputChannels(.mono(0), of: capture)
    var input = Draft(.input(capture), of: rig.model.profiles)
    input.name = rig.model.profiles.mix.name(.input(.interface))
    let second = RemoteChannelChoice(channels: [1], names: ["Left", "Right"])
    #expect(rig
        .now(.editInput(source: capture.rawValue, name: "Capture Card", symbol: "waveform", channels: second)) == nil)
    #expect(input.save(to: &rig.model.profiles) == .refused)
    input.name = "Console"
    #expect(input.save(to: &rig.model.profiles) == .saved(new: nil))
    #expect(rig.model.profiles.mix.usableChannels(capture) == .mono(1))
}

/// The input goes on under another name, so excluding the old one would only look as if it had worked.
@MainActor
@Test func excludingAMovedInputIsRefused() throws {
    let rig = try Rig()
    defer { rig.close() }
    let bus = Bus.virtualMic
    rig.model.profiles.mix.setEnabled(true, capture, bus)
    var draft = Draft(.virtual(bus), of: rig.model.profiles)
    draft.exclusions = [capture]
    let device = rig.swapCapture(for: "hdmi-b")
    rig.model.profiles.mix.replaceDevice(of: capture, with: device)
    let exclude = RemoteCommand.editVirtualOutput(
        bus.key,
        name: "Virtual Mic",
        exclude: [capture.rawValue],
        include: []
    )
    #expect(rig.now(exclude) != nil)
    #expect(rig.model.profiles.mix.busMix(bus).exclusions.isEmpty)
    #expect(draft.save(to: &rig.model.profiles) == .refused)
    #expect(draft.problem != nil && draft.isValid && draft.exclusions.isEmpty)
    // An app that has left the mixer can still be kept out of Desktop audio.
    rig.model.profiles.mix.remove(.music)
    #expect(rig
        .now(.editVirtualOutput(bus.key, name: "Virtual Mic", exclude: [Source.music.rawValue], include: [])) == nil)
    #expect(rig.model.profiles.mix.busMix(bus).exclusions == [.music])
}

@MainActor
@Test func openSheetsNoticeWhatRemotesDid() throws {
    let rig = try Rig()
    defer { rig.close() }
    rig.fillMicrophones(leaving: 1)
    var draft = Draft(.virtual(.virtual("mine")), of: rig.model.profiles)
    draft.name = "Mine"
    #expect(draft.isValid)
    #expect(rig.now(.addVirtualOutput(name: "Theirs", shared: nil, excluded: [])) == nil)
    #expect(draft.save(to: &rig.model.profiles) == .refused)
    #expect(!draft.isValid && draft.problem != nil)
    #expect(rig.model.profiles.endpoints.count == VirtualAudio.limit)
    // It says that there are too many, not that the name is taken.
    let reason = rig.now(.addVirtualOutput(name: "One more", shared: nil, excluded: []))
    #expect(reason == draft.problem)

    // One that a remote removes doesn't come back when its sheet is saved.
    var editing = Draft(.virtual(.virtualMic), of: rig.model.profiles)
    editing.name = "Renamed"
    #expect(rig.now(.removeOutput(Bus.virtualMic.key)) == nil)
    #expect(editing.save(to: &rig.model.profiles) == .outdated)
    #expect(rig.model.profiles.mix.outputs[.virtualMic] == nil)
}

/// No remote needed: a refused edit of one microphone must never turn into adding another profile's.
@MainActor
@Test func editingAMicrophoneNeverTakesAnother() throws {
    let rig = try Rig(Profiles(hardware: .fixture))
    defer { rig.close() }
    rig.fillMicrophones(leaving: 0)
    rig.model.profiles.create("Second", copyCurrent: false)
    #expect(!rig.model.profiles.canAddEndpoint && !rig.model.profiles.reusableEndpoints.isEmpty)
    var draft = Draft(.virtual(.virtualMic), of: rig.model.profiles)
    draft.name = "Taken"
    var hardware = Hardware.fixture
    hardware.outputs[1] = Device(id: Device.speakers.id, name: "Taken")
    rig.connect(hardware)
    #expect(draft.save(to: &rig.model.profiles) == .refused)
    draft.name = "Free"
    #expect(draft.save(to: &rig.model.profiles) == .saved(new: nil))
    #expect(rig.model.profiles.mix.virtualBuses == [.virtualMic])
    #expect(rig.model.profiles.mix.busMix(.virtualMic).name == "Free")
}
