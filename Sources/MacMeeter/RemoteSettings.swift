import Foundation
import MixerRemote

/// Who may control this mixer, and whether anyone may.
///
/// Keys are kept with the app's other settings, in a file only this user can read. The keychain would ask for a
/// password after every update, because the app isn't signed by a paid account.
struct RemoteSettings {
    private static let onKey = "remoteControl"
    private static let idKey = "remoteControlID"
    private static let devicesKey = "remoteControlDevices"

    private let defaults: UserDefaults
    /// How devices find this Mac again, whatever it is called.
    let id: UUID
    var isOn: Bool {
        didSet { defaults.set(isOn, forKey: Self.onKey) }
    }

    private(set) var devices: [PairedDevice] {
        didSet { if let data = try? JSONEncoder().encode(devices) { defaults.set(data, forKey: Self.devicesKey) } }
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        isOn = defaults.bool(forKey: Self.onKey)
        devices = defaults.data(forKey: Self.devicesKey)
            .flatMap { try? JSONDecoder().decode([PairedDevice].self, from: $0) } ?? []
        id = defaults.string(forKey: Self.idKey).flatMap(UUID.init) ?? UUID()
        defaults.set(id.uuidString, forKey: Self.idKey)
    }

    /// Returns what the device is called from now on. An iPhone only says that it is one, so a second needs telling
    /// apart.
    mutating func add(_ new: PairedDevice) -> String {
        let taken = devices.map(\.name.name)
        let name = ([new.name.name] + (2 ... 99).lazy.map { "\(new.name.name.prefix(PairedName.limit - 3)) \($0)" })
            .first { !taken.contains($0) } ?? new.name.name
        devices.append(PairedDevice(name: PairedName(id: new.id, name: name), key: new.key))
        return name
    }

    mutating func remove(_ device: PairedDevice) {
        devices.removeAll { $0.id == device.id }
    }
}
