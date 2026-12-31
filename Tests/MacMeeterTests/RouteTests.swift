import Foundation
@testable import MacMeeter
import MixerEngine
import Testing

private func sends(_ mix: Mix, _ bus: Bus) -> [String: Float] {
    let output = mix.routePlan.outputs.first { $0.id == bus.key }
    return Dictionary(uniqueKeysWithValues: (output?.sends ?? []).map { ($0.source, $0.gain) })
}

@Test func planTellsOffMutedAndZeroApart() {
    var mix = Mix.demo(using: .fixture)
    #expect(mix.routePlan.problem == nil)
    #expect(sends(mix, .personal)[Source.music.rawValue] == 0.65)
    mix.setLevel(0, .music, .personal)
    mix.setEnabled(false, .music, .room)
    mix.toggleMute(.chat)
    #expect(sends(mix, .personal)[Source.music.rawValue] == 0)
    #expect(sends(mix, .personal)[Source.chat.rawValue] == 0)
    #expect(sends(mix, .room)[Source.music.rawValue] == nil)
    mix.toggleMute(.personal)
    #expect(mix.routePlan.outputs.first { $0.id == "personal" }?.gain == 0)
    #expect(mix.routePlan.outputs.first { $0.id == "room" }?.gain == 0.6)
}

@Test func planDescribesIntentWhateverIsConnected() {
    var mix = Mix.demo(using: .fixture)
    let plan = mix.routePlan
    #expect(plan.outputs.map(\.destination) == [
        .device(uid: "usb"),
        .device(uid: "built-in"),
        .endpoint(id: "primary")
    ])
    mix.updateHardware(Hardware())
    mix.session.stopped = [.music]
    mix.session.captureAllowed = false
    #expect(mix.routePlan == plan)
}

@Test func excludedSourcesNeverReachThePlan() {
    var mix = Mix.demo(using: .fixture)
    mix.setEnabled(true, .chat, .virtualMic)
    mix.configureVirtual(.virtualMic, name: "Mic", excluding: [.chat])
    mix.setEnabled(true, .chat, .virtualMic)
    let output = mix.routePlan.outputs.first { $0.id == Bus.virtualMic.key }
    #expect(output?.excluded == [Source.chat.rawValue])
    #expect(output?.sends.contains { $0.source == Source.chat.rawValue } == false)
    #expect(mix.routePlan.problem == nil)
}

@Test func usualChannelsAvoidLoopbackAndOneSidedMicrophones() {
    func usual(_ names: [String]) -> InputChannels? {
        Hardware(channelNames: ["x": names]).usualChannels(of: Device(id: "x", name: "X"))
    }
    #expect(usual([""]) == .mono(0))
    #expect(usual(["", ""]) == .stereo(0, 1))
    #expect(usual(["1", "2"]) == .stereo(0, 1))
    #expect(usual(["Front Left", "Front Right"]) == .stereo(0, 1))
    #expect(usual(["Input 1", "Input 2"]) == .mono(0))
    #expect(usual(["Input 1", "Input 2", "Loopback 1", "Loopback 2"]) == .mono(0))
    #expect(usual(["Loopback L", "Loopback R", "Mic"]) == .mono(2))
    #expect(usual([String](repeating: "", count: 18)) == .mono(0))
    #expect(usual([]) == nil)
    // All of it is the Mac's own sound, so the user has to say.
    #expect(usual(["Loopback"]) == nil)
    #expect(usual(["Loopback 1", "Loopback 2"]) == nil)
    #expect(Hardware().usualChannels(of: .line) == nil)
}

@Test func loopbackOnlyDeviceSendsNothingUntilChosen() {
    var hardware = Hardware.fixture
    hardware.channelNames[Device.line.id] = ["Loopback"]
    var mix = Mix(hardware: hardware)
    let source = Source.input(.line)
    mix.addInput(.line)
    mix.setEnabled(true, source, .virtualMic)
    #expect(mix.unavailableReason(source) == "Choose a channel")
    #expect(mix.routePlan.sources.isEmpty && mix.routePlan.problem == nil && !mix.usesMicrophone)
    mix.setInputChannels(.mono(0), of: source)
    #expect(mix.unavailableReason(source) == nil && mix.usesMicrophone)
    #expect(mix.routePlan.outputs.contains { $0.sends.map(\.source) == [source.rawValue] })
}

private let line = Source.input(.line)

private func hardware(_ names: [String]) -> Hardware {
    var hardware = Hardware.fixture
    hardware.channelNames[Device.line.id] = names
    return hardware
}

private func isSent(_ mix: Mix) -> Bool {
    mix.routePlan.outputs.contains { $0.sends.contains { $0.source == line.rawValue } }
}

/// An input that is being sent somewhere, on these channels.
private func sending(_ names: [String], _ channels: InputChannels) -> Mix {
    var mix = Mix(hardware: hardware(names))
    mix.addInput(.line)
    mix.setInputChannels(channels, of: line)
    mix.setEnabled(true, line, .virtualMic)
    #expect(isSent(mix))
    return mix
}

