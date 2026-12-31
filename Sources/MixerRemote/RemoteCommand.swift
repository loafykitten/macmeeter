import Foundation

/// Something a remote asks the Mac to do. Switches say what they should become, never "toggle", so one that arrives
/// late or twice does no harm. See `RemotePlace` for what keeps it from landing somewhere else.
public enum RemoteCommand: Codable, Equatable, Sendable {
    // The mix
    case setMixing(Bool)
    case setLevel(RemoteLevel, Int)
    case startSend(source: String, output: String)
    case stopSend(source: String, output: String)
    case setSourceMuted(String, Bool)
    case setOutputMuted(String, Bool)

    // Profiles
    case selectProfile(UUID)
    case createProfile(name: String)
    case duplicateProfile(name: String)
    case renameProfile(name: String)
    case deleteProfile(UUID)

    // Sources
    case addDesktop
    case addApp(bundleID: String)
    case addInput(device: String)
    /// In these, nil leaves something as it is by now.
    /// `heardIn` is where the user saw it go. Other channels must not come out anywhere else.
    case editInput(source: String, name: String?, symbol: String?, channels: RemoteChannelChoice?,
                   heardIn: Set<String> = [])
    case removeSource(String)
    /// Only for those that say `canReconnect`. They can play at their own volume until the Mac hears them again.
    case reconnect(source: String)

    /// Outputs
    case addPhysicalOutput(device: String)
    /// `shared` is another profile's microphone to use, or nil for a new one.
    case addVirtualOutput(name: String, shared: String?, excluded: Set<String>)
    case editPhysicalOutput(String, name: String?, symbol: String?)
    /// Only the exclusions that change, so one made on the Mac meanwhile stays.
    case editVirtualOutput(String, name: String?, exclude: Set<String>, include: Set<String>)
    /// `hearing` are the inputs the user saw come out of it. The new device must not play any others.
    case setDevice(output: String, device: String, hearing: Set<String> = [])
    case removeOutput(String)

    /// Press one of a notice's buttons.
    case answer(notice: String, action: String)
}

/// Which level a slider changes.
public enum RemoteLevel: Codable, Hashable, Sendable {
    case send(source: String, output: String)
    case output(String)
}

/// Channels picked for an input, and what they were called at the time. If the device has changed them since, the Mac
/// refuses, because the same numbers could now be another microphone.
public struct RemoteChannelChoice: Codable, Hashable, Sendable {
    /// One channel, or the left and right of a pair. Counted from 0.
    public var channels: [Int]
    public var names: [String]

    public init(channels: [Int], names: [String]) {
        self.channels = channels
        self.names = names
    }
}

extension RemoteCommand {
    /// Whether a remote can work out by itself what this will do.
    var showsAtOnce: Bool {
        switch self {
        case .setMixing, .setLevel, .startSend, .stopSend, .setSourceMuted, .setOutputMuted: true
        default: false
        }
    }
}

public extension RemoteMix {
    func source(_ id: String) -> RemoteSource? {
        sources.first { $0.id == id }
    }

    func output(_ id: String) -> RemoteOutput? {
        outputs.first { $0.id == id }
    }

    func level(_ key: RemoteLevel) -> Int? {
        switch key {
        case let .send(source, output): self.source(source)?.send(to: output).level
        case let .output(output): self.output(output)?.level
        }
    }

    /// Whether this would let an input be heard on a speaker, which can feed back. Ask first.
    func needsConfirmation(source: String, output: String) -> Bool {
        self.source(source)?.kind == .input && self.output(output)?.isVirtual == false
    }

    /// Show what a command will do before the Mac has answered. Anything only the Mac can work out changes nothing
    /// here.
    mutating func apply(_ command: RemoteCommand) {
        switch command {
        case let .setMixing(isMixing): self.isMixing = isMixing
        case let .setLevel(.send(source, output), level):
            change(source) { $0.sends[output, default: RemoteSend()].level = level.clampedToPercent }
        case let .setLevel(.output(output), level): change(output: output) { $0.level = level.clampedToPercent }
        case let .startSend(source, output):
            guard let found = self.output(output), found.isConnected, !found.excluded.contains(source) else { return }
            change(source) { $0.sends[output, default: RemoteSend()].isOn = true }
        case let .stopSend(source, output): change(source) { $0.sends[output]?.isOn = false }
        case let .setSourceMuted(source, isMuted): change(source) { $0.isMuted = isMuted }
        case let .setOutputMuted(output, isMuted): change(output: output) { $0.isMuted = isMuted }
        default: break
        }
    }

    private mutating func change(_ source: String, _ edit: (inout RemoteSource) -> Void) {
        guard let index = sources.firstIndex(where: { $0.id == source }) else { return }
        edit(&sources[index])
    }

    private mutating func change(output: String, _ edit: (inout RemoteOutput) -> Void) {
        guard let index = outputs.firstIndex(where: { $0.id == output }) else { return }
        edit(&outputs[index])
    }
}

private extension Int {
    var clampedToPercent: Int {
        Swift.min(100, Swift.max(0, self))
    }
}
