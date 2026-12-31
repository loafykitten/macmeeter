import Foundation
@testable import MacMeeter
import Testing

extension Device {
    static let interface = Self(id: "usb", name: "Microphone")
    static let capture = Self(id: "hdmi", name: "Capture Card")
    static let line = Self(id: "line", name: "Line In")
    static let instrument = Self(id: "guitar", name: "Instrument")
    static let speakers = Self(id: "built-in", name: "Studio Speakers")
    static let display = Self(id: "display", name: "Display Audio")
}

extension Hardware {
    static let fixture = Self(inputs: [.interface, .capture, .line, .instrument],
                              outputs: [.interface, .speakers, .display],
                              channelNames: ["usb": [""], "hdmi": ["Left", "Right"], "line": ["", ""], "guitar": [""]])
}

@Test func physicalDevicesUseTheirActualNamesUntilRenamed() {
    let duplex = Device(id: Device.interface.id, name: "Audio Interface 2x2")
    var mix = Mix.demo(using: Hardware(inputs: [duplex], outputs: [duplex, .speakers]))
    #expect(mix.busMix(.personal).name == duplex.name)
    #expect(mix.name(.input(.interface)) == duplex.name)
    #expect(mix.channels[.input(.interface)]?.subtitle == nil)
    #expect(mix.busMix(.personal).subtitle == nil)
    mix.customize(.personal, name: "  Headphones  ", icon: .headphones)
    mix.customize(.input(.interface), name: "Desk mic", icon: .microphone)
    #expect(mix.busMix(.personal).name == "Headphones")
    #expect(mix.busMix(.personal).subtitle == duplex.name)
    #expect(mix.channels[.input(.interface)]?.subtitle == duplex.name)
    #expect(mix.name(.input(.interface)) == "Desk mic")
    mix.customize(.personal, name: duplex.name, icon: .mixer)
    mix.customize(.input(.interface), name: duplex.name, icon: .wave)
    #expect(mix.busMix(.personal).subtitle == nil)
    #expect(mix.channels[.input(.interface)]?.subtitle == nil)
    #expect(mix.busMix(.personal).icon == .mixer)
    #expect(mix.channels[.input(.interface)]?.icon == .wave)
}

@Test func deviceBindingsSurviveRenameDisconnectAndReordering() {
    var mix = Mix.demo(using: .fixture)
    mix.customize(.personal, name: "Desk", icon: .mixer)
    let replacement = Device(id: "other", name: Device.interface.name)
    mix.updateHardware(Hardware(inputs: [replacement], outputs: [.display, replacement, .speakers]))
    #expect(!mix.connected(.personal))
    #expect(mix.connected(.room))
    #expect(mix.unavailableReason(.input(.interface)) == "Disconnected")
    #expect(mix.gain(.input(.interface), .virtualMic) == 0)
    #expect(mix.busMix(.personal).subtitle == Device.interface.name)
    let renamed = Device(id: Device.interface.id, name: "Updated hardware name")
    mix.updateHardware(Hardware(inputs: [.line, renamed], outputs: [.speakers, renamed]))
    #expect(mix.connected(.personal))
    #expect(mix.busMix(.personal).name == "Desk")
    #expect(mix.busMix(.personal).subtitle == renamed.name)
    #expect(mix.busMix(.personal).icon == .mixer)
    #expect(mix.name(.input(.interface)) == renamed.name)
    #expect(mix.channels[.input(.interface)]?.subtitle == nil)
    #expect(mix.gain(.input(.interface), .virtualMic) == 0.765)
}

@Test func profilesKeepIndependentOutputLabelsAndIcons() throws {
    var profiles = Profiles.demo(hardware: .fixture)
    profiles.mix.customize(.room, name: "Den", icon: .radio)
    profiles.mix.customize(.virtualMic, name: "Ignored", icon: .cable)
    let first = profiles.selected
    profiles.create("Second", copyCurrent: true)
    profiles.mix.customize(.room, name: "Speakers", icon: .speaker)
    var restored = try reopened(profiles)
    restored.updateHardware(.fixture)
    #expect(restored.mix.busMix(.room).name == "Speakers")
    #expect(restored.mix.busMix(.room).icon == .speaker)
    restored.select(first)
    #expect(restored.mix.busMix(.room).name == "Den")
    #expect(restored.mix.busMix(.room).subtitle == Device.speakers.name)
    #expect(restored.mix.busMix(.room).icon == .radio)
    #expect(restored.mix.busMix(.virtualMic).name == "Virtual Mic")
    restored.create("New", copyCurrent: false)
    #expect(restored.mix.busMix(.room).name == Device.speakers.name)
    #expect(restored.mix.sources.isEmpty)
}

