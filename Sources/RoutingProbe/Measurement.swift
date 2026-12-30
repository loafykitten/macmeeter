import AppKit
import CoreAudio
import MixerEngine
import MixerKernel

/// What one stretch of audio held, on one channel.
struct Reading {
    /// The level of each tone.
    let tones: [Double]
    /// Everything that isn't a tone: noise, clicks, gaps and distortion.
    let residual: Double
}

/// Hears exactly what chosen processes play on one device, and nothing from anyone else.
final class Listener {
    let uid: String
    private let unit: CaptureUnit
    private let rate: Double
    private var position: UInt64 = 0

    init(backend: CoreAudioBackend, processes: Set<AudioObjectID>, uid: String) throws {
        self.uid = uid
        unit = try backend.openTap(on: processes, playingOn: uid)
        rate = mm_capture_sample_rate(unit.capture)
    }

    func close() {
        unit.close()
    }

    /// The last half second, left then right.
    func latest(_ frequencies: [Double]) -> [Reading]? {
        let frames = UInt64(min(rate / 2, 24000))
        let written = mm_capture_get_stats(unit.capture).frames
        return written < frames ? nil : read(from: written - frames, frames: frames, frequencies)
    }

    /// Start `unread` from here.
    func skipToNow() {
        position = mm_capture_get_stats(unit.capture).frames
    }

    /// Every quarter second since the last call, with nothing left out. Nil if some of it is already gone. Call at
    /// least once a second.
    func unread(_ frequencies: [Double]) -> [[Reading]]? {
        let frames = UInt64(rate / 4)
        var result: [[Reading]] = []
        while position + frames <= mm_capture_get_stats(unit.capture).frames {
            guard let reading = read(from: position, frames: frames, frequencies) else { return nil }
            result.append(reading)
            position += frames
        }
        return result
    }

    private func read(from start: UInt64, frames: UInt64, _ frequencies: [Double]) -> [Reading]? {
        var left = [Float](repeating: 0, count: Int(frames))
        var right = left
        guard mm_capture_read(unit.capture, start, &left, &right, UInt32(frames)) else { return nil }
        return [left, right].map { Self.measure($0.map(Double.init), frequencies, rate: rate) }
    }

    static func measure(_ samples: [Double], _ frequencies: [Double], rate: Double) -> Reading {
        var remainder = samples
        var fits = frequencies.map { _ in (sine: 0.0, cosine: 0.0) }
        // The tones aren't quite independent over a short window. A few rounds settle them.
        for _ in 0 ..< 3 {
            for (index, frequency) in frequencies.enumerated() {
                let fit = fit(remainder, frequency: frequency, rate: rate)
                let step = 2 * .pi * frequency / rate
                for frame in remainder.indices {
                    remainder[frame] -= fit.sine * sin(step * Double(frame)) + fit.cosine * cos(step * Double(frame))
                }
                fits[index].sine += fit.sine
                fits[index].cosine += fit.cosine
            }
        }
        let power = remainder.reduce(0) { $0 + $1 * $1 } / Double(remainder.count)
        return Reading(tones: fits.map { hypot($0.sine, $0.cosine) }, residual: sqrt(power))
    }

    private static func fit(_ samples: [Double], frequency: Double, rate: Double) -> (sine: Double, cosine: Double) {
        let step = 2 * Double.pi * frequency / rate
        // Least squares, so the window need not hold whole cycles.
        var sines = 0.0, cosines = 0.0, both = 0.0, withSine = 0.0, withCosine = 0.0
        for (index, sample) in samples.enumerated() {
            let sine = sin(step * Double(index)), cosine = cos(step * Double(index))
            sines += sine * sine
            cosines += cosine * cosine
            both += sine * cosine
            withSine += sample * sine
            withCosine += sample * cosine
        }
        let determinant = sines * cosines - both * both
        return (
            (withSine * cosines - withCosine * both) / determinant,
            (withCosine * sines - withSine * both) / determinant
        )
    }
}

/// Follows one output's route for the whole run. A route that is rebuilt starts counting from nothing, so watching
/// only the last one would hide it.
struct RouteWatch {
    private(set) var interruptions = 0
    private(set) var worstDrift = 0.0
    private var last: mm_send_stats?

    mutating func observe(_ sends: [mm_send_stats]?) {
        guard let send = sends?.first, sends?.count == 1, send.running else {
            interruptions += 1
            return
        }
        if let last, send.starts != last.starts || send.dropouts != last.dropouts { interruptions += 1 }
        last = send
        worstDrift = max(worstDrift, abs(send.drift_ppm))
    }
}

/// One of the stand-in apps.
final class ToneApp {
    let bundleID: String
    let frequency: Double
    private let url: URL
    private let level: Double
    private(set) var pid: pid_t = 0

    init(name: String, frequency: Double, level: Double, folder: URL) {
        url = folder.appending(path: name + ".app")
        bundleID = Bundle(url: url)?.bundleIdentifier ?? ""
        self.frequency = frequency
        self.level = level
    }

    /// Start through Launch Services. macOS never checks permission for a process this one starts itself.
    func launch() async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.createsNewApplicationInstance = true
        configuration.arguments = ["--frequency", "\(frequency)", "--level", "\(level)"]
        pid = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration).processIdentifier
    }

    func pause() {
        kill(pid, SIGUSR1)
    }

    func resume() {
        kill(pid, SIGUSR2)
    }

    func quit() {
        if pid > 0 { kill(pid, SIGTERM) }
        pid = 0
    }

    var process: AudioObjectID? {
        guard pid > 0, let process = try? AudioHardwareSystem.shared.process(for: pid) else { return nil }
        return process.id == kAudioObjectUnknown ? nil : process.id
    }
}

/// Collects results as Markdown, ready to keep in the repo.
final class Report {
    private(set) var failures = 0
    private var lines: [String] = []

    func note(_ text: String) {
        lines.append(text)
        print(text)
    }

    func check(_ name: String, _ passed: Bool, _ detail: String) {
        if !passed { failures += 1 }
        note("| \(passed ? "Pass" : "**Fail**") | \(name) | \(detail) |")
    }

    func write(to url: URL) throws {
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}

func decibels(_ amplitude: Double) -> String {
    amplitude > 0 ? String(format: "%.1f dB", 20 * log10(amplitude)) : "silent"
}
