import Foundation
import MixerEngine

// Everything a strip draws, as plain values. Strips compare these to skip redraws, so anything a strip
// shows must be included here. Actions go through `LiveMix`, never through these snapshots.

/// Lets a view that skips redraws still read and change the current mix. A `Binding` property would
/// make it redraw on every edit.
struct LiveMix {
    let get: () -> Mix
    let update: ((inout Mix) -> Void) -> Void
    let observeSendLevel: ((Source, Bus) -> Int)?
    let observeOutputLevel: ((Bus) -> Int)?

    init(
        get: @escaping () -> Mix,
        update: @escaping ((inout Mix) -> Void) -> Void,
        observeSendLevel: ((Source, Bus) -> Int)? = nil,
        observeOutputLevel: ((Bus) -> Int)? = nil
    ) {
        self.get = get
        self.update = update
        self.observeSendLevel = observeSendLevel
        self.observeOutputLevel = observeOutputLevel
    }
}

struct SourceState: Equatable {
    /// Why an app that can be mixed has no level to show.
    enum Note {
        case waiting, quiet

        var label: String {
            switch self {
            case .waiting: "Waiting for sound"
            case .quiet: "Quiet"
            }
        }

        var help: String {
            switch self {
            case .waiting: "It plays as usual until MacMeeter hears it for the first time."
            case .quiet: "It is open for sound, but silent. If it should be playing, right-click and choose Reconnect."
            }
        }
    }

    let source: Source
    let name: String
    let subtitle: String?
    let deviceName: String
    let inputIcon: DeviceIcon?
    let muted: Bool
    let unavailableReason: String?
    let stopped: Bool
    let note: Note?
    let replacement: Device?
    let animate: Bool

    init(source: Source, mix: Mix, animate: Bool) {
        let channel = mix.channels[source]
        self.source = source
        name = mix.name(source)
        subtitle = channel?.subtitle
        deviceName = channel?.device?.name ?? name
        inputIcon = channel?.icon
        muted = channel?.muted == true
        unavailableReason = mix.unavailableReason(source)
        stopped = mix.session.stopped.contains(source)
        note = mix.session.waiting.contains(source) ? .waiting : mix.session.quiet.contains(source) ? .quiet : nil
        replacement = mix.possibleReplacement(for: source)
        self.animate = animate
    }
}

struct SendState: Equatable {
    let source: Source
    let bus: Bus
    let compact: Bool
    let route: Send
    let muted: Bool
    let unavailable: Bool
    let protected: Bool
    let connected: Bool
    let sourceName: String
    let busName: String

    init(source: SourceState, bus: Bus, mix: Mix, compact: Bool) {
        let output = mix.busMix(bus)
        self.source = source.source
        self.bus = bus
        self.compact = compact
        route = mix.send(source.source, bus)
        muted = source.muted || output.muted
        unavailable = source.unavailableReason != nil
        protected = mix.isProtected(source.source, bus)
        connected = mix.connected(bus)
        sourceName = source.name
        busName = output.name
    }
}

struct OutputDeviceOption: Identifiable, Equatable {
    let device: Device
    let canAssign: Bool

    var id: String {
        device.id
    }
}

struct MeterSend: Equatable {
    let source: Source
    let gain: Double
}

struct OutputState: Equatable {
    let bus: Bus
    let output: BusMix
    let connected: Bool
    let isMissingOutput: Bool
    let problem: String?
    let driver: DriverState
    /// Whether removing this output takes its microphone away from other apps.
    let isLastUse: Bool
    let simulated: Bool
    let animate: Bool
    let compact: Bool
    /// Only the demo draws from these. Listing them otherwise would redraw the output on every send change.
    let meterSends: [MeterSend]
    let deviceOptions: [OutputDeviceOption]
    let canRemovePhysical: Bool