@Test func noInventedDevicesOrDuplicateAssignments() {
    var mix = Mix.demo(using: Hardware(outputs: [.speakers]))
    #expect(mix.inputCount == 0)
    #expect(mix.busMix(.personal).name == Device.speakers.name)
    #expect(mix.busMix(.room).device == nil)
    #expect(!mix.connected(.room))
    mix.assign(.speakers, to: .room)
    mix.assign(.display, to: .room)
    #expect(mix.busMix(.room).device == nil)
    mix.addInput(.line)
    #expect(mix.inputCount == 0)
    mix.updateHardware(.fixture)
    mix.addInput(.line)
    mix.addInput(.line)
    #expect(mix.inputCount == 1)
    #expect(mix.buses.allSatisfy { !mix.send(.input(.line), $0).enabled })
}

@Test func threePhysicalMixesIndependentOfVirtualCount() throws {
    let fourth = Device(id: "fourth", name: "Fourth")
    var hardware = Hardware.fixture
    hardware.outputs.append(fourth)
    var mix = Mix.demo(using: hardware)
    mix.addPhysical(.speakers)
    #expect(mix.physicalBuses == [.personal, .room])
    mix.addPhysical(.display)
    mix.addPhysical(fourth)
    #expect(mix.physicalBuses == [.personal, .room, .third])
    #expect(mix.busMix(.third).device == .display)
    #expect(mix.summary(.third) == "Silence")
    mix.customize(.third, name: "Monitor", icon: .display)
    mix.setEnabled(true, .music, .third)
    mix.configureVirtual(.virtual("another"), name: "Another")
    #expect(mix.buses.count == 5)
    var restored = try JSONDecoder().decode(Mix.self, from: JSONEncoder().encode(mix))
    restored.updateHardware(hardware)
    #expect(restored.summary(.third) == "Music")
    #expect(restored.busMix(.third).subtitle == Device.display.name)
    restored.assign(fourth, to: .third)
    #expect(restored.busMix(.third).name == fourth.name)
    restored.assign(.display, to: .third)
    #expect(restored.busMix(.third).name == "Monitor")
    #expect(restored.busMix(.third).icon == .display)
    restored.removeOutput(.third)
    #expect(restored.channels[.music]?.sends[.third] == nil)
    restored.addPhysical(fourth)
    #expect(restored.busMix(.third).device == fourth)
    #expect(restored.summary(.third) == "Silence")
    #expect(restored.virtualBuses.count == 2)
}

@Test func allDetectedInputsCanBeAddedAndRetainDistinctSends() throws {
    let devices = (0 ..< 16).map { Device(id: "device-\($0)", name: "Same model") }
    var mix = Mix(hardware: Hardware(inputs: devices, outputs: [.speakers]))
    for (index, device) in devices.enumerated() {
        mix.addInput(device)
        mix.setEnabled(true, .input(device), .personal)
        mix.setLevel(index, .input(device), .personal)
    }
    #expect(mix.inputCount == 16)
    #expect(mix.availableInputs.isEmpty)
    mix.customize(.input(devices[15]), name: "Last", icon: .piano)
    var saved = try JSONDecoder().decode(Mix.self, from: JSONEncoder().encode(mix))
    saved.updateHardware(Hardware(inputs: devices.reversed(), outputs: [.speakers]))
    #expect(saved.sources == devices.map(Source.input))
    #expect(saved.name(.input(devices[15])) == "Last")
    #expect(saved.channels[.input(devices[15])]?.subtitle == "Same model")
    for (index, device) in devices.enumerated() {
        #expect(saved.send(.input(device), .personal).level == index)
    }
}

@Test func compactWindowCanReachEveryPhysicalAndVirtualOutput() {
    var mix = Mix.demo(using: .fixture)
    mix.addPhysical(.display)
    mix.configureVirtual(.virtual("second"), name: "Second")
    let narrow = Columns(width: 844, mix: mix, physicalOffset: 1, virtualOffset: 1)
    #expect(narrow.buses == [.room, .third, .virtual("second")])
    let normal = Columns(width: 1004, mix: mix, physicalOffset: 1, virtualOffset: 0)
    #expect(normal.buses == [.personal, .room, .third, .virtualMic])
    let wide = Columns(width: 1300, mix: mix, physicalOffset: 0, virtualOffset: 0)
    #expect(wide.buses == mix.buses)
}
