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
    /// When the user asked for the first of them.
    public var date: Date

    /// How late something may still be done, in seconds. Waking the phone can take a while, and then what the user
    /// wanted may be long past.
    static let limit = 6.0

    public init(messages: [RemoteMessage] = [], needsAll: Bool = false, isLast: Bool = false, date: Date = .now) {
        self.messages = messages
        self.needsAll = needsAll
        self.isLast = isLast
        self.date = date
    }

    /// All of them or none, because each may count on the one before.
    var isLate: Bool {
        !messages.isEmpty && Date.now.timeIntervalSince(date) > Self.limit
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
    /// Whether nothing the question asked for was done: it came too late, or counted on something that was lost on its
    /// way to the Mac.
    public var wasLate: Bool
    public var messages: [MacMessage]
    private var levels: [UInt8]?
    private var layout: UInt32?

    public init(status: Status, wasLate: Bool = false, messages: [MacMessage] = [], meters: MeterFrame? = nil) {
        self.status = status
        self.wasLate = wasLate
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

/// The phone's side: passes on what the watch asks, and tells it what it has yet to hear.
@MainActor
public final class WatchDesk {
    private let store: MixerStore
    private let shrink: (Data) -> Data
    /// What the watch knows, if every answer arrived.
    private var known: RemoteMix?
    /// Its last command, and the last one it knows was passed on.
    private var acknowledged = 0
    private var told = 0
    /// The store's, at the last answer.
    private var losses: Int
    private var wantedIcons: Set<String> = []
    /// The newest levels it hasn't had.
    public var meters: MeterFrame?

    /// `shrink` makes an icon small enough for a watch.
    public init(_ store: MixerStore, shrink: @escaping (Data) -> Data = { $0 }) {
        self.store = store
        self.shrink = shrink
        losses = store.losses
    }

    public func answer(_ request: WatchRequest, status: WatchUpdate.Status) -> WatchUpdate {
        if request.needsAll {
            known = nil
            acknowledged = 0
        }
        let isLate = request.isLate || store.losses != losses
        losses = store.losses
        for message in request.messages {
            pass(message, isLate: isLate)
        }
        defer { meters = nil }
        return WatchUpdate(status: status, wasLate: isLate, messages: news(), meters: meters)
    }

    private func pass(_ message: RemoteMessage, isLate: Bool) {
        switch message {
        case let .command(command, place, number):
            // One that comes too late is dropped here, without a word on the phone. The watch shows what became of it.
            if !isLate, let current = store.latest?.place, place.allows(command, in: current) {
                store.perform(command, in: place)
            }
            acknowledged = number
        case let .icon(bundleID):
            wantedIcons.insert(bundleID)
            store.wantIcon(bundleID)
        case .hello, .showMeters: break
        }
    }

    private func news() -> [MacMessage] {
        var messages: [MacMessage] = []
        if let message = nextMix() { messages.append(message) }
        // One at a time, so a long list of them doesn't hold up the rest.
        if let bundleID = wantedIcons.first(where: { store.icons[$0] != nil }), let icon = store.icons[bundleID] {
            wantedIcons.remove(bundleID)
            messages.append(.icon(bundleID: bundleID, icon.isEmpty ? nil : shrink(icon)))
        }
        return messages
    }

    /// What brings the watch up to date, or nil if it is.
    private func nextMix() -> MacMessage? {
        guard var mix = store.latest else { return nil }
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
