import AppKit
@testable import MacMeeter
import MixerEngine
import SwiftUI
import Testing

// A sheet can stay open while devices change and while the menu bar switches profiles.

private let line = Source.input(.line)

private func library(_ names: [String], _ channels: InputChannels = .mono(0)) -> Profiles {
    var hardware = Hardware.fixture
    hardware.channelNames[Device.line.id] = names
    var profiles = Profiles(hardware: hardware)
    profiles.mix.addInput(.line)
    profiles.mix.setInputChannels(channels, of: line)
    profiles.mix.setEnabled(true, line, .virtualMic)
    return profiles
}

private func rename(_ profiles: inout Profiles, channels names: [String]) {
    var hardware = profiles.mix.hardware
    hardware.channelNames[Device.line.id] = names
    profiles.updateHardware(hardware)
}

@Test func savingAnInputNeverApprovesChannelsThatMoved() {
    // With the picker untouched, and with a choice made from the old channels.
    for choice in [nil, InputChannels.mono(1)] {
        var profiles = library(["Mic 1", "Mic 2"])
        var draft = Draft(.input(line), of: profiles)
        draft.name = "Desk"
        if let choice { draft.inputChannels = choice }
        rename(&profiles, channels: ["Loopback 1", "Loopback 2", "Mic 1", "Mic 2"])
        #expect(draft.save(to: &profiles) == .refused)
        #expect(draft.channelsMoved && draft.inputChannels == nil && draft.channelNames.count == 4)
        #expect(profiles.mix.usableChannels(line) == nil && profiles.mix.name(line) != "Desk")
        // Saving the rest still doesn't choose.
        #expect(draft.save(to: &profiles) == .saved(new: nil))
        #expect(profiles.mix.usableChannels(line) == nil && profiles.mix.name(line) == "Desk")
        draft = Draft(.input(line), of: profiles)
        draft.inputChannels = .mono(2)
        #expect(draft.save(to: &profiles) == .saved(new: nil))
        #expect(profiles.mix.usableChannels(line) == .mono(2))
    }
}

@Test func onlyChannelLeftCanBePicked() {
    var profiles = library(["Loopback 1", "Loopback 2", "Mic 1"], .mono(2))
    rename(&profiles, channels: ["Mic 1"])
    var draft = Draft(.input(line), of: profiles)
    #expect(draft.asksForChannels && draft.inputChannels == nil)
    draft.inputChannels = .mono(0)
    #expect(draft.save(to: &profiles) == .saved(new: nil) && profiles.mix.usableChannels(line) == .mono(0))
    #expect(!Draft(.input(line), of: profiles).asksForChannels)
}

@Test func sheetFromAnotherProfileSavesNothing() {
    var profiles = library(["Mic"])
    let first = profiles.selected
    profiles.create("Second", copyCurrent: true)
    let second = profiles.selected
    let editors: [Editor] = [.input(line), .output(.personal), .virtual(.virtualMic), .rename, .duplicate, .newProfile]
    for editor in editors {
        profiles.select(first)
        var draft = Draft(editor, of: profiles)
        draft.name = "Changed"
        draft.exclusions = [line]
        profiles.select(second)
        let before = profiles
        #expect(draft.save(to: &profiles) == .outdated)
        #expect(profiles == before)
    }
}

@Test func fullListStartsWithAMicrophoneToShare() {
    var profiles = Profiles(hardware: .fixture)
    for index in 1 ..< VirtualAudio.limit {
        profiles.mix.configureVirtual(.virtual("mic-\(index)"), name: "Mic \(index)")
    }
    profiles.create("Second", copyCurrent: false)
    #expect(!profiles.canAddEndpoint)
    let ids = Set(profiles.endpoints.map(\.id))
    let new = Bus.virtual("new")
    var draft = Draft(.virtual(new), of: profiles)
    #expect(draft.reused?.name == draft.name)
    draft.reused = profiles.reusableEndpoints.last
    #expect(draft.reused?.name == draft.name)
    #expect(draft.save(to: &profiles) == .saved(new: draft.reused.map { .virtual($0.id) }))
    #expect(Set(profiles.endpoints.map(\.id)) == ids && profiles.mix.outputs[new] == nil)
}

