import Foundation

/// One complete, immutable description of what should be playing where. The app compiles a new one from the
/// saved mix after every edit. It holds what the user asked for, never whether a device or app is available.
package struct RoutePlan: Equatable {
    package static let outputLimit = 3

    package enum Kind: Equatable {
        /// `everyCopy` allows for several installed copies of one app being open at once.
        case app(bundleID: String, everyCopy: Bool)
        case input(uid: String, channels: InputChannels)
    }

    package struct Source: Equatable {
        package let id: String
        package let kind: Kind

        package init(id: String, kind: Kind) {
            self.id = id
            self.kind = kind
        }
    }

    package enum Destination: Hashable {
        case device(uid: String)
        case endpoint(id: String)
    }

    package struct Send: Equatable {
        package let source: String
        package let gain: Float

        package init(source: String, gain: Float) {
            self.source = source
            self.gain = gain
        }
    }

    package struct Output: Equatable {
        package let id: String
        package let destination: Destination
        package let gain: Float
        /// Sources this output must never carry, whatever its sends say.
        package let excluded: Set<String>
        package let sends: [Send]

        package init(id: String, destination: Destination, gain: Float, excluded: Set<String> = [], sends: [Send]) {
            self.id = id
            self.destination = destination
            self.gain = gain
            self.excluded = excluded
            self.sends = sends
        }

        /// How loud a source should be on this output, from its send and the output's own level.
        func gain(of source: String) -> Float {
            guard !excluded.contains(source), let send = sends.first(where: { $0.source == source }) else { return 0 }
            return send.gain * gain
        }
    }

    package let sources: [Source]
    package let outputs: [Output]

    package init(sources: [Source] = [], outputs: [Output] = []) {
        self.sources = sources
        self.outputs = outputs
    }

    /// Whether only levels differ, so nothing needs opening, closing or reconnecting.
    package func hasSameRoutes(as other: RoutePlan) -> Bool {
        sources == other.sources && outputs.elementsEqual(other.outputs) { new, old in
            new.id == old.id && new.destination == old.destination && new.excluded == old.excluded &&
                new.sends.elementsEqual(old.sends) { $0.source == $1.source }
        }
    }

    /// Why this plan can't be used, or nil. A bad plan is refused whole, so the last good mix keeps playing.
    package var problem: String? {
        let ids = sources.map(\.id)
        if Set(ids).count != ids.count { return "The same source is listed twice." }
        if Set(outputs.map(\.id)).count != outputs.count || Set(outputs.map(\.destination)).count != outputs.count {
            return "Two outputs share one device."
        }
        let physical = outputs.filter { if case .device = $0.destination { true } else { false } }
        if physical.count > Self.outputLimit { return "A profile can use up to three physical outputs." }
        for output in outputs {
            if output.sends.contains(where: { !ids.contains($0.source) }) { return "A send has no source." }
            if output.sends.contains(where: { output.excluded.contains($0.source) }) {
                return "An excluded source has a send."
            }
            if Set(output.sends.map(\.source)).count != output.sends
                .count { return "A source has two sends to one output." }
            let gains = output.sends.map(\.gain) + [output.gain]
            if gains.contains(where: { !(0 ... 1).contains($0) }) { return "A level is out of range." }
        }
        return nil
    }
}

/// Which channels of an input device to use, counted from 0.
package enum InputChannels: Hashable, Codable {
    case mono(Int)
    case stereo(Int, Int)

    package var left: Int {
        switch self {
        case let .mono(channel), let .stereo(channel, _): channel
        }
    }

    package var right: Int {
        switch self {
        case let .mono(channel), let .stereo(_, channel): channel
        }
    }
}

/// What is actually happening, as opposed to what the plan asked for.
package struct EngineStatus: Equatable {
    package enum SourceState: Equatable {
        case running
        /// The app is open, but nothing has been captured from it yet. It still plays normally.
        case waiting
        /// The app says it is playing, but only silence arrives. macOS gives no other sign of a denied permission.
        case noSignal
        /// The app says it is playing, but has been silent for a while, even through new taps.
        case quiet
        case notRunning
        case severalCopies(Int)
        case disconnected
        case needsMicrophoneAccess
        /// No connected output uses this input, so it is not open.
        case idle
        case failed(String)
    }

    package enum OutputState: Equatable {
        case running
        /// Connected, but closed because nothing is being sent to it.
        case idle
        case disconnected
        case failed(String)
    }

    package var isMixing = false
    package var sources: [String: SourceState] = [:]
    package var outputs: [String: OutputState] = [:]
    /// Set when the last plan was refused. The mix before it is still playing.
    package var refusal: String?

    package init() {}
}
