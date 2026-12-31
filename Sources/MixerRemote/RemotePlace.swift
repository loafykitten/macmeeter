import Foundation

/// What a command was meant for: a profile, and the device that is each of its outputs.
///
/// A remote is always a little behind, and a question can stay on its screen for minutes. Meanwhile someone may switch
/// profiles on the Mac, or put speakers where the headphones were. An unmute, a drag or an answer meant for the one
/// must not be heard on the other, so every command says what the user was looking at, and the Mac refuses it anywhere
/// else.
public struct RemotePlace: Codable, Hashable, Sendable {
    public let profile: UUID
    /// By output. Empty for one without a device, and for virtual ones.
    private let devices: [String: String]

    public init(profile: UUID, devices: [String: String?]) {
        self.profile = profile
        self.devices = devices.mapValues { $0 ?? "" }
    }

    /// Whether a command meant for this place may be done in another.
    public func allows(_ command: RemoteCommand, in other: Self) -> Bool {
        self == other || command.namesItsProfile || command.onlySilences && profile == other.profile
    }
}

public extension RemoteMix {
    var place: RemotePlace {
        RemotePlace(profile: profile, devices: Dictionary(uniqueKeysWithValues: outputs.map { ($0.id, $0.device) }))
    }
}

private extension RemoteCommand {
    var namesItsProfile: Bool {
        switch self {
        case .selectProfile, .deleteProfile: true
        default: false
        }
    }

    /// Someone who reaches for a mute should get it.
    var onlySilences: Bool {
        switch self {
        case .stopSend, .setSourceMuted(_, true), .setOutputMuted(_, true): true
        default: false
        }
    }
}
