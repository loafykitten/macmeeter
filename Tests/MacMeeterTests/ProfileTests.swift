import Foundation
@testable import MacMeeter
import Testing

@Test func oneRenameableProfileWithIndependentDuplicates() {
    var library = Profiles.demo(hardware: .fixture)
    #expect(library.items.map(\.name) == ["Untitled"])
    #expect(library.mix.virtualBuses == [.virtualMic])
    let original = library.selected
    library.mix.configureVirtual(.virtualMic, name: "Virtual Mic", excluding: [.chat])
    library.rename("  Music with friends  ")
    #expect(library.current.name == "Music with friends")
    library.mix.setEnabled(true, .music, .virtualMic)
    library.mix.setLevel(30, .music, .virtualMic)
    library.create("Co-op", copyCurrent: true)
    #expect(library.mix.send(.music, .virtualMic).level == 30)
    library.mix.configureVirtual(.virtualMic, name: "Virtual Mic")
    library.mix.setEnabled(true, .chat, .virtualMic)
    library.mix.setEnabled(false, .music, .virtualMic)
    #expect(library.mix.gain(.chat, .virtualMic) > 0)
    #expect(library.mix.gain(.music, .virtualMic) == 0)
    library.select(original)
    #expect(library.mix.isProtected(.chat, .virtualMic))
    #expect(library.mix.gain(.chat, .virtualMic) == 0)
    #expect(library.mix.gain(.music, .virtualMic) == 0.27)
    library.rename("co-OP")
    library.create("   ", copyCurrent: false)
    #expect(library.current.name == "Music with friends")
    #expect(library.items.count == 2)
}

@Test func independentVirtualOutputsPreventEchoByDestination() {
    var mix = Mix.demo(using: .fixture)
    let second = Bus.virtual("example")
    mix.configureVirtual(.virtualMic, name: "Virtual Mic", excluding: [.chat])
    mix.configureVirtual(second, name: "Stream")
    #expect(mix.summary(second) == "Silence")
    mix.setEnabled(true, .chat, second)
    mix.setLevel(80, .chat, second)
    mix.setEnabled(true, .chat, .virtualMic)
    #expect(mix.summary(second) == "Voice Chat")
    #expect(mix.gain(.chat, .virtualMic) == 0)
    mix.configureVirtual(second, name: "Other mic", excluding: [.chat])
    #expect(mix.isProtected(.chat, second))
    #expect(mix.gain(.chat, second) == 0)
    mix.configureVirtual(second, name: "Other mic")
    #expect(!mix.send(.chat, second).enabled)
    mix.removeOutput(second)
    #expect(mix.buses == [.personal, .room, .virtualMic])
    #expect(mix.channels[.chat]?.sends[second] == nil)
}

@Test func persistenceKeepsRoutesAndDropsSimulationFailures() throws {
    let name = "MacMeeterTests." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let store = ProfileStore(defaults: defaults, preview: nil)
    var library = Profiles.demo(hardware: .fixture)
    let first = library.selected
    library.create("New", copyCurrent: false)
    #expect(library.mix.sources.isEmpty)
    library.mix.add(.chat)
    let second = Bus.virtual(UUID().uuidString)
    library.mix.configureVirtual(second, name: "Broadcast")
    library.mix.setEnabled(true, .chat, second)
    library.mix.setLevel(68, .chat, second)
    library.mix.session.missingOutput = .interface
    library.mix.session.captureAllowed = false
    library.select(first)
    #expect(!library.mix.session.captureAllowed)
    library.select(library.items[1].id)
    store.save(library)
    let loaded = store.load(hardware: .fixture)
    #expect(loaded.notice == nil && loaded.isSafeToStart)
    var restored = loaded.profiles
    #expect(restored.selected == library.selected)
    #expect(restored.mix.session == Session())
    #expect(restored.mix.virtualBuses == [.virtualMic, second])
    #expect(restored.mix.gain(.chat, second) == 0.612)
    restored.delete(restored.selected)
    restored.delete(restored.selected)
    #expect(restored.items.count == 1)
    #expect(restored.selected == first)
    #expect(restored.mix.virtualBuses == [.virtualMic])
}

@Test func physicalNamesAndIconsStayWithTheirProfile() throws {
    var profiles = Profiles.demo(hardware: .fixture)
    profiles.mix.customize(.input(.interface), name: "  Desk  ", icon: .headphones)
    profiles.mix.addInput(.line)
    profiles.mix.addInput(.instrument)
    #expect(profiles.mix.inputCount == 4)
    #expect(profiles.mix.availableInputs.isEmpty)
    profiles.mix.add(.player)
    #expect(profiles.mix.sources.contains(.player))
    profiles.mix.remove(.input(.line))
    #expect(profiles.mix.availableInputs == [.line])
    #expect(profiles.mix.channels[.input(.instrument)]?.device == .instrument)
    #expect(profiles.mix.summary(.virtualMic) == "Desk")
    let first = profiles.selected
    profiles.create("Second", copyCurrent: true)
    profiles.mix.customize(.input(.interface), name: "Back", icon: .guitar)
    profiles.select(first)
    var restored = try reopened(profiles)
    restored.updateHardware(.fixture)
    #expect(restored.mix.name(.input(.interface)) == "Desk")
    #expect(restored.mix.channels[.input(.interface)]?.icon == .headphones)
    #expect(restored.mix.gain(.input(.interface), .virtualMic) == 0.765)
}

/// Save and load again, as relaunching does.
func reopened(_ profiles: Profiles) throws -> Profiles {
    let name = "MacMeeterTests." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let store = ProfileStore(defaults: defaults, preview: nil)
    store.save(profiles)
    return store.load(hardware: Hardware()).profiles
}
