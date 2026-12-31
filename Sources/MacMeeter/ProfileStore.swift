import Foundation

/// Reads and writes saved profiles. Whatever can't be read is set aside before anything replaces it.
struct ProfileStore {
    struct Loaded {
        let profiles: Profiles
        var notice: Notice?
        /// False if the profile in use couldn't be found, and another took its place. That one may send a microphone
        /// somewhere, so nothing should start until the user has looked.
        var isSafeToStart = true
    }

    /// What the user should know about how their profiles were loaded.
    enum Notice: Equatable {
        /// Some or all saved data couldn't be read. The original is kept under `key`.
        case damaged(lost: Int?, key: String)
        /// It isn't clear which profile was in use. Some may be missing too.
        case unselected(lost: Int, key: String)
        case importedPreview

        /// Where the original data is kept, if some couldn't be read.
        var backupKey: String? {
            switch self {
            case let .damaged(_, key), let .unselected(_, key): key
            case .importedPreview: nil
            }
        }

        var message: String {
            switch self {
            case let .damaged(lost?, _):
                "\(Self.count(lost)) couldn’t be read. The rest are here, and the original data is kept."
            case .damaged(nil, _):
                "Your saved profiles couldn’t be read, so mixing is stopped. The original data is kept."
            case let .unselected(lost, _):
                (lost > 0 ? "\(Self.count(lost)) couldn’t be read, including the one in use. " : "")
                    + "Mixing is stopped until you choose a profile and start it. The original data is kept."
            case .importedPreview:
                "Your preview profiles are here, without the demo apps. "
                    + "Every input starts off until you send it somewhere."
            }
        }

        private static func count(_ lost: Int) -> String {
            lost == 1 ? "1 profile" : "\(lost) profiles"
        }
    }

    static let key = "MacMeeter.profiles.v2"
    static let previewKey = "MacMeeter.demoProfiles.v1"
    static let previewDomain = "local.macmeeter.preview"
    static let backupPrefix = "MacMeeter.profiles.backup."

    let defaults: UserDefaults
    /// Where the preview kept its profiles. It was a separate app, so it had its own settings.
    var preview: UserDefaults? = UserDefaults(suiteName: previewDomain)

    func load(hardware: Hardware, now: Date = .now) -> Loaded {
        if let data = defaults.data(forKey: Self.key) { return load(data, hardware: hardware, now: now) }
        if let data = preview?.data(forKey: Self.previewKey),
           let old = try? JSONDecoder().decode(PreviewProfiles.self, from: data), let profiles = old.converted {
            return Loaded(profiles: ready(profiles, hardware), notice: .importedPreview)
        }
        return Loaded(profiles: Profiles(hardware: hardware))
    }

    private func load(_ data: Data, hardware: Hardware, now: Date) -> Loaded {
        guard let saved = try? JSONDecoder().decode(Saved.self, from: data),
              let profiles = Profiles(items: saved.items, selected: saved.selected ?? UUID()) else {
            return Loaded(
                profiles: Profiles(hardware: hardware),
                notice: .damaged(lost: nil, key: setAside(data, now: now)),
                isSafeToStart: false
            )
        }
        var loaded = Loaded(profiles: ready(profiles, hardware))
        if profiles.selected != saved.selected {
            loaded.notice = .unselected(lost: saved.lost, key: setAside(data, now: now))
            loaded.isSafeToStart = false
        } else if saved.lost > 0 {
            loaded.notice = .damaged(lost: saved.lost, key: setAside(data, now: now))
        }
        return loaded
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
    /// Nil if it couldn't be read.
    let selected: UUID?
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
        selected = try? container.decode(UUID.self, forKey: .selected)
    }

    private struct Readable<Value: Decodable>: Decodable {
        let value: Value?

        init(from decoder: Decoder) throws {
            value = try? Value(from: decoder)
        }
    }
}