/// One interface is often both, and agreeing to a microphone is not the same as agreeing to a speaker.
@MainActor
@Test func reconnectingAnInputAndAnOutputAreSeparateQuestions() throws {
    let suite = "MacMeeterTests." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let old = Device(id: "old", name: "Interface"), new = Device(id: "new", name: "Interface")
    var hardware = Hardware(inputs: [old], outputs: [old], channelNames: ["old": ["Mic"], "new": ["Mic"]])
    let model = MixerModel(store: ProfileStore(defaults: defaults, preview: nil), readHardware: { hardware },
                           center: NotificationCenter())
    model.profiles.mix.addInput(old)
    model.profiles.mix.setEnabled(true, .input(old), .virtualMic)
    hardware.inputs = [new]
    hardware.outputs = [new]
    model.profiles.updateHardware(hardware)
    let notices = model.notices.filter { $0.id.hasPrefix("moved") }
    #expect(notices.count == 2 && Set(notices.map(\.id)).count == 2 && Set(notices.map(\.text)).count == 2)
    #expect(Set(notices.flatMap(\.actions).map(\.title)).count == 2)
    let output = try #require(notices.first { $0.text.contains("Play") })
    output.actions[0].perform()
    #expect(model.profiles.mix.connected(.personal))
    #expect(model.profiles.mix.unavailableReason(.input(old)) == "Disconnected")
    model.notices.first { $0.text.contains("input") }?.actions[0].perform()
    #expect(model.profiles.mix.usableChannels(.input(new)) == .mono(0))
}

/// Accepting for the output and for the input could otherwise pick a different one each time.
@Test func twoOfTheSameModelAreNotOffered() {
    let old = Device(id: "old", name: "Interface"), one = Device(id: "1", name: "Interface")
    let two = Device(id: "2", name: "Interface")
    /// The old one is gone, and these are here instead.
    func mix(_ inputs: [Device], _ outputs: [Device]) -> Mix {
        var hardware = Hardware(inputs: [old], outputs: [old, .speakers],
                                channelNames: ["old": ["Mic"], "1": ["Mic"], "2": ["Mic"]])
        var mix = Mix(hardware: hardware)
        mix.addInput(old)
        hardware.inputs = inputs
        hardware.outputs = outputs + [.speakers]
        mix.updateHardware(hardware)
        return mix
    }
    func offers(_ mix: Mix) -> [Device?] {
        [mix.possibleReplacement(for: .personal), mix.possibleReplacement(for: .input(old))]
    }
    #expect(offers(mix([one], [one])) == [one, one])
    #expect(offers(mix([one, two], [two, one])) == [nil, nil])
    // One of them is in use as an input already, and the other as an output.
    var taken = mix([one, two], [one, two])
    taken.addInput(one)
    taken.assign(two, to: .room)
    #expect(taken.busMix(.room).device == two && taken.channels[.input(one)] != nil && offers(taken) == [nil, nil])
    // Together they could do what the old one did, but not as one device. Half of one can't either.
    #expect(offers(mix([one], [])) == [nil, nil] && offers(mix([], [one])) == [nil, nil])
    #expect(offers(mix([one], [two])) == [nil, nil])
    // Many small USB devices are separate for input and output, and always were.
    var separate = Mix(hardware: Hardware(inputs: [one], outputs: [old, .speakers], channelNames: ["1": ["Mic"]]))
    separate.updateHardware(Hardware(inputs: [one], outputs: [two, .speakers], channelNames: ["1": ["Mic"]]))
    #expect(separate.possibleReplacement(for: .personal) == two)
    var refused = mix([one, two], [one, two])
    refused.replaceDevice(of: .input(old), with: one)
    #expect(refused.unavailableReason(.input(old)) == "Disconnected")
}

