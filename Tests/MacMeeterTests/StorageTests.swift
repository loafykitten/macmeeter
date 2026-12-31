import Foundation
@testable import MacMeeter
import MixerEngine
import Testing

private struct TemporaryDefaults: ~Copyable {
    let name = "MacMeeterTests." + UUID().uuidString
    let defaults: UserDefaults

    init() {
        defaults = UserDefaults(suiteName: name)!
    }

    deinit {
        defaults.removePersistentDomain(forName: name)
    }
}

@Test func freshStartHasNothingToHearOrRecord() {
    let settings = TemporaryDefaults()
    let loaded = ProfileStore(defaults: settings.defaults, preview: nil).load(hardware: .fixture)
    let (profiles, notice) = (loaded.profiles, loaded.notice)
    #expect(notice == nil)
    #expect(profiles.items.map(\.name) == ["Untitled"])
    #expect(profiles.mix.sources.isEmpty)
    #expect(profiles.mix.routePlan.sources.isEmpty && !profiles.mix.usesMicrophone)
}

/// Saved by the preview app at commit dea4b6f.
private let previewData = Data(#"""
{"selected":"5B1C0A52-0F0B-4C39-9F0E-1D8E0E0F7A11",
"items":[{"id":"5B1C0A52-0F0B-4C39-9F0E-1D8E0E0F7A11","name":"Friends",
"mix":{"channels":["Music",{"name":"Music","muted":false,"sends":[{"personal":{}},{"enabled":true,"level":65}]},
"input:usb",{"name":"Desk mic","icon":"headphones","device":{"id":"usb","name":"Microphone"},"muted":true,
"sends":[{"virtual":{"_0":"primary"}},{"enabled":true,"level":85},{"personal":{}},{"enabled":false,"level":40}]}],
"outputs":[{"personal":{}},{"name":"Headphones","exclusions":[],"icon":"radio.fill",
"device":{"id":"usb","name":"Microphone"},"level":70,"muted":false},
{"virtual":{"_0":"primary"}},{"name":"Stream","exclusions":["Voice Chat","input:usb"],"level":90,"muted":false}],
"virtualBuses":[{"virtual":{"_0":"primary"}}],"inputOrder":["input:usb"]}}]}
"""#.utf8)

@Test func previewProfilesKeepTheirSetupButNoRoutes() {
    let settings = TemporaryDefaults()
    let old = TemporaryDefaults()
    old.defaults.set(previewData, forKey: ProfileStore.previewKey)
    let store = ProfileStore(defaults: settings.defaults, preview: old.defaults)
    let loaded = store.load(hardware: .fixture)
    let (profiles, notice) = (loaded.profiles, loaded.notice)
    #expect(notice == .importedPreview)
    let mix = profiles.mix
    let input = Source.input(.interface)
    #expect(profiles.current.name == "Friends")
    #expect(mix.sources == [input])
    #expect(mix.name(input) == "Desk mic" && mix.channels[input]?.icon == .headphones && mix.channels[input]?
        .muted == true)
    #expect(mix.busMix(.personal).name == "Headphones" && mix.busMix(.personal).level == 70)
    #expect(mix.busMix(.personal).icon == .radio && mix.busMix(.personal).device?.id == "usb")
    #expect(mix.busMix(.virtualMic).name == "Stream" && mix.busMix(.virtualMic).exclusions == [input])
    // Levels stay. Nothing is switched on, so no microphone opens.
    #expect(mix.send(input, .virtualMic) == Send(enabled: false, level: 85))
    #expect(mix.send(input, .personal).level == 40)
    #expect(mix.routePlan.outputs.allSatisfy(\.sends.isEmpty) && !mix.usesMicrophone)
    // The preview's own data is untouched, and only imported once.
    #expect(old.defaults.data(forKey: ProfileStore.previewKey) == previewData)
    store.save(profiles)
    #expect(store.load(hardware: .fixture).notice == nil)
}

@Test func unreadableProfilesAreSetAsideAndNeverOverwritten() {
    let settings = TemporaryDefaults()
    let store = ProfileStore(defaults: settings.defaults, preview: nil)
    for damaged in ["not json", #"{"version":3,"items":[],"selected":"x"}"#, #"{"version":2,"items":[]}"#] {
        let data = Data(damaged.utf8)
        settings.defaults.set(data, forKey: ProfileStore.key)
        let loaded = store.load(hardware: .fixture, now: Date(timeIntervalSince1970: Double(damaged.count)))
        let (profiles, notice) = (loaded.profiles, loaded.notice)
        guard case let .damaged(nil, key) = notice else {
            Issue.record("Expected a notice for \(damaged)")
            continue
        }
        #expect(profiles.items.count == 1 && profiles.mix.sources.isEmpty && !loaded.isSafeToStart)
        store.save(profiles)
        #expect(settings.defaults.data(forKey: key) == data)
    }
}

@Test func oneDamagedProfileLeavesTheRest() throws {
    let settings = TemporaryDefaults()
    let store = ProfileStore(defaults: settings.defaults, preview: nil)
    var library = Profiles.demo(hardware: .fixture)
    library.create("Second", copyCurrent: true)
    library.create("Third", copyCurrent: false)
    store.save(library)
    let saved = try #require(settings.defaults.data(forKey: ProfileStore.key))
    var json = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
    var items = try #require(json["items"] as? [[String: Any]])
    items[2]["mix"] = "damaged"
    json["items"] = items
    let damaged = try JSONSerialization.data(withJSONObject: json)
    settings.defaults.set(damaged, forKey: ProfileStore.key)
    let loaded = store.load(hardware: .fixture)
    let (profiles, notice) = (loaded.profiles, loaded.notice)
    #expect(profiles.items.map(\.name) == ["Untitled", "Second"])
    // The profile in use is the one that's gone.
    #expect(!loaded.isSafeToStart)
    guard case let .unselected(1, key) = notice else {
        Issue.record("Expected one lost profile")
        return
    }
    #expect(settings.defaults.data(forKey: key) == damaged)
    #expect(profiles.current.name == "Untitled")
}

@MainActor
@Test func recoveryNeverStartsAProfileTheUserDidNotChoose() throws {
    let settings = TemporaryDefaults()
    let store = ProfileStore(defaults: settings.defaults, preview: nil)
    var library = Profiles.demo(hardware: .fixture)
    #expect(library.mix.usesMicrophone)
    library.create("Quiet", copyCurrent: false)
    store.save(library)
    let saved = try #require(settings.defaults.data(forKey: ProfileStore.key))
    var json = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
    json["selected"] = "nonsense"
    try settings.defaults.set(JSONSerialization.data(withJSONObject: json), forKey: ProfileStore.key)
    func launch() -> MixerModel {
        MixerModel(store: store, readHardware: { .fixture }, center: NotificationCenter())
    }
    let model = launch()
    #expect(model.profiles.items.count == 2 && !model.isMixing)
    #expect(model.notices.first?.actions.map(\.title) == ["Save a copy…", "OK"])
    // Nor the next time.
    #expect(!launch().isMixing)
}

@Test func longNamesStillReachTheDriver() {
    var library = Profiles.demo(hardware: .fixture)
    let long = String(repeating: "🎙️ Podcast ", count: 40)
    library.mix.configureVirtual(.virtual("a"), name: long)
    library.rename(long)
    library.create("Second", copyCurrent: false)
    library.mix.configureVirtual(.virtual("b"), name: long)
    #expect(library.endpoints.count == 3)
    #expect(library.endpoints.allSatisfy { $0.name.utf16.count <= 128 && !$0.name.isEmpty })
    // Different only at the end, which is cut off. Apps still need to tell them apart.
    library.mix.configureVirtual(.virtual("c"), name: long + "one")
    library.mix.configureVirtual(.virtual("d"), name: long + "two")
    library.mix.configureVirtual(.virtual("e"), name: long + "three")
    #expect(library.endpoints.count == 6 && Set(library.endpoints.map(\.name)).count == 6)
    #expect(library.endpoints.allSatisfy { $0.name.utf16.count <= 128 })
}

@Test func virtualMicrophonesOutliveProfileSwitches() {
    var library = Profiles.demo(hardware: .fixture)
    let first = library.selected
    library.mix.configureVirtual(.virtual("stream"), name: "Stream")
    library.create("Second", copyCurrent: false)
    library.mix.configureVirtual(.virtual("other"), name: "stream")
    // This profile's names come first. The other's double needs telling apart.
    #expect(library.endpoints == [Endpoint(id: "primary", name: "Virtual Mic"), Endpoint(id: "other", name: "stream"),
                                  Endpoint(id: "stream", name: "Stream (Untitled)")])
    #expect(library.reusableEndpoints.map(\.id) == ["stream"])
    #expect(library.isLastUse(of: .virtual("other")) && !library.isLastUse(of: .virtualMic))
    let ids = Set(library.endpoints.map(\.id))
    library.select(first)
    #expect(Set(library.endpoints.map(\.id)) == ids)
    library.removeCurrentOutput(.virtual("stream"))
    #expect(!library.endpoints.contains { $0.id == "stream" })
    for index in 0 ..< 40 where library.canAddEndpoint {
        library.mix.configureVirtual(.virtual("extra-\(index)"), name: "Extra \(index)")
    }
    #expect(library.endpoints.count == VirtualAudio.limit)
}

/// Another app may be recording from any of them.
@Test func newProfilesNeverPushOutAMicrophone() {
    var library = Profiles(hardware: .fixture)
    library.mix.removeOutput(.virtualMic)
    for index in 0 ..< VirtualAudio.limit {
        library.mix.configureVirtual(.virtual("mic-\(index)"), name: "Mic \(index)")
    }
    let ids = Set(library.endpoints.map(\.id))
    #expect(ids.count == VirtualAudio.limit && !library.canAddEndpoint)
    library.create("Second", copyCurrent: false)
    #expect(Set(library.endpoints.map(\.id)) == ids && library.mix.virtualBuses.isEmpty)
    // It can still use one of the others'.
    #expect(library.canAddVirtual && library.reusableEndpoints.count == VirtualAudio.limit)
    // With room, or when the usual one is there already, it comes with that.
    library.select(library.items[0].id)
    library.mix.removeOutput(.virtual("mic-0"))
    library.create("Third", copyCurrent: false)
    library.create("Fourth", copyCurrent: false)
    #expect(library.mix.virtualBuses == [.virtualMic] && library.endpoints.count == VirtualAudio.limit)
}

private extension Profiles {
    mutating func removeCurrentOutput(_ bus: Bus) {
        mix.removeOutput(bus)
    }
}
