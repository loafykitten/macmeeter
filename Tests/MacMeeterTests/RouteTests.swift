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

/// An interface's own app can turn loopback on, which moves its channels along without changing the device.
@Test func microphoneThatTurnsIntoLoopbackIsNotSent() throws {
    let source = Source.input(.line)
    func hardware(_ names: [String]) -> Hardware {
        var hardware = Hardware.fixture
        hardware.channelNames[Device.line.id] = names
        return hardware
    }
    func isSent(_ mix: Mix) -> Bool {
        mix.routePlan.outputs.contains { $0.sends.contains { $0.source == source.rawValue } }
    }
    let before = hardware(["Mic 1", "Mic 2"]), after = hardware(["Loopback 1", "Loopback 2", "Mic 1", "Mic 2"])
    var mix = Mix(hardware: before)
    mix.addInput(.line)
    mix.setEnabled(true, source, .virtualMic)
    #expect(isSent(mix))
    mix.updateHardware(after)
    #expect(!isSent(mix) && !mix.usesMicrophone && mix.usableChannels(source) == nil)
    #expect(mix.unavailableReason(source) == "Choose a channel")
    // Saving and reopening doesn't count as choosing.
    var reopenedMix = try reopened(Profiles(starting: Profile("One", mix: mix))).mix
    reopenedMix.updateHardware(after)
    #expect(!isSent(reopenedMix))
    // It is the same microphone again once the channels are back.
    mix.updateHardware(before)
    #expect(isSent(mix))
    // Chosen on purpose, it stays, also after reopening.
    mix.updateHardware(after)
    mix.setInputChannels(.stereo(0, 1), of: source)
    #expect(isSent(mix) && mix.usableChannels(source) == .stereo(0, 1))
    reopenedMix = try reopened(Profiles(starting: Profile("One", mix: mix))).mix
    reopenedMix.updateHardware(after)
    #expect(isSent(reopenedMix))
    #expect(reopenedMix.routePlan.sources.map(\.kind) == [
        .input(uid: Device.line.id, channels: .stereo(0, 1), allowsLoopback: true)
    ])
    mix.setInputChannels(.mono(2), of: source)
    #expect(mix.routePlan.sources.map(\.kind) == [.input(uid: Device.line.id, channels: .mono(2))])
}

@Test func chosenChannelsAreSavedAndUsed() throws {
    var hardware = Hardware.fixture
    hardware.channelNames[Device.line.id] = ["A", "B", "C", "D"]
    var profiles = Profiles(hardware: hardware)
    profiles.mix.addInput(.line)
    profiles.mix.setInputChannels(.stereo(2, 3), of: .input(.line))
    let restored = try reopened(profiles)
    #expect(restored.mix.routePlan.sources == [
        RoutePlan.Source(id: "input:line", kind: .input(uid: "line", channels: .stereo(2, 3)))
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
                                channelNames: ["usb-2": ["Input 1", "Input 2"]]))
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

@Test func replacementNeverTurnsAMicrophoneIntoLoopback() {
    let moved = Device(id: "usb-2", name: Device.interface.name)
    let source = Source.input(moved)
    func replaced(_ selection: InputChannels, with names: [String]) -> Mix {
        var mix = Mix.demo(using: .fixture)
        mix.setInputChannels(selection, of: .input(.interface))
        mix.updateHardware(Hardware(inputs: [moved], outputs: [.speakers], channelNames: ["usb-2": names]))
        mix.replaceDevice(of: .input(.interface), with: moved)
        #expect(mix.send(source, .virtualMic).enabled)
        return mix
    }
    #expect(replaced(.mono(1), with: ["Input 1", "Input 2"]).channels[source]?.inputChannels == .mono(1))
    // The same number is now the Mac's own sound, so go back to a real input.
    #expect(replaced(.mono(0), with: ["Loopback", "Input 1"]).channels[source]?.inputChannels == .mono(1))
    #expect(replaced(.stereo(1, 2), with: ["Input 1", "Input 2", "Loopback"]).channels[source]?
        .inputChannels == .mono(0))
    // Nothing but loopback: ask, and send nothing until then.
    let unsure = replaced(.mono(0), with: ["Loopback 1", "Loopback 2"])
    #expect(unsure.unavailableReason(source) == "Choose a channel")
    #expect(!unsure.routePlan.outputs.contains { $0.sends.contains { $0.source == source.rawValue } })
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
