import Foundation

/// What a command was meant for: a profile, the device that is each of its outputs, and what each of its inputs hears.
///
/// A remote is always a little behind, and a question can stay on its screen for minutes. Meanwhile someone may switch
/// profiles on the Mac, put speakers where the headphones were, or change an input to another of its interface's
/// microphones. An unmute, a drag or an answer meant for the one must not be heard on the other, so every command says
/// what the user was looking at, and the Mac refuses it anywhere else. The Mac's own drags and questions follow the
/// same rule, now that someone else can change things meanwhile.
public struct RemotePlace: Codable, Hashable, Sendable {
    public let profile: UUID
    /// By output. Empty for one without a device, and for virtual ones.
    private let devices: [String: String]
    /// By source. Those without channels to use are left out, because nothing hears them.
    private let inputs: [String: RemoteChannelChoice]

    public init(profile: UUID, devices: [String: String?], inputs: [String: RemoteChannelChoice?]) {
        self.profile = profile
        self.devices = devices.mapValues { $0 ?? "" }
        self.inputs = inputs.compactMapValues(\.self)
    }

    /// Whether a command meant for this place may be done in another.
    public func allows(_ command: RemoteCommand, in other: Self) -> Bool {
        self == other || command.namesItsProfile || command.onlySilences && profile == other.profile
    }
}

public extension RemoteMix {
    var place: RemotePlace {
        RemotePlace(profile: profile, devices: Dictionary(uniqueKeysWithValues: outputs.map { ($0.id, $0.device) }),
                    inputs: Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0.channels) }))
    }
}

extension RemoteCommand {
    fileprivate var namesItsProfile: Bool {
        switch self {
        case .selectProfile, .deleteProfile: true
        default: false
        }
    }

    /// What it mutes or unmutes, if it does.
    var mute: (id: String, isMuted: Bool)? {
        switch self {
        case let .setSourceMuted(id, isMuted), let .setOutputMuted(id, isMuted): (id, isMuted)
        default: nil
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