/// The two questions are answered one at a time, and devices can come and go in between.
@Test func bothHalvesOfAnInterfaceGoToTheSameOne() throws {
    let old = Device(id: "old", name: "Interface"), one = Device(id: "1", name: "Interface")
    let two = Device(id: "2", name: "Interface")
    func hardware(_ inputs: [Device], _ outputs: [Device]) -> Hardware {
        Hardware(inputs: inputs, outputs: outputs + [.speakers],
                 channelNames: ["old": ["Mic"], "1": ["Mic"], "2": ["Mic"]])
    }
    var mix = Mix(hardware: hardware([old], [old]))
    mix.addInput(old)
    mix.setEnabled(true, .input(old), .virtualMic)
    // Only half of it is here so far.
    mix.updateHardware(hardware([], [one]))
    #expect(mix.possibleReplacement(for: .personal) == nil)
    mix.updateHardware(hardware([one], [one]))
    mix.replaceDevice(of: .personal, with: one)
    #expect(mix.busMix(.personal).device == one)
    // Its input drops out, and another of the same model turns up.
    for outputs in [[one, two], [one]] {
        mix.updateHardware(hardware([two], outputs))
        #expect(mix.possibleReplacement(for: .input(old)) == nil)
    }
    // That holds after reopening too.
    var restored = try reopened(Profiles(starting: Profile("One", mix: mix))).mix
    restored.updateHardware(hardware([two], [one, two]))
    #expect(restored.possibleReplacement(for: .input(old)) == nil)
    mix.updateHardware(hardware([one], [one]))
    #expect(mix.possibleReplacement(for: .input(old)) == one)
    mix.replaceDevice(of: .input(old), with: one)
    #expect(mix.usableChannels(.input(one)) == .mono(0) && mix.send(.input(one), .virtualMic).enabled)
    // All of it has moved, so the next move is a new question.
    mix.updateHardware(hardware([two], [two]))
    #expect(mix.possibleReplacement(for: .personal) == two && mix.possibleReplacement(for: .input(one)) == two)
}

/// The other half of the new one belongs to something else, so the two could never come together on it.
@Test func interfaceWithAHalfInUseIsNotOffered() {
    let devices = ["A", "B", "C"].map { Device(id: $0, name: "Interface") }
    func hardware(_ here: [Int]) -> Hardware {
        Hardware(inputs: here.map { devices[$0] }, outputs: here.map { devices[$0] } + [.speakers, .display],
                 channelNames: ["A": ["Mic"], "B": ["Mic"], "C": ["Mic"]])
    }
    var mix = Mix(hardware: hardware([0]))
    mix.addInput(devices[0])
    mix.updateHardware(hardware([1]))
    mix.assign(devices[1], to: .room)
    #expect(mix.busMix(.room).device == devices[1] && mix.possibleReplacement(for: .input(devices[0])) == nil)
    // Two of them were in use, and one new one can only stand in for one.
    var both = Mix(hardware: hardware([0, 1]))
    both.addInput(devices[0])
    both.addInput(devices[1])
    #expect(both.busMix(.personal).device == devices[0] && both.busMix(.room).device == devices[1])
    both.updateHardware(hardware([2]))
    both.replaceDevice(of: .personal, with: devices[2])
    #expect(both.possibleReplacement(for: .input(devices[1])) == nil)
    #expect(both.possibleReplacement(for: .input(devices[0])) == devices[2])
}

/// Identical interfaces come and go, a half at a time, and the user says yes to everything. The microphone and the
/// output started out on one of them, so a yes must never leave them on two.
@Test func randomReconnectingNeverSplitsAnInterface() {
    let speakers = Device.speakers
    var random = SystemRandomNumberGenerator()
    for _ in 0 ..< 2000 {
        let first = Device(id: "0", name: "Interface")
        func hardware(_ inputs: [Int], _ outputs: [Int]) -> Hardware {
            Hardware(inputs: inputs.map { Device(id: "\($0)", name: "Interface") },
                     outputs: outputs.map { Device(id: "\($0)", name: "Interface") } + [speakers],
                     channelNames: Dictionary(uniqueKeysWithValues: inputs.map { ("\($0)", ["Mic"]) }))
        }
        var mix = Mix(hardware: hardware([0], [0]))
        mix.addInput(first)
        var steps: [String] = []
        for _ in 0 ..< 12 {
            // One that was gone doesn't come back. Each is new, as on another port.
            let devices = (1 ... 5).map { _ in Int.random(in: 1 ... 9, using: &random) }
            let inputs = Set(devices.prefix(Int.random(in: 0 ... 3, using: &random)))
            let outputs = Bool.random(using: &random) ? inputs : Set(devices.suffix(Int.random(in: 0 ... 3,
                                                                                               using: &random)))
            mix.updateHardware(hardware(inputs.shuffled(), outputs.shuffled()))
            steps.append("in \(inputs) out \(outputs)")
            let source = mix.sources[0]
            var questions = [0, 1]
            questions.shuffle(using: &random)
            for question in questions where Bool.random(using: &random) {
                if question == 0, let device = mix.possibleReplacement(for: .personal) {
                    mix.replaceDevice(of: .personal, with: device)
                } else if question == 1, let device = mix.possibleReplacement(for: source) {
                    mix.replaceDevice(of: source, with: device)
                } else {
                    continue
                }
                steps.append(question == 0 ? "output" : "input")
                let input = mix.channels[mix.sources[0]]?.device?.id, output = mix.busMix(.personal).device?.id
                let bothWork = mix.connected(.personal) && inputs.contains { input == "\($0)" }
                #expect(
                    input == output || !bothWork,
                    "\(steps.joined(separator: ", ")): \(input ?? "") \(output ?? "")"
                )
            }
        }
    }
}

