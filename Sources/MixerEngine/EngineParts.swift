import CoreAudio
import Foundation
import MixerKernel

/// An open tap or input, and what has been heard from it.
final class Capture {
    let unit: CaptureUnit
    let processes: Set<AudioObjectID>
    /// Whether the source's own playback is off, so its routes may be heard.
    let isLive: Bool
    let openedAt: Double
    var callbacks: UInt64 = 0
    var advancedAt: Double
    var signals: UInt64 = 0
    var heardAt: Double?

    init(unit: CaptureUnit, processes: Set<AudioObjectID> = [], isLive: Bool, now: Double) {
        self.unit = unit
        self.processes = processes
        self.isLive = isLive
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
}

final class SourceRuntime {
    var kind: RoutePlan.Kind
    var captures: [Capture] = []
    var state = EngineStatus.SourceState.idle
    var retry = Retry()
    var playingSince: Double?
    var rebuilds = 0
    var rebuiltAt = -Double.infinity

    init(kind: RoutePlan.Kind) {
        self.kind = kind
    }

    var isApp: Bool {
        if case .app = kind { true } else { false }
    }
}

/// One capture feeding one output.
final class Route {
    let capture: Capture
    let send: OpaquePointer

    init?(capture: Capture, output: OutputUnit) {
        guard let send = mm_send_create(capture.unit.capture, mm_output_sample_rate(output.mixer))
        else { return nil }
        self.capture = capture
        self.send = send
    }

    deinit {
        mm_send_free(send)
    }
}

final class OutputRuntime {
    var unit: OutputUnit?
    var routes: [Route] = []
    var retry = Retry()
    var callbacks: UInt64 = 0
    var advancedAt = 0.0
}

/// Waits longer after each failure in a row.
struct Retry {
    private(set) var message: String?
    private var failures = 0
    private var next = -Double.infinity

    func isDue(at now: Double) -> Bool {
        now >= next
    }

    mutating func failed(_ error: Error, at now: Double) {
        message = error.localizedDescription
        next = now + min(30, pow(2, Double(failures)))
        failures += 1
    }

    mutating func reset() {
        self = Retry()
    }

    mutating func tryNow() {
        next = -.infinity
    }
}
