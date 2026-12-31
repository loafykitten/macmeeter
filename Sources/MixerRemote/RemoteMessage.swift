import Foundation

/// Goes up when either side could no longer understand the other.
public let remoteProtocolVersion = 1

// `hello` and `welcome` say which version each side has, so those have to stay readable for every other version.

/// From the Mac to a remote.
public enum MacMessage: Codable, Equatable, Sendable {
    /// The first message on every connection. `time` is the Mac's clock, for `TimedMessage`.
    case welcome(version: Int, name: String, time: Double)
    /// Everything. `acknowledged` is the last command from this remote that the mix takes into account.
    case mix(RemoteMix, acknowledged: Int)
    /// Only levels changed since the last message.
    case levels([RemoteLevelChange], acknowledged: Int)
    case options(RemoteOptions)
    /// PNG data. Nil if the app has no icon of its own.
    case icon(bundleID: String, Data?)
    /// Why the Mac didn't do what was asked, in words for the user.
    case refused(String)
    /// The user has removed this device. The last message on the connection.
    case removed
}

public struct RemoteLevelChange: Codable, Equatable, Sendable {
    public let key: RemoteLevel
    public let level: Int

    public init(key: RemoteLevel, level: Int) {
        self.key = key
        self.level = level
    }
}

/// From a remote to the Mac.
public enum RemoteMessage: Codable, Equatable, Sendable {
    /// The first message on every connection. `device` is only for showing which ones are connected.
    case hello(version: Int, device: UUID)
    /// `place` is what the user was looking at. `number` goes up by one each time.
    case command(RemoteCommand, place: RemotePlace, number: Int)
    case showMeters(Bool)
    case icon(bundleID: String)
}

/// How a remote's messages travel once it has said hello. A busy network or Mac can hold one up for seconds, and by
/// then the remote has shown that it wasn't done.
public struct TimedMessage: Codable, Sendable {
    /// How long a remote waits for a Mac that has gone quiet, in seconds.
    public static let patience = 3.0

    public let message: RemoteMessage
    /// When the remote gives up on it, in seconds on the Mac's clock.
    public let expires: Double

    public init(_ message: RemoteMessage, expires: Double) {
        self.message = message
        self.expires = expires
    }
}

/// Peaks since the last frame, one byte each: the mix's sources, then its outputs, in order.
public struct MeterFrame: Equatable, Sendable {
    /// Which mix the order comes from. A frame for another one means nothing.
    public var layout: UInt32
    public var levels: [UInt8]

    /// What a level over full scale becomes.
    public static let clipped: UInt8 = 255
    private static let steps: UInt8 = 240
    /// The quietest level shown, in decibels below full scale.
    private static let floor = -60.0

    public init(layout: UInt32, levels: [UInt8]) {
        self.layout = layout
        self.levels = levels
    }

    /// From how much of each meter should be lit.
    public init(layout: UInt32, positions: [Double]) {
        self.init(layout: layout, levels: positions.map { UInt8((min(1, max(0, $0)) * Double(Self.steps)).rounded()) })
    }

    /// From a peak, where 1 is full scale, to a byte.
    public static func byte(for peak: Float) -> UInt8 {
        if peak > 1 { return clipped }
        guard peak > 0 else { return 0 }
        let position = 1 - 20 * log10(Double(peak)) / floor
        return UInt8((min(1, max(0, position)) * Double(steps)).rounded())
    }

    /// From a byte to how much of a meter is lit, from 0 to 1.
    public static func position(of byte: UInt8) -> Double {
        min(1, Double(byte) / Double(steps))
    }
}

public extension RemoteMix {
    /// Tells apart mixes whose meters are in a different order.
    var meterLayout: UInt32 {
        var hash: UInt32 = 2_166_136_261
        for id in sources.map(\.id) + ["|"] + outputs.map(\.id) {
            for byte in id.utf8 {
                hash = (hash ^ UInt32(byte)) &* 16_777_619
            }
            hash = (hash ^ 0) &* 16_777_619
        }
        return hash
    }
}