private let plain = ["Mic 1", "Mic 2"]
private let looped = ["Loopback 1", "Loopback 2", "Mic 1", "Mic 2"]

/// An interface's own app can turn loopback on or off, which moves its channels along without changing the device.
@Test(arguments: [
    (plain, looped, InputChannels.mono(0)), (looped, plain, .stereo(0, 1)), (looped, plain, .mono(0)),
    // Another microphone, and none at all.
    (looped, ["Mic 1", "Mic 2", "Mic 3", "Mic 4"], .mono(2)), (looped, ["Mic 1"], .mono(2)),
    // Names that don't say which channel is which.
    (["Loopback L", "Loopback R", "", "", "", ""], ["", "", "", ""], .mono(2)),
    (["1", "2", "3", "4"], ["1", "2"], .mono(0)), (["Mic", "Mic", "Line"], ["Mic", "Line"], .mono(0))
])
func channelsThatBecomeOthersAreNotSent(before: [String], after: [String], channels: InputChannels) throws {
    var mix = sending(before, channels)
    mix.updateHardware(hardware(after))
    #expect(!isSent(mix) && !mix.usesMicrophone && mix.usableChannels(line) == nil)
    #expect(mix.unavailableReason(line) == "Choose a channel")
    // Nothing chooses for the user: not another look at the devices, nor saving and reopening.
    mix.updateHardware(hardware(after))
    var restored = try reopened(Profiles(starting: Profile("One", mix: mix))).mix
    restored.updateHardware(hardware(after))
    #expect(!isSent(mix) && !isSent(restored))
    let draft = Draft(.input(line), of: Profiles(starting: Profile("One", mix: mix)))
    #expect(draft.asksForChannels && draft.inputChannels == nil)
    // They are the same channels again once the device is back as it was.
    mix.updateHardware(hardware(before))
    #expect(isSent(mix) && mix.usableChannels(line) == channels)
}

@Test func channelWithItsOwnNameSurvivesChangesElsewhere() {
    var mix = sending(["Mic 1", "Mic 2", "Digital 1", "Digital 2"], .stereo(0, 1))
    // Interfaces drop digital channels at high sample rates.
    mix.updateHardware(hardware(["Mic 1", "Mic 2"]))
    #expect(isSent(mix) && mix.usableChannels(line) == .stereo(0, 1))
}

/// Without a record of what was picked, the number alone could mean anything now.
@Test func savedChoiceWithoutItsLayoutHasToBeMadeAgain() throws {
    let data = try JSONEncoder().encode(sending(looped, .mono(0)))
    var json = try #require(String(data: data, encoding: .utf8))
    let layout = #""pickedFrom":["Loopback 1","Loopback 2","Mic 1","Mic 2"]"#
    #expect(json.contains(layout))
    json = json.replacingOccurrences(of: layout + ",", with: "").replacingOccurrences(of: "," + layout, with: "")
    #expect(!json.contains("pickedFrom"))
    var mix = try JSONDecoder().decode(Mix.self, from: Data(json.utf8))
    for names in [plain, looped, plain] {
        mix.updateHardware(hardware(names))
        #expect(!isSent(mix) && mix.unavailableReason(line) == "Choose a channel")
    }
    #expect(mix.send(line, .virtualMic).enabled)
}

@Test func loopbackPickedOnPurposeIsKept() throws {
    var restored = try reopened(Profiles(starting: Profile("One", mix: sending(looped, .stereo(0, 1))))).mix
    restored.updateHardware(hardware(looped))
    #expect(isSent(restored))
    #expect(restored.routePlan.sources.map(\.kind) == [
        .input(uid: Device.line.id, channels: .stereo(0, 1), layout: looped)
    ])
}

/// All of it was loopback, and the user had turned a send on without choosing. A microphone that turns up since is
/// still not what they chose.
@Test func microphoneThatTurnsUpLaterIsNotSent() {
    var mix = Mix(hardware: hardware(["Loopback"]))
    mix.addInput(.line)
    mix.setEnabled(true, line, .virtualMic)
    mix.updateHardware(hardware(plain))
    #expect(!isSent(mix) && mix.unavailableReason(line) == "Choose a channel")
    mix.setEnabled(false, line, .virtualMic)
    mix.updateHardware(hardware(plain))
    #expect(mix.usableChannels(line) == .mono(0))
}

@Test func chosenChannelsAreSavedAndUsed() throws {
    var hardware = Hardware.fixture
    hardware.channelNames[Device.line.id] = ["A", "B", "C", "D"]
    var profiles = Profiles(hardware: hardware)
    profiles.mix.addInput(.line)
    profiles.mix.setInputChannels(.stereo(2, 3), of: .input(.line))
    let restored = try reopened(profiles)
    #expect(restored.mix.routePlan.sources == [
        RoutePlan.Source(
            id: "input:line",
            kind: .input(uid: "line", channels: .stereo(2, 3), layout: ["A", "B", "C", "D"])
        )
    ])
}

