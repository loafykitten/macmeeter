import AppKit
import Combine
import Foundation

/// Reads and writes saved profiles. Whatever can't be read is set aside before anything replaces it.
struct ProfileStore {
    /// What the user should know about how their profiles were loaded.
    enum Notice: Equatable {
        /// Some or all saved data couldn't be read. The original is kept under `key`.
        case damaged(lost: Int?, key: String)
        case importedPreview

        var message: String {
            switch self {
            case let .damaged(lost?, _):
                "\(lost == 1 ? "1 profile" : "\(lost) profiles") couldn’t be read. The rest are here, and the original data is kept."
            case .damaged(nil, _): "Your saved profiles couldn’t be read. The original data is kept."
            case .importedPreview:
                "Your preview profiles are here. Demo apps are gone, and every input starts off until you send it somewhere."
            }
        }
    }

    static let key = "MacMeeter.profiles.v2"
    static let previewKey = "MacMeeter.demoProfiles.v1"
    static let previewDomain = "local.macmeeter.preview"
    static let backupPrefix = "MacMeeter.profiles.backup."

    let defaults: UserDefaults
    /// Where the preview kept its profiles. It was a separate app, so it had its own settings.
    var preview: UserDefaults? = UserDefaults(suiteName: previewDomain)

    func load(hardware: Hardware, now: Date = .now) -> (profiles: Profiles, notice: Notice?) {
        if let data = defaults.data(forKey: Self.key) {
            let saved = try? JSONDecoder().decode(Saved.self, from: data)
            let profiles = saved.flatMap { Profiles(items: $0.items, selected: $0.selected) }
            let lost = saved?.lost ?? 0
            let notice = profiles == nil || lost > 0
                ? Notice.damaged(lost: profiles == nil ? nil : lost, key: setAside(data, now: now)) : nil
            return (ready(profiles ?? Profiles(hardware: hardware), hardware), notice)
        }
        if let data = preview?.data(forKey: Self.previewKey),
           let old = try? JSONDecoder().decode(PreviewProfiles.self, from: data), let profiles = old.converted
        {
            return (ready(profiles, hardware), .importedPreview)
        }
        return (Profiles(hardware: hardware), nil)
    }

    func save(_ profiles: Profiles) {
        let saved = Saved(items: profiles.items, selected: profiles.selected)
        if let data = try? JSONEncoder().encode(saved) { defaults.set(data, forKey: Self.key) }
    }

    private func ready(_ profiles: Profiles, _ hardware: Hardware) -> Profiles {
        var profiles = profiles
        profiles.updateHardware(hardware)
        return profiles
    }

    private func setAside(_ data: Data, now: Date) -> String {
        let key = Self.backupPrefix + now.ISO8601Format()
        defaults.set(data, forKey: key)
        return key
    }
}

/// The saved format. A newer format gets a new key, so an older version never overwrites what it can't read.
private struct Saved: Codable {
    var version = 2
    let items: [Profile]
    let selected: UUID
    /// Profiles that were there but couldn't be read.
    private(set) var lost = 0

    enum CodingKeys: CodingKey {
        case version, items, selected
    }

    init(items: [Profile], selected: UUID) {
        self.items = items
        self.selected = selected
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        guard version == 2 else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: container, debugDescription: "Unknown version")
        }
        // One damaged profile shouldn't take the others with it.
        let read = try container.decode([Readable<Profile>].self, forKey: .items)
        items = read.compactMap(\.value)
        lost = read.count - items.count
        selected = (try? container.decode(UUID.self, forKey: .selected)) ?? UUID()
    }

    private struct Readable<Value: Decodable>: Decodable {
        let value: Value?

        init(from decoder: Decoder) throws {
            value = try? Value(from: decoder)
        }
    }
}

/// Profiles from the preview app, which had made-up apps and no real audio.
private struct PreviewProfiles: Decodable {
    struct Item: Decodable {
        let id: UUID
        let name: String
        let mix: Mix.Preview
    }

    let items: [Item]
    let selected: UUID

    var converted: Profiles? {
        Profiles(items: items.map { Profile($0.name, mix: Mix(preview: $0.mix), id: $0.id) }, selected: selected)
    }
}

/// Saves once edits pause, or every `maxDelay` while they don't, and before the app can quit or lose focus.
@MainActor
final class ProfileSaver {
    private let store: ProfileStore
    private let delay: Duration
    private let maxDelay: Duration
    private var pending: Profiles?
    private var pendingSince: ContinuousClock.Instant?
    private var task: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []

    init(
        store: ProfileStore,
        delay: Duration = .milliseconds(400),
        maxDelay: Duration = .seconds(2),
        center: NotificationCenter = .default
    ) {
        self.store = store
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
        store.save(profiles)
    }
}
