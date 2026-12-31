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

    func connect(_ hardware: Hardware) {
        self.hardware = hardware
        model.refreshDevices()
    }
}

@MainActor
@Test func confirmingMonitoringNeverReachesAnotherDevice() throws {
    let rig = try Rig()
    defer { rig.close() }
    let seen = rig.seen
    let microphone = try #require(seen.sources.first { $0.kind == .input && !$0.send(to: "personal").isOn })
    let output = try #require(seen.output("personal"))
    // While the phone asks, someone picks other speakers on the Mac.
    rig.model.profiles.mix.assign(.display, to: .personal)
    #expect(rig.model.profiles.mix.busMix(.personal).device == .display)
    let command = RemoteCommand.startSend(source: microphone.id, output: output.id, device: output.device)
    #expect(rig.model.perform(command, profile: seen.profile) != nil)
    #expect(!rig.model.profiles.mix.send(Source(rawValue: microphone.id), .personal).enabled)
    // Asked again about the new one, it works.
    let again = RemoteCommand.startSend(source: microphone.id, output: output.id, device: Device.display.id)
    #expect(rig.model.perform(again, profile: seen.profile) == nil)
    #expect(rig.model.perform(.removeOutput("personal", device: output.device), profile: seen.profile) != nil)
}

@MainActor
@Test func oldOfferNeverOpensAnotherMicrophone() throws {
    let rig = try Rig()
    defer { rig.close() }
    let input = Source.input(.capture)
    try #require(rig.model.profiles.mix.channels[input] != nil)
    func replace(with id: String) {
        var hardware = Hardware.fixture
        hardware.inputs.removeAll { $0.id == Device.capture.id }
        hardware.inputs.append(Device(id: id, name: Device.capture.name))
        hardware.channelNames[id] = hardware.channelNames[Device.capture.id]
        rig.connect(hardware)
    }
    replace(with: "hdmi-b")
    let offers = rig.seen.notices.filter { $0.actions == ["Use for input"] }
    let first = try #require(offers.first)
    replace(with: "hdmi-c")
    #expect(rig.model.perform(.answer(notice: first.id, action: "Use for input"), profile: rig.seen.profile) != nil)
    #expect(rig.model.profiles.mix.channels[input] != nil)
    #expect(rig.model.profiles.mix.channels[Source(rawValue: "input:hdmi-c")] == nil)
}

@MainActor
@Test func renamingAMicrophoneKeepsExclusionsMadeMeanwhile() throws {
    let rig = try Rig()
    defer { rig.close() }
    let seen = rig.seen
    let bus = Bus.virtualMic
    rig.model.profiles.mix.addDesktop()
    // Excluded on the Mac after the phone opened its sheet, and only known by that.
    rig.model.profiles.mix.configureVirtual(bus, name: "Virtual Mic", excluding: [.music])
    rig.model.profiles.mix.remove(.music)
    let rename = RemoteCommand.editVirtualOutput(bus.key, name: "Calls", exclude: [Source.chat.rawValue], include: [])
    #expect(rig.model.perform(rename, profile: seen.profile) == nil)
    #expect(rig.model.profiles.mix.busMix(bus).name == "Calls")
    #expect(rig.model.profiles.mix.busMix(bus).exclusions == [.music, .chat])

    // The same the other way round: a sheet is open on the Mac, and a remote excludes something.
    var draft = Draft(.virtual(bus), of: rig.model.profiles)
    draft.exclusions.remove(.chat)
    let exclude = RemoteCommand.editVirtualOutput(
        bus.key,
        name: "Calls",
        exclude: [Source.browser.rawValue],
        include: []
    )
    #expect(rig.model.perform(exclude, profile: seen.profile) == nil)
    #expect(draft.save(to: &rig.model.profiles) == .saved(new: nil))
    #expect(rig.model.profiles.mix.busMix(bus).exclusions == [.music, .browser])
}

@MainActor
@Test func startingNeverStartsAnotherProfile() throws {
    let rig = try Rig()
    defer { rig.close() }
    rig.model.setMixing(false)
    let seen = rig.seen
    rig.model.profiles.create("Other", copyCurrent: true)
    #expect(rig.model.perform(.setMixing(true), profile: seen.profile) != nil)
    #expect(!rig.model.isMixing)
    #expect(rig.model.perform(.setMixing(true), profile: rig.seen.profile) == nil)
    rig.model.profiles.select(seen.profile)
    // Nor does stopping, which lets every app go back to its own volume.
    let other = try #require(rig.model.profiles.items.last?.id)
    #expect(rig.model.perform(.setMixing(false), profile: other) != nil)
    #expect(rig.model.isMixing)
}

@MainActor
@Test func openSheetsNoticeWhatRemotesDid() throws {
    let rig = try Rig()
    defer { rig.close() }
    // Every microphone there can be, but one.
    for number in rig.model.profiles.endpoints.count ..< VirtualAudio.limit - 1 {
        rig.model.profiles.mix.configureVirtual(.virtual("\(number)"), name: "Mic \(number)")
    }
    var draft = Draft(.virtual(.virtual("mine")), of: rig.model.profiles)
    draft.name = "Mine"
    #expect(draft.isValid)
    let add = RemoteCommand.addVirtualOutput(name: "Theirs", shared: nil, excluded: [])
    #expect(rig.model.perform(add, profile: rig.seen.profile) == nil)
    #expect(draft.save(to: &rig.model.profiles) == .refused)
    #expect(!draft.isValid && draft.problem != nil)
    #expect(rig.model.profiles.endpoints.count == VirtualAudio.limit)
    #expect(rig.model.perform(add, profile: rig.seen.profile) != nil)

    // One that a remote removes doesn't come back when its sheet is saved.
    var editing = Draft(.virtual(.virtualMic), of: rig.model.profiles)
    editing.name = "Renamed"
    let remove = RemoteCommand.removeOutput(Bus.virtualMic.key, device: nil)
    #expect(rig.model.perform(remove, profile: rig.seen.profile) == nil)
    #expect(editing.save(to: &rig.model.profiles) == .outdated)
    #expect(rig.model.profiles.mix.outputs[.virtualMic] == nil)
}
