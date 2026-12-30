import AppKit
import CoreAudio
import MixerEngine
import MixerKernel

/// Hears exactly what chosen processes play on one device, and nothing from anyone else.
final class Listener {
    let uid: String
    private let unit: CaptureUnit
    private let rate: Double

    init(backend: CoreAudioBackend, processes: Set<AudioObjectID>, uid: String) throws {
        self.uid = uid
        unit = try backend.openTap(on: processes, playingOn: uid)
        rate = mm_capture_sample_rate(unit.capture)
    }

    func close() {
        unit.close()
    }

    /// The level of each tone over the last `seconds`, and how much of the rest is not any of them.
    func levels(of frequencies: [Double], seconds: Double = 0.5) -> (tones: [Double], residual: Double)? {
        let frames = UInt32(min(rate * seconds, 24000))
        let written = mm_capture_get_stats(unit.capture).frames
        guard written >= UInt64(frames) else { return nil }
        var left = [Float](repeating: 0, count: Int(frames))
        var right = left
        guard mm_capture_read(unit.capture, written - UInt64(frames), &left, &right, frames) else { return nil }
        var remainder = left.map(Double.init)
        let tones = frequencies.map { frequency in
            let fit = Self.fit(remainder, frequency: frequency, rate: rate)
            let step = 2 * .pi * frequency / rate
            for index in remainder.indices {
                remainder[index] -= fit.sine * sin(step * Double(index)) + fit.cosine * cos(step * Double(index))
            }
            return hypot(fit.sine, fit.cosine)
        }
        let power = remainder.reduce(0) { $0 + $1 * $1 } / Double(remainder.count)
        return (tones, sqrt(power))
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
