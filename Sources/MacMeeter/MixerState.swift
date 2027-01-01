import Foundation
import MixerEngine

// Everything a strip draws, as plain values. Strips compare these to skip redraws, so anything a strip
// shows must be included here. Actions go through `LiveMix`, never through these snapshots.

/// Lets a view that skips redraws still read and change the current mix. A `Binding` property would
/// make it redraw on every edit.
struct LiveMix {
    let update: ((inout Mix) -> Void) -> Void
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
    /// Where whoever chooses the replacement knows that it will be heard.
    let listeners: Set<Mix.Listener>
    let canReconnect: Bool
    let animate: Bool

    init(source: Source, mix: Mix, animate: Bool) {
        let channel = mix.channels[source]
        self.source = source
        name = mix.name(source)
        subtitle = source == .desktop ? "Everything else" : channel?.subtitle
        deviceName = channel?.device?.name ?? name
        inputIcon = channel?.icon
        muted = channel?.muted == true
        unavailableReason = mix.unavailableReason(source)
        stopped = mix.session.stopped.contains(source)
        note = mix.session.waiting.contains(source) ? .waiting : mix.session.quiet.contains(source) ? .quiet : nil
        replacement = mix.possibleReplacement(for: source)
        listeners = replacement == nil ? [] : mix.listeners(to: source)
        canReconnect = mix.canReconnect(source)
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
    /// The inputs that whoever chooses another device knows about.
    let inputs: Set<Mix.HeardInput>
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
        inputs = bus.isVirtual ? [] : mix.inputs(heardIn: bus)
        canRemovePhysical = mix.physicalBuses.count > 1
    }
}
