import CoreAudio
import Foundation
import MixerKernel

/// An open tap or input, and what has been heard from it.
final class Capture {
    let unit: CaptureUnit
    let processes: Set<AudioObjectID>
    /// Whether the source's own playback is off, so its routes may be heard.
    let isLive: Bool
    let history: TapHistory
    let openedAt: Double
    var callbacks: UInt64 = 0
    var advancedAt: Double
    var signals: UInt64 = 0
    var heardAt: Double?

    init(unit: CaptureUnit, processes: Set<AudioObjectID> = [], isLive: Bool, history: TapHistory = TapHistory(),
         now: Double) {
        self.unit = unit
        self.processes = processes
        self.isLive = isLive
        self.history = history
        openedAt = now
        advancedAt = now
    }

    func observe(now: Double) {
        let stats = mm_capture_get_stats(unit.capture)
        if stats.callbacks != callbacks {
            callbacks = stats.callbacks
            advancedAt = now
        }
        if stats.signal_callbacks != signals {
            signals = stats.signal_callbacks
            heardAt = now
        }
    }

    /// Sound that has arrived so far no longer proves anything.
    func forgetSound() {
        signals = mm_capture_get_stats(unit.capture).signal_callbacks
        heardAt = nil
    }
}

/// What has happened to one group of processes, handed on each time their tap is replaced. An app can have several
/// groups, and each is judged by its own sound: one helper playing says nothing about another's tap.
final class TapHistory {
    var playingSince: Double?
    var rebuilds = 0
    var rebuiltAt = -Double.infinity
}

final class SourceRuntime {
    let id: String
    var kind: RoutePlan.Kind
    var captures: [Capture] = []
    var state = EngineStatus.SourceState.idle
    var retry = Retry()
    /// Processes whose tap stopped calling back. The next one may as well, so they play as usual until one hears them.
    /// The rest of the app isn't affected.
    var stalled: Set<AudioObjectID> = []
    var stallRetry = Retry()
    init(id: String, kind: RoutePlan.Kind) {
        self.id = id
        self.kind = kind
    }

    var isApp: Bool {
        if case .app = kind { true } else { false }
    }
}

/// One capture feeding one output.
final class Route {
    /// Different for every route ever made, so one that was replaced can't pass for the same one.
    let id: Int
    let source: String
    let capture: Capture
    let send: OpaquePointer
    /// The whole way from source to device: the send's level times the output's. Ramping one number means that
    /// swapping which of the two is muted can't let a moment of sound through.
    var gain: Float = 0 {
        didSet { if gain != oldValue { levels.set(id, to: gain) } }
    }

    private let levels: RouteLevels

    init?(
        id: Int,
        source: SourceRuntime,
        capture: Capture,
        to destination: RoutePlan.Destination,
        on output: OutputUnit,
        levels: RouteLevels
    ) {
        guard let send = mm_send_create(capture.unit.capture, mm_output_sample_rate(output.mixer))
        else { return nil }
        self.id = id
        self.source = source.id
        self.capture = capture
        self.send = send
        self.levels = levels
        levels.add(id, send: send, to: destination, from: source.id, source.kind)
    }

    deinit {
        levels.remove(id)
        mm_send_free(send)
    }
}

final class OutputRuntime {
    var unit: OutputUnit?
    /// Which opening this is, counted across all outputs.
    var opened = 0
    var routes: [Route] = []
    var retry = Retry()
    /// Set when some route couldn't be made, so its source would be missing here.
    var isIncomplete = false
    var callbacks: UInt64 = 0
    var advancedAt = 0.0
}

/// Waits longer after each failure in a row. Something that opens but soon stops again counts as failing too.
struct Retry {
    /// How long something has to last before its earlier failures are forgotten.
    private static let trial = 10.0

    private(set) var message: String?
    private var failures = 0
    private var next = -Double.infinity
    private var openedAt: Double?

    func isDue(at now: Double) -> Bool {
        now >= next
    }

    mutating func failed(_ error: Error, at now: Double) {
        forgetIfItLasted(until: now)
        message = error.localizedDescription
        next = now + min(30, pow(2, Double(failures)))
        failures += 1
    }

    mutating func opened(at now: Double) {
        message = nil
        next = -.infinity
        openedAt = now
    }

    /// It was open, and has to be opened again. That is nothing unusual, as when its sample rate was changed, so go
    /// ahead at once unless it keeps happening.
    mutating func stopped(at now: Double) {
        forgetIfItLasted(until: now)
        failures += 1
        guard failures > 2 else { return }
        message = "It keeps stopping."
        next = now + min(30, pow(2, Double(failures - 2)))
    }

    private mutating func forgetIfItLasted(until now: Double) {
        if let openedAt, now - openedAt > Self.trial { failures = 0 }
        openedAt = nil
    }

    /// Nothing needs opening, so whatever failed doesn't matter any more.
    mutating func settle() {
        guard openedAt != nil else { return reset() }
        message = nil
        next = -.infinity
    }

    mutating func reset() {
        self = Retry()
    }

    mutating func tryNow() {
        next = -.infinity
    }
}
