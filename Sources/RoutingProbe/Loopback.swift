import CoreAudio
import Foundation
import MixerEngine
import MixerKernel

/// Measures what an interface really plays, for those that offer it back as input channels.
///
/// A tap hears an app before muting takes effect, so only this can show that an app is off its own output. It also
/// carries everything else playing there. So nothing is kept but two running totals for each test tone, and for a few
/// pitches beside it, which say how loud each is and nothing about the rest.
final class Loopback {
    /// How far to either side to look for other sound, in Hz. The tones themselves don't reach that far.
    private static let sides = [-11.0, -5, 5, 11]

    private let unit: CaptureUnit
    private let steps: [Double]
    private var sums: [(sine: Double, cosine: Double)]
    private var position: UInt64 = 0
    private var count = 0

    /// The first two channels of a device that it names as loopback, or nil.
    static func channels(of uid: String) -> InputChannels? {
        guard let device = try? AudioHardwareSystem.shared.device(forUID: uid) else { return nil }
        let total = ((try? device.inputStreamConfiguration) ?? []).reduce(0) { $0 + Int($1.mNumberChannels) }
        let matches = (0 ..< total).filter { channel in
            var address = PropertyAddress(kAudioObjectPropertyElementName, scope: kAudioObjectPropertyScopeInput,
                                          element: AudioObjectPropertyElement(channel + 1))
            var name: Unmanaged<CFString>?
            var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(device.id, &address, 0, nil, &size, &name) == noErr,
                  let name = name?.takeRetainedValue() as String? else { return false }
            return name.localizedCaseInsensitiveContains("loopback")
        }
        guard let first = matches.first else { return nil }
        return matches.count > 1 ? .stereo(first, matches[1]) : .mono(first)
    }

    init(backend: CoreAudioBackend, uid: String, channels: InputChannels, frequencies: [Double]) throws {
        unit = try backend.openInput(uid: uid, channels: channels)
        let rate = mm_capture_sample_rate(unit.capture)
        steps = frequencies.flatMap { tone in ([0] + Self.sides).map { 2 * .pi * (tone + $0) / rate } }
        sums = steps.map { _ in (0, 0) }
    }

    func close() {
        unit.close()
    }

    /// The level of each tone over the next `seconds`, and the loudest other sound beside any of them. Other sound
    /// averages out the longer this runs.
    func levels(seconds: Double) async -> (tones: [Double], noise: Double)? {
        sums = steps.map { _ in (0, 0) }
        count = 0
        position = mm_capture_get_stats(unit.capture).frames
        let gaps = mm_capture_get_stats(unit.capture).gaps
        let end = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < end {
            await pause(0.1)
            guard addNew() else { return nil }
        }
        guard count > 0, mm_capture_get_stats(unit.capture).gaps == gaps else { return nil }
        let levels = sums.map { 2 * hypot($0.sine, $0.cosine) / Double(count) }
        let group = Self.sides.count + 1
        let tones = levels.indices.filter { $0 % group == 0 }.map { levels[$0] }
        return (tones, levels.indices.filter { $0 % group != 0 }.map { levels[$0] }.max() ?? 0)
    }

    private func addNew() -> Bool {
        let frames = Int(mm_capture_get_stats(unit.capture).frames - position)
        guard frames > 0 else { return true }
        var left = [Float](repeating: 0, count: frames)
        var right = left
        guard mm_capture_read(unit.capture, position, &left, &right, UInt32(frames)) else { return false }
        for (index, step) in steps.enumerated() {
            for frame in 0 ..< frames {
                let angle = step * Double(count + frame)
                sums[index].sine += Double(left[frame]) * sin(angle)
                sums[index].cosine += Double(left[frame]) * cos(angle)
            }
        }
        position += UInt64(frames)
        count += frames
        return true
    }
}
