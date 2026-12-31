import Foundation
@testable import MacMeeter
import MixerEngine
import MixerRemote
import Testing

// A sheet can be open on the Mac or on a remote while someone else changes what it is about.

@MainActor
@Test func renamingAMicrophoneKeepsExclusionsMadeMeanwhile() throws {
    let rig = try RaceRig()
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
    let rig = try RaceRig()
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
    let rig = try RaceRig()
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
    let heardIn = try rig.seen.outputs(hearing: #require(rig.seen.source(capture.rawValue)))
    #expect(rig.now(.editInput(source: capture.rawValue, name: "Capture Card", symbol: "waveform", channels: second,
                               heardIn: heardIn)) == nil)
    #expect(input.save(to: &rig.model.profiles) == .refused)
    input.name = "Console"
    #expect(input.save(to: &rig.model.profiles) == .saved(new: nil))
    #expect(rig.model.profiles.mix.usableChannels(capture) == .mono(1))
}

/// Someone picks another microphone in a sheet on the Mac, for the headphones it says. A remote chooses speakers there.
@MainActor
@Test func sheetsLetNothingThroughToAnotherDevice() throws {
    let rig = try RaceRig()
    defer { rig.close() }
    rig.model.profiles.mix.setInputChannels(.mono(0), of: capture)
    rig.model.profiles.mix.setEnabled(true, capture, .personal)
    rig.model.profiles.mix.configureVirtual(.virtualMic, name: "Virtual Mic", excluding: [capture])
    var input = Draft(.input(capture), of: rig.model.profiles)
    input.inputChannels = .mono(1)
    input.name = "Guest"
    var microphone = Draft(.virtual(.virtualMic), of: rig.model.profiles)
    microphone.exclusions = []
    var name = Draft(.input(capture), of: rig.model.profiles)
    name.name = "Host"

    #expect(rig.now(.setDevice(output: "personal", device: Device.display.id, hearing: [capture.rawValue])) == nil)
    #expect(input.save(to: &rig.model.profiles) == .refused)
    #expect(rig.model.profiles.mix.usableChannels(capture) == .mono(0))
    // It says why, keeps what was chosen, and takes a second yes.
    #expect(input.problem != nil && input.isValid && input.inputChannels == .mono(1))
    // What lets nothing through doesn't need one.
    #expect(name.save(to: &rig.model.profiles) == .saved(new: nil))
    #expect(input.save(to: &rig.model.profiles) == .saved(new: nil))
    #expect(rig.model.profiles.mix.usableChannels(capture) == .mono(1))
    #expect(rig.model.profiles.mix.name(capture) == "Guest")
    // By now this would let the other microphone through.
    #expect(microphone.save(to: &rig.model.profiles) == .refused)
    #expect(rig.model.profiles.mix.busMix(.virtualMic).exclusions == [capture])
}

/// The sheet says which microphone. Meanwhile someone sends the input, as it was, to one more output.
@MainActor
@Test func otherChannelsNeverComeOutWhereTheUserDidNotSeeThem() throws {
    let rig = try RaceRig()
    defer { rig.close() }
    rig.model.profiles.mix.setInputChannels(.mono(0), of: capture)
    rig.model.profiles.mix.setEnabled(true, capture, .personal)
    rig.model.profiles.mix.setEnabled(false, capture, .room)
    let seen = rig.seen
    let edit = try RemoteCommand.editInput(
        source: capture.rawValue, name: nil, symbol: nil, channels: .init(channels: [1], names: ["Left", "Right"]),
        heardIn: seen.outputs(hearing: #require(seen.source(capture.rawValue)))
    )
    var draft = Draft(.input(capture), of: rig.model.profiles)
    draft.inputChannels = .mono(1)
    #expect(rig.now(.startSend(source: capture.rawValue, output: "room")) == nil)
    #expect(draft.save(to: &rig.model.profiles) == .refused)
    #expect(rig.model.perform(edit, in: seen.place) != nil)
    #expect(rig.model.profiles.mix.usableChannels(capture) == .mono(0))
    // Being heard in fewer is no reason to ask again.
    #expect(rig.now(.stopSend(source: capture.rawValue, output: "room")) == nil)
    #expect(rig.now(.setOutputMuted("personal", true)) == nil)
    #expect(rig.model.perform(edit, in: seen.place) == nil)
    #expect(rig.model.profiles.mix.usableChannels(capture) == .mono(1))
}

/// Two things go wrong at once. Being told of one is no yes to the other.
@MainActor
@Test func sheetsAskAboutEachChange() throws {
    let rig = try RaceRig()
    defer { rig.close() }
    rig.model.profiles.mix.setInputChannels(.mono(0), of: capture)
    rig.model.profiles.mix.setEnabled(false, capture, .room)
    var named = Draft(.input(capture), of: rig.model.profiles)
    named.name = "Guest"
    named.inputChannels = .mono(1)
    var moved = Draft(.input(capture), of: rig.model.profiles)
    #expect(rig.now(.startSend(source: capture.rawValue, output: "room")) == nil)

    #expect(rig.now(.editInput(source: Source.input(.interface).rawValue, name: "Guest", symbol: nil,
                               channels: nil)) == nil)
    #expect(named.save(to: &rig.model.profiles) == .refused)
    named.name = "Second guest"
    #expect(named.save(to: &rig.model.profiles) == .refused && named.problem != nil)

    rig.hardware.channelNames[Device.capture.id] = ["Left", "Right", "Loopback"]
    rig.connect(rig.hardware)
    moved.followChannels(of: rig.model.profiles)
    moved.inputChannels = .mono(1)
    #expect(moved.save(to: &rig.model.profiles) == .refused && moved.problem != nil)
    #expect(rig.model.profiles.mix.usableChannels(capture) != .mono(1))
    #expect(moved.save(to: &rig.model.profiles) == .saved(new: nil))
}