@Test func sameModelOnAnotherPortNeedsApproval() {
    var mix = Mix.demo(using: .fixture)
    mix.customize(.personal, name: "Headphones", icon: .radio)
    mix.customize(.input(.interface), name: "Desk mic", icon: .guitar)
    mix.configureVirtual(.virtualMic, name: "Mic", excluding: [.input(.interface)])
    mix.setEnabled(true, .input(.interface), .room)
    let moved = Device(id: "usb-2", name: Device.interface.name)
    let other = Device(id: "usb-3", name: "Something else")
    mix.updateHardware(Hardware(inputs: [other, moved], outputs: [other, moved, .speakers],
                                channelNames: ["usb-2": [""]]))
    // Offered, not assumed.
    #expect(!mix.connected(.personal) && mix.unavailableReason(.input(.interface)) == "Disconnected")
    #expect(mix.possibleReplacement(for: .personal) == moved)
    #expect(mix.possibleReplacement(for: .input(.interface)) == moved)
    #expect(mix.possibleReplacement(for: .room) == nil)
    mix.replaceDevice(of: .personal, with: other)
    #expect(mix.busMix(.personal).device?.id == "usb")
    let level = mix.busMix(.personal).level
    mix.replaceDevice(of: .personal, with: moved)
    mix.replaceDevice(of: .input(.interface), with: moved)
    #expect(mix.connected(.personal) && mix.busMix(.personal).name == "Headphones")
    #expect(mix.busMix(.personal).level == level && mix.busMix(.personal).icon == .radio)
    let source = Source.input(moved)
    #expect(mix.channels[.input(.interface)] == nil && mix.name(source) == "Desk mic")
    #expect(mix.send(source, .room).enabled && mix.isProtected(source, .virtualMic))
    #expect(mix.sources.contains(source) && mix.unavailableReason(source) == nil)
}

@Test func replacementNeverSwapsTheMicrophone() {
    let moved = Device(id: "usb-2", name: Device.interface.name)
    let source = Source.input(moved)
    func replaced(_ selection: InputChannels, _ before: [String], with after: [String]) -> Mix {
        var hardware = Hardware.fixture
        hardware.channelNames[Device.interface.id] = before
        var mix = Mix.demo(using: hardware)
        mix.setInputChannels(selection, of: .input(.interface))
        mix.updateHardware(Hardware(inputs: [moved], outputs: [moved, .speakers], channelNames: ["usb-2": after]))
        mix.replaceDevice(of: .input(.interface), with: moved)
        #expect(mix.send(source, .virtualMic).enabled)
        return mix
    }
    let names = ["Input 1", "Input 2"]
    #expect(replaced(.mono(1), names, with: names).usableChannels(source) == .mono(1))
    #expect(replaced(.mono(1), ["", ""], with: ["", ""]).usableChannels(source) == .mono(1))
    // The same number is something else here, so ask, and send nothing until then.
    for after in [["Loopback", "Input 1"], ["Input 2", "Input 1"], ["Loopback 1", "Loopback 2"], []] {
        let unsure = replaced(.mono(0), names, with: after)
        #expect(unsure.unavailableReason(source) == "Choose a channel")
        #expect(!unsure.routePlan.outputs.contains { $0.sends.contains { $0.source == source.rawValue } })
    }
}

@Test func engineReportsShowAsStatus() {
    var mix = Mix.demo(using: .fixture)
    var report = LiveEngine.Report()
    report.driver = .missing
    report.status.isMixing = true
    report.status.sources = [Source.music.rawValue: .notRunning, Source.chat.rawValue: .severalCopies(2),
                             Source.browser.rawValue: .waiting, "input:usb": .failed("In use."), "input:hdmi": .running]
    report.status.outputs = ["personal": .failed("Busy."), "room": .running, Bus.virtualMic.key: .disconnected]
    mix.session = Session(report: report, mix: mix)
    #expect(mix.unavailableReason(.music) == "Not running")
    #expect(mix.unavailableReason(.chat) == "2 copies open")
    #expect(mix.unavailableReason(.browser) == nil && mix.session.waiting == [.browser])
    #expect(mix.unavailableReason(.input(.interface)) == "Couldn’t open")
    #expect(mix.unavailableReason(.input(.capture)) == nil)
    #expect(!mix.connected(.personal) && mix.session.outputProblems == [.personal: "Busy."])
    #expect(mix.connected(.room) && !mix.connected(.virtualMic))
    report.status.sources = [Source.music.rawValue: .noSignal, "input:usb": .needsMicrophoneAccess]
    mix.session = Session(report: report, mix: mix)
    #expect(mix.unavailableReason(.music) == "Not captured")
    #expect(mix.unavailableReason(.input(.interface)) == "No microphone access")
}
