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

    /// One app's icon, so an arriving icon only redraws its own row.
    @MainActor
    @Observable
    public final class Icon {
        public fileprivate(set) var data: Data?

        fileprivate init(_ data: Data?) {
            self.data = data
        }
    }

    /// A command the Mac hasn't answered.
    private struct Pending {
        let number: Int
        let place: RemotePlace
        let command: RemoteCommand
    }

    /// Nil until the Mac has sent it. Don't show levels from this: ask `level(_:)`.
    public private(set) var mix: RemoteMix?
    public private(set) var options = RemoteOptions()
    /// App icons as PNG, by bundle identifier. An app without one is here with no data.
    /// Views should read `icon(for:)` instead of observing this whole dictionary.
    @ObservationIgnored public private(set) var icons: [String: Data] = [:]
    /// Why the Mac didn't do what was asked, until the user has seen it.
    public var refusal: String?

    /// Sends a message to the Mac. Nil while there is no connection, and then nothing can be changed.
    @ObservationIgnored public var send: ((RemoteMessage) -> Void)? {
        // The last connection may have been lost before these came.
        didSet { if oldValue == nil { wantedIcons.forEach(wantIcon) } }
    }

    /// In a demo there is no Mac, and what the user asks for just happens.
    @ObservationIgnored private let isDemo: Bool
    /// Called whenever levels arrive, with whose they are.
    @ObservationIgnored public var onMeters: (([String], MeterFrame) -> Void)?

    /// The sources and outputs with a mute or unmute that the Mac hasn't answered yet. `mix` shows it already, and with
    /// a microphone that matters.
    public private(set) var unansweredMutes: Set<String> = []
    /// Goes up for a source or an output when the Mac has done the last mute or unmute the user asked for.
    public private(set) var doneMutes: [String: Int] = [:]

    /// What the Mac last said, without anything it hasn't answered yet.
    @ObservationIgnored private(set) var confirmed: RemoteMix?
    @ObservationIgnored private var pending: [Pending] = []
    /// Since when the Mac has owed an answer.
    @ObservationIgnored private(set) var waitingSince: ContinuousClock.Instant?
    /// How often the connection was lost, and what the Mac hadn't answered with it.
    @ObservationIgnored private(set) var losses = 0
    /// `confirmed` with everything pending done to it, levels included.
    @ObservationIgnored private var shown: RemoteMix?
    @ObservationIgnored private var levels: [RemoteLevel: Level] = [:]
    @ObservationIgnored private var iconBoxes: [String: Icon] = [:]
    /// The last command, and the last one the Mac has answered.
    @ObservationIgnored private(set) var lastNumber = 0
    @ObservationIgnored private(set) var acknowledged = 0
    /// Icons that a view has asked for, until they are here.
    @ObservationIgnored private var wantedIcons: Set<String> = []
    /// Those the Mac has been asked for over this connection.
    @ObservationIgnored private var askedForIcons: Set<String> = []
    /// How many sliders have a finger on them.
    @ObservationIgnored private var holds = 0

    /// Starts empty, or with a mix that nothing is connected to.
    public init(demo: RemoteMix? = nil) {
        isDemo = demo != nil
        confirmed = demo
        if isDemo { options = .demo }
        show(demo)
    }

    // MARK: Showing

    public func level(_ key: RemoteLevel) -> Level {
        if let level = levels[key] { return level }
        let level = Level(shown?.level(key) ?? 0)
        levels[key] = level
        return level
    }

    public func icon(for bundleID: String) -> Icon {
        if let icon = iconBoxes[bundleID] { return icon }
        let icon = Icon(icons[bundleID])
        iconBoxes[bundleID] = icon
        return icon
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
        let mutes = Set(pending.compactMap(\.command.mute?.id))
        if mutes != unansweredMutes { unansweredMutes = mutes }
        showOutline()
    }

    private func showOutline() {
        var outline = shown?.withoutLevels
        // Nothing may move under a finger. But what it holds may be another output by now, and then it has to let go.
        // What is heard always shows as it is, or the other hand would do the opposite of what it means to.
        if holds > 0, let now = outline, var still = mix, now.place == still.place {
            still.takeSound(from: now)
            outline = still
        }
        if outline != mix { mix = outline }
    }

    /// Keep everything where it is until `release`. Only levels and mutes still change.
    public func hold() {
        holds += 1
    }

    public func release() {
        holds -= 1
        if holds == 0 { showOutline() }
    }

    // MARK: Changing

    /// Whether anything can be changed now.
    public var isLive: Bool {
        isDemo || send != nil
    }

    /// Whether the Mac still has to answer something.
    var isWaiting: Bool {
        !pending.isEmpty
    }

    /// `place` is where the user was when they started: when a question opened, or a drag began.
    public func perform(_ command: RemoteCommand, in place: RemotePlace) {
        guard let shown, place.allows(command, in: shown.place) else {
            if case .setLevel = command { return }
            refusal = "The mixer has just changed on your Mac. Look again before you change it."
            return
        }
        if isDemo { return performInDemo(command) }
        guard let send else { return }
        lastNumber += 1
        if waitingSince == nil { waitingSince = .now }
        // Only the last level of a drag still matters.
        if case let .setLevel(key, _) = command {
            pending.removeAll { if case .setLevel(key, _) = $0.command { true } else { false } }
        }
        pending.append(Pending(number: lastNumber, place: place, command: command))
        var new = shown
        new.apply(command)
        show(new)
        send(.command(command, place: place, number: lastNumber))
    }

    private func performInDemo(_ command: RemoteCommand) {
        guard command.showsAtOnce else {
            refusal = "This is a demo. Connect to a Mac to change more than levels, sends and mutes."
            return
        }
        confirmed?.apply(command)
        if let mute = command.mute { doneMutes[mute.id, default: 0] += 1 }
        show(confirmed)
    }

    /// Forget what the Mac hasn't answered. Doing it later, when the user has moved on, would be a surprise.
    public func disconnected() {
        losses += 1
        pending = []
        waitingSince = nil
        askedForIcons = []
        show(confirmed)
    }

    // MARK: Hearing from the Mac

    public func receive(_ message: MacMessage) {
        switch message {
        case .welcome, .removed: break
        case let .mix(mix, acknowledged):
            confirmed = mix
            settle(acknowledged)
        case let .levels(changes, acknowledged):
            for change in changes {
                confirmed?.apply(.setLevel(change.key, change.level))
            }
            settle(acknowledged)
        case let .options(new): if new != options { options = new }
        case let .icon(bundleID, data):
            let payload = data ?? Data()
            icons[bundleID] = payload
            iconBoxes[bundleID]?.data = payload
            wantedIcons.remove(bundleID)
        case let .refused(reason): refusal = reason
        }
    }

    public func receive(_ meters: MeterFrame) {
        // A frame only says which mix its order comes from.
        guard let onMeters, let shown else { return }
        let ids = shown.sources.map(\.id) + shown.outputs.map(\.id)
        guard meters.layout == shown.meterLayout, meters.levels.count == ids.count else { return }
        onMeters(ids, meters)
    }

    private func settle(_ acknowledged: Int) {
        self.acknowledged = acknowledged
        let answered = pending.filter { $0.number <= acknowledged }
        pending.removeAll { $0.number <= acknowledged }
        if pending.isEmpty { waitingSince = nil }
        countMutes(in: answered)
        var new = confirmed
        for item in pending {
            guard let place = new?.place, item.place.allows(item.command, in: place) else { continue }
            new?.apply(item.command)
        }
        show(new)
    }

    /// Those the Mac has done, unless a newer one of the same is still on its way.
    private func countMutes(in answered: [Pending]) {
        guard let confirmed else { return }
        let last = Dictionary(answered.compactMap { item in item.command.mute.map { ($0.id, item) } }) { $1 }
        for (id, item) in last where !pending.contains(where: { $0.command.mute?.id == id }) {
            let isDone = item.place.allows(item.command, in: confirmed.place)
                && confirmed.isMuted(id) == item.command.mute?.isMuted
            if isDone { doneMutes[id, default: 0] += 1 }
        }
    }

    /// Ask for an app's icon, once per connection.
    public func wantIcon(_ bundleID: String) {
        guard icons[bundleID] == nil else { return }
        wantedIcons.insert(bundleID)
        guard let send, askedForIcons.insert(bundleID).inserted else { return }
        send(.icon(bundleID: bundleID))
    }
}

extension RemoteMix {
    func isMuted(_ id: String) -> Bool? {
        source(id)?.isMuted ?? output(id)?.isMuted
    }

    /// Its mutes and levels, for what is in both.
    mutating func takeSound(from other: Self) {
        for index in sources.indices {
            guard let now = other.source(sources[index].id) else { continue }
            sources[index].isMuted = now.isMuted
            for (output, send) in now.sends {
                sources[index].sends[output]?.level = send.level
            }
        }
        for index in outputs.indices {
            guard let now = other.output(outputs[index].id) else { continue }
            outputs[index].isMuted = now.isMuted
            outputs[index].level = now.level
        }
    }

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