/// Someone picks speakers for an output that carried only apps. Meanwhile a microphone has been sent there.
@MainActor
@Test func anotherDeviceNeverPlaysAnInputTheUserDidNotSeeThere() throws {
    let rig = try RaceRig()
    defer { rig.close() }
    rig.model.profiles.mix.setEnabled(false, capture, .personal)
    let seen = rig.seen
    #expect(seen.inputs(heardIn: "personal").isEmpty)
    #expect(rig.now(.startSend(source: capture.rawValue, output: "personal")) == nil)
    func choose(_ seen: RemoteMix) -> String? {
        rig.model.perform(.setDevice(output: "personal", device: Device.display.id,
                                     hearing: seen.inputs(heardIn: "personal")), in: seen.place)
    }
    #expect(choose(seen) != nil)
    #expect(rig.model.profiles.mix.busMix(.personal).device != .display)
    #expect(choose(rig.seen) == nil)
    #expect(rig.model.profiles.mix.busMix(.personal).device == .display)
}

/// It lets an app play at its own volume for a while, so nobody gets it for one that works.
@MainActor
@Test func onlySilentAppsCanReconnect() throws {
    let rig = try RaceRig()
    defer { rig.close() }
    let id = Source.music.rawValue
    #expect(rig.seen.source(id)?.canReconnect == false && rig.now(.reconnect(source: id)) != nil)
    rig.model.profiles.mix.session.quiet = [.music]
    #expect(rig.seen.source(id)?.canReconnect == true && rig.now(.reconnect(source: id)) == nil)
}

/// The Mac only finds out while it is doing the edit.
@MainActor
@Test func editsLookAtTheHardwareFirst() throws {
    let rig = try RaceRig()
    defer { rig.close() }
    let seen = rig.seen
    rig.hardware.channelNames[Device.interface.id] = ["Talkback", "Vocal"]
    let edit = RemoteCommand.editInput(source: capture.rawValue, name: "Guest", symbol: nil, channels: nil)
    #expect(rig.model.perform(edit, in: seen.place) != nil)
    #expect(rig.model.profiles.mix.name(capture) != "Guest")
}

/// The last free microphone goes to someone else. Sharing one can send private things to apps that already use it.
@MainActor
@Test func refusedMicrophonesAreNeverSharedUnasked() throws {
    let rig = try RaceRig()
    defer { rig.close() }
    rig.model.profiles.mix.configureVirtual(.virtual("calls"), name: "Calls")
    rig.model.profiles.create("Second", copyCurrent: false)
    rig.fillMicrophones(leaving: 1)
    var draft = Draft(.virtual(.virtual("mine")), of: rig.model.profiles)
    draft.name = "Private"
    #expect(rig.now(.addVirtualOutput(name: "Theirs", shared: nil, excluded: [])) == nil)
    for _ in 1 ... 2 {
        #expect(draft.save(to: &rig.model.profiles) == .refused)
        #expect(draft.reused == nil && !draft.isValid && draft.problem != nil)
    }
    // Only if they say so.
    let calls = try #require(rig.model.profiles.reusableEndpoints.first)
    draft.reused = calls
    #expect(draft.isValid && draft.name == "Private")
    #expect(draft.save(to: &rig.model.profiles) == .saved(new: .virtual("calls")))
}

/// The input goes on under another name, so excluding the old one would only look as if it had worked.
@MainActor
@Test func excludingAMovedInputIsRefused() throws {
    let rig = try RaceRig()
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
    let rig = try RaceRig()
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
    let rig = try RaceRig(Profiles(hardware: .fixture))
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
