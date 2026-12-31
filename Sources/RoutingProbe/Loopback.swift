import CoreAudio
import Foundation
import MixerEngine
import MixerKernel

/// Measures what an interface really plays, for those that offer it back as input channels.
///
/// A tap hears an app before muting takes effect, so only this can show that an app is off its own output.
final class Loopback {
    private let unit: CaptureUnit
    private let frequencies: [Double]

    /// The first two channels of a device that it names as loopback, or nil. The layout goes along, so that opening
    /// them later fails if they have become something else, such as a microphone.
    static func channels(of uid: String) -> (channels: InputChannels, layout: [String])? {
        guard let layout = try? AudioHardwareSystem.shared.device(forUID: uid)?.inputChannelNames,
              let first = layout.loopbackChannels.first else { return nil }
        let second = layout.loopbackChannels.dropFirst().first
        return (second.map { .stereo(first, $0) } ?? .mono(first), layout)
    }

    init(backend: CoreAudioBackend, uid: String, channels: InputChannels, layout: [String],
         frequencies: [Double]) throws {
        unit = try backend.openInput(uid: uid, channels: channels, layout: layout)
        self.frequencies = frequencies
    }

    func close() {
        unit.close()
    }

    /// What played over the next `seconds`, or nil if some of it was missed. Fails if the interface has changed,
    /// because
    /// these channels may carry something else by now.
    func listen(seconds: Double) async throws -> ToneTotals? {
        var totals = ToneTotals(frequencies, rate: mm_capture_sample_rate(unit.capture))
        let start = mm_capture_get_stats(unit.capture)
        let end = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < end {
            await pause(0.1)
            guard unit.isHealthy else { throw AudioFailure("the interface changed during the check") }
            let position = start.frames + UInt64(totals.count)
            let frames = Int(mm_capture_get_stats(unit.capture).frames - position)
            guard frames > 0 else { continue }
            var left = [Float](repeating: 0, count: frames)
            var right = left
            guard mm_capture_read(unit.capture, position, &left, &right, UInt32(frames)) else { return nil }
            totals.add(left, right)
        }
        return totals.count > 0 && mm_capture_get_stats(unit.capture).gaps == start.gaps ? totals : nil
    }
}

/// How loud each test tone is among whatever else is playing, which averages out the longer it goes on.
///
/// Loopback carries everyone's sound. So nothing is kept but running totals for each tone, and for a few pitches beside
/// it, which say how loud each is and nothing about the rest. The two sides are kept apart, because a fault can be on
/// one alone.
struct ToneTotals {
    /// How far to either side to look for other sound, in Hz. The tones themselves don't reach that far.
    private static let sides = [-11.0, -5, 5, 11]

    private let steps: [Double]
    private var left: [(sine: Double, cosine: Double)]
    private var right: [(sine: Double, cosine: Double)]
    private(set) var count = 0

    init(_ frequencies: [Double], rate: Double) {
        steps = frequencies.flatMap { tone in ([0] + Self.sides).map { 2 * .pi * (tone + $0) / rate } }
        left = steps.map { _ in (0, 0) }
        right = left
    }

    mutating func add(_ newLeft: [Float], _ newRight: [Float]) {
        for (index, step) in steps.enumerated() {
            for frame in newLeft.indices {
                let angle = step * Double(count + frame)
                let sine = sin(angle), cosine = cos(angle)
                left[index].sine += Double(newLeft[frame]) * sine
                left[index].cosine += Double(newLeft[frame]) * cosine
                right[index].sine += Double(newRight[frame]) * sine
                right[index].cosine += Double(newRight[frame]) * cosine
            }
        }
        count += newLeft.count
    }

    /// The level of each tone on each side.
    var tones: (left: [Double], right: [Double]) {
        (levels(left, atTone: true), levels(right, atTone: true))
    }

    /// The loudest other sound beside any tone, on either side.
    var noise: Double {
        (levels(left, atTone: false) + levels(right, atTone: false)).max() ?? 0
    }

    private func levels(_ sums: [(sine: Double, cosine: Double)], atTone: Bool) -> [Double] {
        sums.indices.filter { ($0 % (Self.sides.count + 1) == 0) == atTone }
            .map { 2 * hypot(sums[$0].sine, sums[$0].cosine) / Double(max(1, count)) }
    }
}
