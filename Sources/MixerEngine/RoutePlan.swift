import Foundation

/// One complete, immutable description of what should be playing where. The app compiles a new one from the
/// saved mix after every edit. It holds what the user asked for, never whether a device or app is available.
package struct RoutePlan: Equatable {
    package static let outputLimit = 3

    package enum Kind: Equatable {
        /// `everyCopy` allows for several installed copies of one app being open at once.
        case app(bundleID: String, everyCopy: Bool)
        /// Every app without a source of its own, and the system's sounds. See `DesktopApps`.
        case desktop
        /// `layout` is what all of the device's channels were called when these were picked.
        case input(uid: String, channels: InputChannels, layout: [String])

        /// Whether what was captured for one can be used for the other. How many copies of an app may be open changes
        /// nothing about the ones that are.
        func isSameSource(as other: Self) -> Bool {
            if case let .app(bundleID, _) = self, case .app(bundleID, _) = other { return true }
            return self == other
        }
    }

    /// What an app's source has to be called in a plan with a desktop. The desktop's apps go by the same names, so one
    /// that is given a source of its own, or loses it, plays on without a break.
    package static func appID(_ bundleID: String) -> String {
        "app:" + bundleID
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

        /// How loud each source should be on this output, from its send and the output's own level.
        var levels: [String: Float] {
            var levels: [String: Float] = [:]
            levels.reserveCapacity(sends.count)
            for send in sends where !excluded.contains(send.source) {
                levels[send.source] = send.gain * gain
            }
            return levels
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
        var sourceIDs = Set<String>(minimumCapacity: sources.count)
        for source in sources where !sourceIDs.insert(source.id).inserted {
            return "The same source is listed twice."
        }
        if sources.count(where: { $0.kind == .desktop }) > 1 { return "Desktop audio is listed twice." }
        var outputIDs = Set<String>(minimumCapacity: outputs.count)
        var destinations = Set<Destination>(minimumCapacity: outputs.count)
        var physical = 0
        for output in outputs {
            if !outputIDs.insert(output.id).inserted || !destinations.insert(output.destination).inserted {
                return "Two outputs share one device."
            }
            if case .device = output.destination { physical += 1 }
        }
        if physical > Self.outputLimit { return "A profile can use up to three physical outputs." }
        for output in outputs {
            if let message = Self.outputProblem(output, sourceIDs: sourceIDs) { return message }
        }
        return nil
    }

    /// Fast validation when `hasSameRoutes(as:)` already matched a valid plan: only levels can differ.
    var gainsProblem: String? {
        for output in outputs {
            if !(0 ... 1).contains(output.gain) { return "A level is out of range." }
            for send in output.sends where !(0 ... 1).contains(send.gain) {
                return "A level is out of range."
            }
        }
        return nil
    }

    private static func outputProblem(_ output: Output, sourceIDs: Set<String>) -> String? {
        var seenSends = Set<String>(minimumCapacity: output.sends.count)
        var badGain = !(0 ... 1).contains(output.gain)
        for send in output.sends {
            if !sourceIDs.contains(send.source) { return "A send has no source." }
            if output.excluded.contains(send.source) { return "An excluded source has a send." }
            if !seenSends.insert(send.source).inserted { return "A source has two sends to one output." }
            if !(0 ... 1).contains(send.gain) { badGain = true }
        }
        return badGain ? "A level is out of range." : nil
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
        /// The app is in the mix, but not all of it could be captured. The rest plays normally.
        case partial(String)
        /// Nothing of it is in the mix. An app plays normally.
        case failed(String)
    }

    package enum OutputState: Equatable {
        case running
        /// Connected, but closed because nothing is being sent to it.
        case idle
        case disconnected
        /// It is playing, but some of its sources are missing.
        case partial(String)
        case failed(String)
    }

    package var isMixing = false
    package var sources: [String: SourceState] = [:]
    package var outputs: [String: OutputState] = [:]
    /// Set when the last plan was refused. The mix before it is still playing.
    package var refusal: String?

    package init() {}
}
