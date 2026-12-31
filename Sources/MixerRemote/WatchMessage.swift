import Foundation

// watchOS keeps apps like this one off the network, so a watch talks to its iPhone, which passes everything on. The
// watch asks, several times a second while its screen is on, and the phone answers with whatever is new.

/// From the watch to its iPhone.
public struct WatchRequest: Codable, Equatable, Sendable {
    /// For the Mac, in order.
    public var messages: [RemoteMessage]
    /// Whether the watch has nothing yet, or may have missed an answer.
    public var needsAll: Bool
    /// Whether the mixer is leaving the watch's screen. If it can't say so, the phone notices by itself.
    public var isLast: Bool

    public init(messages: [RemoteMessage] = [], needsAll: Bool = false, isLast: Bool = false) {
        self.messages = messages
        self.needsAll = needsAll
        self.isLast = isLast
    }
}

/// The iPhone's answer: whatever has changed since the last one.
public struct WatchUpdate: Codable, Equatable, Sendable {
    public enum Status: Codable, Equatable, Sendable {
        case connecting(mac: String)
        case connected(mac: String)
        /// Something only the phone can put right.
        case needsPhone
    }

    public var status: Status
    public var messages: [MacMessage]
    private var levels: [UInt8]?
    private var layout: UInt32?

    public init(status: Status, messages: [MacMessage] = [], meters: MeterFrame? = nil) {
        self.status = status
        self.messages = messages
        levels = meters?.levels
        layout = meters?.layout
    }

    public var meters: MeterFrame? {
        guard let levels, let layout else { return nil }
        return MeterFrame(layout: layout, levels: levels)
    }
}

/// Small enough for Bluetooth.
public enum WatchCoder {
    public static func encode(_ value: some Encodable) -> Data? {
        guard let json = try? JSONEncoder().encode(value) else { return nil }
        return try? (json as NSData).compressed(using: .zlib) as Data
    }

    public static func decode<Value: Decodable>(_: Value.Type, from data: Data) -> Value? {
        guard let json = try? (data as NSData).decompressed(using: .zlib) as Data else { return nil }
        return try? JSONDecoder().decode(Value.self, from: json)
    }
}

/// What the watch has yet to hear about a mix.
public struct WatchFeed {
    /// What it knows, if everything sent so far arrived.
    private var known: RemoteMix?
    /// Its last command, and the last one it knows was passed on.
    private var acknowledged = 0
    private var told = 0

    public init() {}

    /// Start over, because something may not have arrived.
    public mutating func reset() {
        known = nil
    }

    public mutating func acknowledge(_ number: Int) {
        acknowledged = number
    }

    /// The message that brings the watch up to date, or nil if it is.
    public mutating func next(_ mix: RemoteMix?) -> MacMessage? {
        guard var mix else { return nil }
        // Answering these takes a bigger screen.
        mix.notices = []
        mix.footnote = ""
        defer {
            known = mix
            told = acknowledged
        }
        guard let known, known.withoutLevels == mix.withoutLevels else {
            return .mix(mix, acknowledged: acknowledged)
        }
        let changes = known.levelChanges(to: mix)
        return changes.isEmpty && told == acknowledged ? nil : .levels(changes, acknowledged: acknowledged)
    }
}

private extension RemoteMix {
    /// Which levels differ in another mix with the same sources, outputs and sends.
    func levelChanges(to new: Self) -> [RemoteLevelChange] {
        var changes: [RemoteLevelChange] = []
        for (old, new) in zip(outputs, new.outputs) where old.level != new.level {
            changes.append(.init(key: .output(new.id), level: new.level))
        }
        for (old, new) in zip(sources, new.sources) where old.sends != new.sends {
            for (output, send) in new.sends where old.sends[output]?.level != send.level {
                changes.append(.init(key: .send(source: new.id, output: output), level: send.level))
            }
        }
        return changes
    }
}