    init(bus: Bus, mix: Mix, animate: Bool, compact: Bool, isLastUse: Bool = false, simulated: Bool = true) {
        let output = mix.busMix(bus)
        let connected = mix.connected(bus)
        self.bus = bus
        self.output = output
        self.connected = connected
        isMissingOutput = output.device != nil && output.device?.id == mix.session.missingOutput?.id
        problem = mix.session.outputProblems[bus]
        driver = bus.isVirtual ? mix.session.driver : .ready
        self.isLastUse = isLastUse
        self.simulated = simulated
        self.animate = animate
        self.compact = compact
        meterSends = simulated && connected && !output.muted
            ? mix.sources.compactMap { source in
                let gain = mix.gain(source, bus)
                return gain > 0 ? MeterSend(source: source, gain: gain) : nil
            }
            : []
        deviceOptions = bus.isVirtual ? [] : mix.hardware.outputs.map {
            OutputDeviceOption(device: $0, canAssign: mix.canAssign($0, to: bus))
        }
        canRemovePhysical = mix.physicalBuses.count > 1
    }
}

extension Mix {
    enum LevelEdit {
        case unchanged
        case send(Source, Bus, Int)
        case output(Bus, Int)
    }

    /// If `other` differs only in a single active send level or output level without changing any virtual summary,
    /// returns that edit. Returns `.unchanged` if identical, or `nil` if anything else changed.
    func singleLevelEdit(to other: Self) -> LevelEdit? {
        guard hasSameLayout(as: other) else { return nil }
        if channels == other.channels {
            return singleOutputLevelEdit(to: other)
        }
        guard outputs == other.outputs else { return nil }
        return singleSendLevelEdit(to: other)
    }

    private func singleOutputLevelEdit(to other: Self) -> LevelEdit? {
        if outputs == other.outputs { return .unchanged }
        guard outputs.count == other.outputs.count else { return nil }
        var found: LevelEdit?
        for (bus, oldOutput) in outputs {
            guard let newOutput = other.outputs[bus] else { return nil }
            if oldOutput == newOutput { continue }
            guard found == nil, Self.differsOnlyInLevel(oldOutput, newOutput, bus: bus) else { return nil }
            found = .output(bus, newOutput.level)
        }
        return found ?? .unchanged
    }

    private func singleSendLevelEdit(to other: Self) -> LevelEdit? {
        guard channels.count == other.channels.count else { return nil }
        var found: LevelEdit?
        for (source, oldChannel) in channels {
            guard let newChannel = other.channels[source] else { return nil }
            if oldChannel == newChannel { continue }
            guard found == nil,
                  let edit = Self.singleSendEdit(source: source, from: oldChannel, to: newChannel) else { return nil }
            found = edit
        }
        return found ?? .unchanged
    }

    private static func differsOnlyInLevel(_ old: BusMix, _ new: BusMix, bus: Bus) -> Bool {
        guard old.name == new.name, old.exclusions == new.exclusions, old.device == new.device,
              old.icon == new.icon, old.muted == new.muted else { return false }
        return !bus.isVirtual || (old.level == 0) == (new.level == 0)
    }

    private static func singleSendEdit(source: Source, from old: Channel, to new: Channel) -> LevelEdit? {
        guard old.name == new.name, old.icon == new.icon, old.device == new.device,
              old.muted == new.muted, old.inputChannels == new.inputChannels,
              old.everyCopy == new.everyCopy else { return nil }
        var found: LevelEdit?
        for (bus, newSend) in new.sends {
            let oldSend = old.sends[bus] ?? Send()
            if oldSend == newSend { continue }
            guard found == nil, oldSend.enabled, newSend.enabled else { return nil }
            if bus.isVirtual, (oldSend.level == 0) != (newSend.level == 0) { return nil }
            found = .send(source, bus, newSend.level)
        }
        guard old.sends.allSatisfy({ new.sends[$0.key] != nil || $0.value == Send() }) else { return nil }
        return found
    }
}
