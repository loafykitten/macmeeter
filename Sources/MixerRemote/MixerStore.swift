import Foundation
import Observation

/// What a remote's screens show and change. It draws a change at once, then settles on whatever the Mac says.
///
/// Levels change many times a second while a finger is on a slider, so each has an object of its own. `mix` changes
/// only when something else does, and only then do whole screens redraw.
@MainActor
@Observable
public final class MixerStore {
    /// One slider's level.
    @MainActor
    @Observable
    public final class Level {
        public fileprivate(set) var value: Int

        fileprivate init(_ value: Int) {
            self.value = value
        }
    }

    /// Nil until the Mac has sent it. Don't show levels from this: ask `level(_:)`.
    public private(set) var mix: RemoteMix?
    public private(set) var options = RemoteOptions()
    /// App icons as PNG, by bundle identifier. An app without one is here with no data.
    public private(set) var icons: [String: Data] = [:]
    /// Why the Mac didn't do what was asked, until the user has seen it.
    public var refusal: String?

    /// Sends a message to the Mac. Without it this is a demo, and what the user asks for just happens.
    @ObservationIgnored public var send: ((RemoteMessage) -> Void)?
    /// Called for every frame of levels that belongs to this mix.
    @ObservationIgnored public var onMeters: ((MeterFrame) -> Void)?

    /// What the Mac last said, without anything it hasn't answered yet.
    @ObservationIgnored private var confirmed: RemoteMix?
    @ObservationIgnored private var pending: [(number: Int, command: RemoteCommand)] = []
    /// `confirmed` with everything pending done to it, levels included.
    @ObservationIgnored private var shown: RemoteMix?
    @ObservationIgnored private var levels: [RemoteLevel: Level] = [:]
    @ObservationIgnored private var lastNumber = 0
    @ObservationIgnored private var askedForIcons: Set<String> = []

    /// Starts empty, or with a mix that nothing is connected to.
    public init(demo: RemoteMix? = nil) {
        confirmed = demo
        show(demo)
    }

    // MARK: Showing

    public func level(_ key: RemoteLevel) -> Level {
        if let level = levels[key] { return level }
        let level = Level(shown?.level(key) ?? 0)
        levels[key] = level
        return level
    }

    /// The whole mix as it is right now, levels included. Reading it doesn't make a view follow it.
    public var latest: RemoteMix? {
        shown
    }

    private func show(_ new: RemoteMix?) {
        shown = new
        for (key, level) in levels {
            // One that has gone keeps its last level while its slider leaves the screen.
            if let value = new?.level(key), value != level.value { level.value = value }
        }
        let outline = new?.withoutLevels
        if outline != mix { mix = outline }
    }

    // MARK: Changing

    public func perform(_ command: RemoteCommand) {
        guard let profile = shown?.profile else { return }
        guard let send else {
            confirmed?.apply(command)
            show(confirmed)
            return
        }
        lastNumber += 1
        // Only the last level of a drag still matters.
        if case let .setLevel(key, _) = command {
            pending.removeAll { if case .setLevel(key, _) = $0.command { true } else { false } }
        }
        pending.append((lastNumber, command))
        var new = shown
        new?.apply(command)
        show(new)
        send(.command(command, profile: profile, number: lastNumber))
    }

    /// Forget what the Mac hasn't answered. Doing it later, when the user has moved on, would be a surprise.
    public func disconnected() {
        pending = []
        askedForIcons = []
        show(confirmed)
    }

    // MARK: Hearing from the Mac

    public func receive(_ message: MacMessage) {
        switch message {
        case .welcome: break
        case let .mix(mix, acknowledged):
            confirmed = mix
            settle(acknowledged)
        case let .levels(changes, acknowledged):
            for change in changes {
                confirmed?.apply(.setLevel(change.key, change.level))
            }
            settle(acknowledged)
        case let .options(new): if new != options { options = new }
        case let .icon(bundleID, data): icons[bundleID] = data ?? Data()
        case let .refused(reason): refusal = reason
        }
    }

    public func receive(_ meters: MeterFrame) {
        // The order is only known for the mix on screen.
        guard let mix, meters.layout == mix.meterLayout else { return }
        onMeters?(meters)
    }

    private func settle(_ acknowledged: Int) {
        pending.removeAll { $0.number <= acknowledged }
        var new = confirmed
        for (_, command) in pending {
            new?.apply(command)
        }
        show(new)
    }

    /// Ask for an app's icon, once per connection.
    public func wantIcon(_ bundleID: String) {
        guard let send, icons[bundleID] == nil, askedForIcons.insert(bundleID).inserted else { return }
        send(.icon(bundleID: bundleID))
    }
}

extension RemoteMix {
    /// Every level as either 0 or 1, because whether something is at 0% shows in more places than its slider.
    var withoutLevels: Self {
        var mix = self
        for index in mix.sources.indices {
            mix.sources[index].sends = mix.sources[index].sends.mapValues {
                RemoteSend(isOn: $0.isOn, level: min($0.level, 1))
            }
        }
        for index in mix.outputs.indices {
            mix.outputs[index].level = min(mix.outputs[index].level, 1)
        }
        return mix
    }
}
