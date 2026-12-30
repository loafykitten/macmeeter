import AppKit
import Combine
import Foundation

struct Profile: Identifiable, Equatable, Codable {
    let id: UUID
    var name: String
    var mix: Mix

    init(_ name: String, mix: Mix) {
        id = UUID()
        self.name = name
        self.mix = mix
    }
}

struct Profiles: Equatable, Codable {
    private(set) var items: [Profile]
    private(set) var selected: UUID

    init(hardware: Hardware) {
        let initial = Profile("Untitled", mix: .demo(using: hardware))
        items = [initial]
        selected = initial.id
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
        let newMix = copyCurrent ? mix : Mix(hardware: mix.hardware)
        let profile = Profile(name.trimmed, mix: newMix)
        items.append(profile)
        select(profile.id)
    }

    mutating func rename(_ name: String) {
        guard accepts(name, renaming: true) else { return }
        items[index].name = name.trimmed
    }

    mutating func deleteCurrent() {
        guard let next = items.first(where: { $0.id != selected }) else { return }
        let previous = selected
        select(next.id)
        items.removeAll { $0.id == previous }
    }

    static let key = "MacMeeter.demoProfiles.v1"

    static func load(from defaults: UserDefaults = .standard, hardware: Hardware) -> Self {
        guard let data = defaults.data(forKey: key),
              var saved = try? JSONDecoder().decode(Self.self, from: data),
              saved.items.contains(where: { $0.id == saved.selected }) else { return Self(hardware: hardware) }
        saved.updateHardware(hardware)
        return saved
    }

    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }
}

/// Saves once edits pause, or every `maxDelay` while they don't, and before the app can quit or lose focus.
@MainActor
final class ProfileSaver {
    private let defaults: UserDefaults
    private let delay: Duration
    private let maxDelay: Duration
    private var pending: Profiles?
    private var pendingSince: ContinuousClock.Instant?
    private var task: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []

    init(
        defaults: UserDefaults = .standard,
        delay: Duration = .milliseconds(400),
        maxDelay: Duration = .seconds(2),
        center: NotificationCenter = .default
    ) {
        self.defaults = defaults
        self.delay = delay
        self.maxDelay = maxDelay
        for name in [
            NSApplication.willTerminateNotification,
            NSApplication.willResignActiveNotification,
            NSWindow.willCloseNotification
        ] {
            center.publisher(for: name)
                .sink { [weak self] _ in
                    // AppKit posts these on the main thread. Flush before returning, or quitting wins the race.
                    MainActor.assumeIsolated { self?.flush() }
                }
                .store(in: &cancellables)
        }
    }

    func schedule(_ profiles: Profiles) {
        let now = ContinuousClock.now
        let started = pendingSince ?? now
        pending = profiles
        pendingSince = started
        let remaining = maxDelay - (now - started)
        if remaining <= .zero {
            flush()
            return
        }
        let wait = min(delay, remaining)
        task?.cancel()
        task = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard let self, !Task.isCancelled else { return }
            self.flush()
        }
    }

    func flush() {
        task?.cancel()
        task = nil
        pendingSince = nil
        guard let profiles = pending else { return }
        pending = nil
        profiles.save(to: defaults)
    }
}
