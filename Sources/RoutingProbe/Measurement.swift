import Accelerate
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

    /// 180 dB under full scale.
    static let silence = 1e-9

    /// Whether this is what should be playing. Limits follow the quietest tone expected, because a gap in a quiet tone
    /// hides easily behind a loud one.
    func matches(_ expected: [Double]) -> Bool {
        guard let quietest = expected.filter({ $0 > 0 }).min()
        else { return tones.allSatisfy { $0 < Self.silence } && residual < Self.silence }
        return zip(tones, expected).allSatisfy { abs($0 - $1) < quietest * 0.02 } && residual < quietest * 0.01
    }
}

/// Hears exactly what chosen processes play on one device, and nothing from anyone else, or what one input brings.
final class Listener {
    let uid: String
    private let unit: CaptureUnit
    private let rate: Double
    private var position: UInt64 = 0
    private var start: UInt64 = 0
    private var gapsAtStart: UInt64 = 0

    private let fit: ToneFit

    convenience init(backend: CoreAudioBackend, processes: Set<AudioObjectID>, uid: String,
                     frequencies: [Double]) throws {
        try self.init(backend.openTap(on: processes, playingOn: uid), uid: uid, frequencies: frequencies)
    }

    init(_ unit: CaptureUnit, uid: String, frequencies: [Double]) {
        self.uid = uid
        self.unit = unit
        rate = mm_capture_sample_rate(unit.capture)
        // An eighth of a second, or less at the highest rates, where the history doesn't reach as far back.
        fit = ToneFit(frequencies, frames: min(Int(rate / 8), 12000), rate: rate)
    }

    func close() {
        unit.close()
    }

    /// The last eighth of a second, left then right.
    func latest() -> [Reading]? {
        let written = mm_capture_get_stats(unit.capture).frames
        return written < UInt64(fit.frames) ? nil : read(from: written - UInt64(fit.frames))
    }

    /// Start `unread` from here.
    func skipToNow() {
        let stats = mm_capture_get_stats(unit.capture)
        position = stats.frames
        start = stats.frames
        gapsAtStart = stats.gaps
    }

    /// Carry on from here after losing some, without pretending it was measured.
    func catchUp() {
        let now = mm_capture_get_stats(unit.capture).frames
        start += now - position
        position = now
    }

    /// Seconds measured since `skipToNow`, and breaks in what Core Audio delivered to this listener.
    var coverage: (seconds: Double, gaps: UInt64) {
        (Double(position - start) / rate, mm_capture_get_stats(unit.capture).gaps - gapsAtStart)
    }

    /// Every stretch since the last call, with nothing left out. Nil if some of it is already gone. The history holds
    /// a third of a second at the highest sample rates, so call at least ten times a second.
    func unread() -> [[Reading]]? {
        let frames = UInt64(fit.frames)
        var result: [[Reading]] = []
        while position + frames <= mm_capture_get_stats(unit.capture).frames {
            guard let reading = read(from: position) else { return nil }
            result.append(reading)
            position += frames
        }
        return result
    }

    private func read(from first: UInt64) -> [Reading]? {
        var left = [Float](repeating: 0, count: fit.frames)
        var right = left
        guard mm_capture_read(unit.capture, first, &left, &right, UInt32(fit.frames)) else { return nil }
        return [left, right].map { fit.measure(vDSP.floatToDouble($0)) }
    }
}

/// Fits every tone at once by least squares, and measures what is left. Each tone may also bend a little in level and
/// phase, because the app and the listener run on different clocks. The slow part is done once, up front.
struct ToneFit {
    let frames: Int
    private let toneCount: Int
    /// For each tone: sine and cosine, then both again times t and t squared, with t from -1 to 1.
    private let basis: [[Double]]
    private let inverse: [[Double]]

    init(_ frequencies: [Double], frames: Int, rate: Double) {
        self.frames = frames
        toneCount = frequencies.count
        let basis = frequencies.flatMap { frequency in
            (0 ..< 6).map { part in
                (0 ..< frames).map { frame in
                    let angle = 2 * .pi * frequency / rate * Double(frame)
                    let time = 2 * Double(frame) / Double(frames) - 1
                    return (part % 2 == 0 ? sin(angle) : cos(angle)) * [1, time, time * time][part / 2]
                }
            }
        }
        self.basis = basis
        inverse = Self.inverted(basis.map { row in basis.map { vDSP.dot(row, $0) } })
    }

    func measure(_ samples: [Double]) -> Reading {
        let products = basis.map { vDSP.dot($0, samples) }
        let fit = inverse.map { vDSP.dot($0, products) }
        var rest = samples
        for (row, weight) in zip(basis, fit) {
            vDSP.add(multiplication: (row, -weight), rest, result: &rest)
        }
        // The level halfway through.
        return Reading(tones: (0 ..< toneCount).map { hypot(fit[$0 * 6], fit[$0 * 6 + 1]) },
                       residual: vDSP.rootMeanSquare(rest))
    }

    /// Gauss-Jordan elimination.
    private static func inverted(_ matrix: [[Double]]) -> [[Double]] {
        var left = matrix
        var right = matrix.indices.map { row in matrix.indices.map { $0 == row ? 1.0 : 0 } }
        for pivot in left.indices {
            let scale = 1 / left[pivot][pivot]
            left[pivot] = vDSP.multiply(scale, left[pivot])
            right[pivot] = vDSP.multiply(scale, right[pivot])
            for row in left.indices where row != pivot {
                let factor = -left[row][pivot]
                left[row] = vDSP.add(multiplication: (left[pivot], factor), left[row])
                right[row] = vDSP.add(multiplication: (right[pivot], factor), right[row])
            }
        }
        return right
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

    /// Start through Launch Services, as a person would.
    func launch() async throws {
        pid = try await Self.open(url, ["--frequency", "\(frequency)", "--level", "\(level)"])
    }

    static func open(_ url: URL, _ arguments: [String]) async throws -> pid_t {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.createsNewApplicationInstance = true
        configuration.arguments = arguments
        return try await NSWorkspace.shared.openApplication(at: url, configuration: configuration).processIdentifier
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
    private(set) var skipped = 0
    private var lines: [String] = []

    func note(_ text: String) {
        lines.append(text)
        print(text)
    }

    func check(_ name: String, _ passed: Bool, _ detail: String) {
        if !passed { failures += 1 }
        note("| \(passed ? "Pass" : "**Fail**") | \(name) | \(detail) |")
    }

    func skip(_ name: String, _ reason: String) {
        skipped += 1
        note("| Skipped | \(name) | \(reason) |")
    }

    /// The last line, which never calls a skipped check a success.
    func conclude() {
        let left = skipped == 0 ? "" : " \(skipped) couldn’t be measured."
        note("\n" + (failures == 0 ? "Everything measured passed." : "\(failures) checks failed.") + left)
    }

    func write(to url: URL) throws {
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}

func decibels(_ amplitude: Double) -> String {
    amplitude > 0 ? String(format: "%.1f dB", 20 * log10(amplitude)) : "silent"
}
