import Foundation

/// The mixer as a remote shows it: everything on screen, as plain values. The Mac sends a new one after every change.
/// Sound never leaves the Mac.
public struct RemoteMix: Codable, Equatable, Sendable {
    public var isMixing: Bool
    public var profiles: [RemoteProfile]
    /// The one in use. Commands name it, so an answer to a question can't land in another profile.
    public var profile: UUID
    /// Apps in the order they were added, then Desktop audio, then inputs.
    public var sources: [RemoteSource]
    /// Physical outputs, then virtual ones.
    public var outputs: [RemoteOutput]
    /// The most important first.
    public var notices: [RemoteNotice]
    /// Whether what is playing goes through the mixer.
    public var footnote: String

    public init(isMixing: Bool, profiles: [RemoteProfile], profile: UUID, sources: [RemoteSource],
                outputs: [RemoteOutput], notices: [RemoteNotice] = [], footnote: String = "") {
        self.isMixing = isMixing
        self.profiles = profiles
        self.profile = profile
        self.sources = sources
        self.outputs = outputs
        self.notices = notices
        self.footnote = footnote
    }

    /// What an output carries, in words.
    public func summary(of output: RemoteOutput) -> String {
        guard output.isConnected else { return output.status ?? "Not connected" }
        if output.isMuted { return "Muted" }
        let names = sources.filter { source in
            let send = source.send(to: output.id)
            return send.isOn && send.level > 0 && !source.isMuted && source.isAvailable && output.level > 0
                && !output.excluded.contains(source.id)
        }.map(\.name)
        return names.isEmpty ? "Silence" : names.joined(separator: " + ")
    }
}

public struct RemoteProfile: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String

    public init(id: UUID, name: String) {
        self.id = id
        self.name = name
    }
}

/// An app, Desktop audio or an input: one row of the mixer.
public extension RemoteMix {
    /// The outputs a source comes out of, or would if it and they were connected.
    func outputs(hearing source: RemoteSource) -> Set<String> {
        guard !source.isMuted else { return [] }
        return Set(outputs.filter { output in
            let send = source.send(to: output.id)
            return send.isOn && send.level > 0 && output.level > 0 && !output.isMuted
                && !output.excluded.contains(source.id)
        }.map(\.id))
    }
}

public extension RemoteMix {
    /// Everything whose mute decides what an output carries.
    func mutes(for output: RemoteOutput) -> Set<String> {
        Set([output.id] + sources.filter { $0.send(to: output.id).isOn }.map(\.id))
    }

    /// The inputs that come out of an output.
    func inputs(heardIn output: String) -> Set<String> {
        Set(sources.filter { $0.kind == .input && outputs(hearing: $0).contains(output) }.map(\.id))
    }
}

public struct RemoteSource: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: Codable, Equatable, Sendable {
        case app(bundleID: String)
        /// Every app without a row of its own.
        case desktop
        case input
    }

    public let id: String
    public var kind: Kind
    public var name: String
    /// The device behind a renamed input, or what Desktop audio is.
    public var detail: String?
    /// An SF Symbol. The Mac sends the icons of real apps separately.
    public var symbol: String
    /// Which of its device's channels an input is. Nil for others, or until the user has picked some.
    public var channels: RemoteChannelChoice?
    public var isMuted: Bool
    /// Why it can't be heard, such as "Not running", or why there is no level to show, such as "Waiting for sound".
    public var status: String?
    /// False while it can't be heard. Its settings can still be changed.
    public var isAvailable: Bool
    /// Whether starting over with it could help.
    public var canReconnect: Bool
    /// By output. One that is missing has never been set.
    public var sends: [String: RemoteSend]

    public init(id: String, kind: Kind, name: String, detail: String? = nil, symbol: String,
                channels: RemoteChannelChoice? = nil, isMuted: Bool = false,
                status: String? = nil, isAvailable: Bool = true,
                canReconnect: Bool = false, sends: [String: RemoteSend] = [:]) {
        self.id = id
        self.kind = kind
        self.name = name
        self.detail = detail
        self.symbol = symbol
        self.channels = channels
        self.isMuted = isMuted
        self.status = status
        self.isAvailable = isAvailable
        self.canReconnect = canReconnect
        self.sends = sends
    }

    public func send(to output: String) -> RemoteSend {
        sends[output] ?? RemoteSend()
    }
}

/// One crossing of a source and an output.
public struct RemoteSend: Codable, Equatable, Sendable {
    public var isOn: Bool
    /// From 0 to 100. Remembered while it is off.
    public var level: Int

    public init(isOn: Bool = false, level: Int = 75) {
        self.isOn = isOn
        self.level = level
    }
}

/// A physical output or a virtual microphone: one column of the mixer.
public struct RemoteOutput: Codable, Equatable, Identifiable, Sendable {
    /// Which of the mixer's colours it has.
    public enum Tint: String, Codable, Sendable {
        case teal, indigo, blue, amber, pink
    }

    public let id: String
    /// Which device a physical output is. See `RemotePlace`.
    public var device: String?
    public var name: String
    /// The device behind a renamed output.
    public var detail: String?
    public var symbol: String
    public var tint: Tint
    public var isVirtual: Bool
    public var level: Int
    public var isMuted: Bool
    /// False while it can't play: unplugged, or without its driver.
    public var isConnected: Bool
    public var status: String?
    /// Sources that never reach this output, whatever their sends say.
    public var excluded: Set<String>

    public init(id: String, device: String? = nil, name: String, detail: String? = nil, symbol: String, tint: Tint,
                isVirtual: Bool = false,
                level: Int, isMuted: Bool = false, isConnected: Bool = true, status: String? = nil,
                excluded: Set<String> = []) {
        self.id = id
        self.device = device
        self.name = name
        self.detail = detail
        self.symbol = symbol
        self.tint = tint
        self.isVirtual = isVirtual
        self.level = level
        self.isMuted = isMuted
        self.isConnected = isConnected
        self.status = status
        self.excluded = excluded
    }
}

/// Something the user should know about, with what they can do about it from here.
public struct RemoteNotice: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var text: String
    public var isWarning: Bool
    /// What its buttons say.
    public var actions: [String]

    public init(id: String, text: String, isWarning: Bool = true, actions: [String] = []) {
        self.id = id
        self.text = text
        self.isWarning = isWarning
        self.actions = actions
    }
}