/// It moved again before the other half had followed.
@Test func halfThatMovesTwiceIsStillFollowed() {
    let devices = ["A", "B", "C"].map { Device(id: $0, name: "Interface") }
    func hardware(_ inputs: [Int], _ outputs: [Int]) -> Hardware {
        Hardware(inputs: inputs.map { devices[$0] }, outputs: outputs.map { devices[$0] } + [.speakers],
                 channelNames: ["A": ["Mic"], "B": ["Mic"], "C": ["Mic"]])
    }
    var mix = Mix(hardware: hardware([0], [0]))
    mix.addInput(devices[0])
    mix.updateHardware(hardware([1], [1]))
    mix.replaceDevice(of: .personal, with: devices[1])
    // Only half of each is left. The output can't follow C, because the microphone would be on B.
    var halves = mix
    halves.updateHardware(hardware([1], [2]))
    #expect(halves.possibleReplacement(for: .personal) == nil)
    mix.updateHardware(hardware([2], [2]))
    mix.replaceDevice(of: .personal, with: devices[2])
    #expect(mix.busMix(.personal).device == devices[2])
    #expect(mix.possibleReplacement(for: .input(devices[0])) == devices[2])
    mix.replaceDevice(of: .input(devices[0]), with: devices[2])
    #expect(mix.usableChannels(.input(devices[2])) == .mono(0))
}

/// Clicks through the real window, because closing a sheet is up to SwiftUI.
@MainActor
@Test func switchingProfilesClosesSheetsAndQuestions() async throws {
    let suite = "MacMeeterTests." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = ProfileStore(defaults: defaults, preview: nil)
    var profiles = Profiles.demo(hardware: .fixture)
    let first = profiles.selected
    profiles.create("Second", copyCurrent: true)
    store.save(profiles)
    let model = MixerModel(store: store, demo: true, readHardware: { .fixture }, center: NotificationCenter())
    let window = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: 1040, height: 640), styleMask: [.titled],
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: MixerView(model: model).frame(width: 1040, height: 640))
    window.orderFrontRegardless()
    defer {
        window.orderOut(nil)
        window.contentView = nil
    }
    func click(_ point: CGPoint) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            try window.sendEvent(#require(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: point.x, y: 640 - point.y), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1
            )))
        }
    }
    func sheets(_ count: Int) async throws -> Bool {
        for _ in 0 ..< 100 {
            if window.sheets.count == count { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
    try await Task.sleep(for: .milliseconds(400))
    // An output's name opens its editor. Sending a microphone to speakers asks first.
    for (name, point) in [("editor", CGPoint(x: 347, y: 72)), ("question", CGPoint(x: 312, y: 445))] {
        model.profiles.select(first)
        try await Task.sleep(for: .milliseconds(300))
        try click(point)
        #expect(try await sheets(1), "the \(name) didn’t open")
        model.profiles.select(profiles.selected)
        #expect(try await sheets(0), "the \(name) stayed open")
    }
    #expect(model.profiles.mix == profiles.mix)
}
