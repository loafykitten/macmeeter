import Foundation
import MixerEngine

struct Profile: Identifiable, Equatable, Codable {
    let id: UUID
    var name: String
    var mix: Mix

    init(_ name: String, mix: Mix, id: UUID = UUID()) {
        self.id = id
        self.name = name
        self.mix = mix
    }
}

struct Profiles: Equatable {
    private(set) var items: [Profile]
    private(set) var selected: UUID

    /// One empty profile. Nothing is captured or sent until the user adds it.
    init(hardware: Hardware) {
        self.init(starting: Profile("Untitled", mix: Mix(hardware: hardware)))
    }

    init(starting initial: Profile) {
        items = [initial]
        selected = initial.id
    }

    /// Nil if there are no profiles to use.
    init?(items: [Profile], selected: UUID) {
        guard let first = items.first else { return nil }
        self.items = items
        self.selected = items.contains { $0.id == selected } ? selected : first.id
    }

    private var index: Int {
        items.firstIndex { $0.id == selected } ?? 0
    }

    var current: Profile {
        items[index]
    }

    var mix: Mix {
        get { current.mix }
        set { items[index].mix = newValue }
    }

    mutating func select(_ id: UUID) {
        guard id != selected, items.contains(where: { $0.id == id }) else { return }
        let session = mix.session
        selected = id
        mix.session = session
    }

    mutating func updateHardware(_ hardware: Hardware) {
        for index in items.indices {
            items[index].mix.updateHardware(hardware)
        }
    }

    func accepts(_ name: String, renaming: Bool = false) -> Bool {
        let title = name.trimmed
        return !title.isEmpty && !items.contains { (!renaming || $0.id != selected) && $0.name.matches(title) }
    }

    mutating func create(_ name: String, copyCurrent: Bool) {
        guard accepts(name) else { return }
        var newMix = copyCurrent ? mix : Mix(hardware: mix.hardware)
        // One microphone too many would push out another that an app may be recording from.
        if !canAddEndpoint {
            let known = endpoints.map { Bus.virtual($0.id) }
            newMix.virtualBuses.filter { !known.contains($0) }.forEach { newMix.removeOutput($0) }
        }
        let profile = Profile(name.trimmed, mix: newMix)
        items.append(profile)
        select(profile.id)
    }

    mutating func rename(_ name: String) {
        guard accepts(name, renaming: true) else { return }
        items[index].name = name.trimmed
    }

    /// The last one stays.
    mutating func delete(_ id: UUID) {
        guard let next = items.first(where: { $0.id != id }) else { return }
        if id == selected { select(next.id) }
        items.removeAll { $0.id == id }
    }
}

// MARK: Virtual microphones

extension Profiles {
    /// Every virtual microphone any profile uses. Each stays published, silent, while another profile is active, so
    /// apps recording from one stay connected through a switch. It goes away when no profile uses it.
    /// The active profile's names win. A name used twice gets its profile's name added to tell them apart.
    var endpoints: [Endpoint] {
        var result: [Endpoint] = []
        for profile in [current] + items.filter({ $0.id != selected }) {
            for case let bus in profile.mix.virtualBuses {
                guard case let .virtual(id) = bus, !result.contains(where: { $0.id == id }) else { continue }
                let name = profile.mix.busMix(bus).name
                // Compare names as the driver will show them. Shortening can make different ones the same.
                let candidates = [name.shortened()] + [" (\(profile.name.shortened(to: 40)))"]
                    .map { name.shortened(adding: $0) }
                    + (2 ... 99).lazy.map { name.shortened(adding: " \($0)") }
                let free = candidates.first { candidate in !result.contains { $0.name.matches(candidate) } }
                result.append(Endpoint(id: id, name: free ?? id))
            }
        }
        return result
    }

    var canAddEndpoint: Bool {
        endpoints.count < VirtualAudio.limit
    }

    /// Whether this mix can have another, new or shared.
    var canAddVirtual: Bool {
        canAddEndpoint || !reusableEndpoints.isEmpty
    }

    /// Microphones other profiles use and this one doesn't. Reusing one means apps needn't be set up again.
    var reusableEndpoints: [Endpoint] {
        endpoints.filter { !mix.virtualBuses.contains(.virtual($0.id)) }
    }

    /// Whether removing this output takes its microphone away from other apps.
    func isLastUse(of bus: Bus) -> Bool {
        !items.contains { $0.id != selected && $0.mix.virtualBuses.contains(bus) }
    }
}
