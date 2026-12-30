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
    let (profiles, notice) = ProfileStore(defaults: settings.defaults, preview: nil).load(hardware: .fixture)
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
    let (profiles, notice) = store.load(hardware: .fixture)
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
        let (profiles, notice) = store.load(hardware: .fixture, now: Date(timeIntervalSince1970: Double(damaged.count)))
        guard case let .damaged(nil, key) = notice else {
            Issue.record("Expected a notice for \(damaged)")
            continue
        }
        #expect(profiles.items.count == 1 && profiles.mix.sources.isEmpty)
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
    let (profiles, notice) = store.load(hardware: .fixture)
    #expect(profiles.items.map(\.name) == ["Untitled", "Second"])
    guard case let .damaged(1, key) = notice else {
        Issue.record("Expected one lost profile")
        return
    }
    #expect(settings.defaults.data(forKey: key) == damaged)
    // The profile that was selected is the one that's gone.
    #expect(profiles.current.name == "Untitled")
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

private extension Profiles {
    mutating func removeCurrentOutput(_ bus: Bus) {
        mix.removeOutput(bus)
    }
}
