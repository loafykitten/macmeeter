import Foundation
import MixerEngine

/// What is true right now, as opposed to what the user asked for. It lasts for the session and is never saved.
struct Session: Equatable {
    /// Why one source can't be heard when nothing more general explains it.
    enum Problem: Equatable {
        case severalCopies(Int)
        case failed(String)

        var label: String {
            switch self {
            case let .severalCopies(count): "\(count) copies open"
            case .failed: "Couldn’t open"
            }
        }
    }

    /// Outputs that aren't playing. A physical one may still be connected.
    var disconnected = Set<Bus>()
    var outputProblems: [Bus: String] = [:]
    var captureAllowed = true
    var microphoneAllowed = true
    /// Apps that aren't open.
    var stopped = Set<Source>()
    /// Open apps that haven't played anything MacMeeter could capture yet. They still play normally.
    var waiting = Set<Source>()
    /// Apps that say they are playing but have been silent for a while.
    var quiet = Set<Source>()
    var problems: [Source: Problem] = [:]
    /// Why some of a source, or some of an output's sources, are missing from a mix that otherwise plays.
    var partial: [String: String] = [:]
    var driver = DriverState.ready
    /// Only the demo sets this, to act out unplugging a device.
    var missingOutput: Device?

    init() {}

    /// What the engine reports, in the terms the mixer shows.
    init(report: LiveEngine.Report, mix: Mix) {
        driver = report.driver
        for bus in mix.buses {
            show(report.status.outputs[bus.key], for: bus)
        }
        // While stopped there is nothing to report, except that a virtual output needs its driver.
        if driver != .ready { disconnected.formUnion(mix.virtualBuses) }
        for source in mix.sources {
            let state = report.status.sources[source.rawValue]
            show(state, for: source)
            // Added since the engine last looked.
            if state == nil, report.status.isMixing, !source.isInput { waiting.insert(source) }
        }
    }

    private mutating func show(_ state: EngineStatus.OutputState?, for bus: Bus) {
        switch state {
        case let .failed(message):
            disconnected.insert(bus)
            outputProblems[bus] = message
        case let .partial(message): partial[bus.key] = message
        case .disconnected: disconnected.insert(bus)
        case .running, .idle, nil: break
        }
    }

    private mutating func show(_ state: EngineStatus.SourceState?, for source: Source) {
        switch state {
        case .notRunning: stopped.insert(source)
        case .waiting: waiting.insert(source)
        case .quiet: quiet.insert(source)
        case .noSignal: captureAllowed = false
        case .needsMicrophoneAccess: microphoneAllowed = false
        case let .severalCopies(count): problems[source] = .severalCopies(count)
        case let .partial(message): partial[source.rawValue] = message
        case let .failed(message): problems[source] = .failed(message)
        case .running, .disconnected, .idle, nil: break
        }
    }
}
