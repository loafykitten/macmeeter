import AudioSimulation
import CoreAudio
import Foundation
import MixerKernel
import Testing

/// Mutes, pauses, restarts, late callbacks and clocks that jump, all at random. The only sound there is was captured
/// while muted, so anything that comes out has escaped.
///
/// A callback is told when it began, but may only get to its work a little later. By then more can have been captured,
/// and someone can have muted or unmuted.
@Test(arguments: 0 ..< 8)
func nothingEscapesAMute(group: Int) throws {
    for seed in 0 ..< 40 * rounds {
        var run = MuteFuzz(seed: UInt64(group * 1_000_000 + seed))
        #expect(try run.leaks() == false, "seed \(group * 1_000_000 + seed)")
    }
}

/// How much longer than usual to look. See `nothingReachesACallUninvited`.
private let rounds = ProcessInfo.processInfo.environment["FUZZ"].flatMap { Int($0) } ?? 1

private struct MuteFuzz {
    private struct Device {
        let rate: Double, block: Int
        var isRunning = true
        var due = 0.0, late = 0.0, frame = 0.0
        /// When it next stops or carries on.
        var turn = 0.0
        /// When the last callback was done. One device's callbacks take turns, so the next begins after that.
        var done = 0.0

        func next(after last: Double) -> Double {
            isRunning ? max(last, due + late) : .infinity
        }
    }

    private var random: SplitMix
    private var muted: [ClosedRange<Double>] = []
    private var mutedSince: Double?

    init(seed: UInt64) {
        random = SplitMix(seed: seed)
    }

    private mutating func upTo(_ most: Double) -> Double {
        random.next() * most
    }

    private mutating func device() -> Device {
        let rate = [16000.0, 44100, 48000, 96000, 192_000][Int(upTo(5))] * (1 + upTo(4e-4) - 2e-4)
        return Device(rate: rate, block: [32, 64, 128, 256, 512, 1024, 3072][Int(upTo(7))],
                      due: upTo(0.02), turn: upTo(1) < 0.5 ? upTo(0.05) : 0.3 + upTo(0.5))
    }

    private func wasMuted(at time: Double) -> Bool {
        mutedSince.map { time >= $0 } == true || muted.suffix(40).contains { $0.contains(time) }
    }

    private mutating func stopOrCarryOn(_ device: inout Device, at time: Double) {
        device.isRunning.toggle()
        device.turn = time + (device.isRunning ? upTo(0.6) : upTo(1) < 0.7 ? upTo(0.03) : upTo(0.4))
        guard device.isRunning else { return }
        // Some devices keep their clock while they are stopped, some let it run on, and some start over.
        switch Int(upTo(3)) {
        case 0: device.frame += upTo(0.3 * device.rate).rounded()
        case 1: device.frame = 0
        default: break
        }
        device.due = time + Double(device.block) / device.rate
    }

    private func stamp(_ device: Device, at time: Double) -> AudioTimeStamp {
        var stamp = AudioTimeStamp()
        stamp.mSampleTime = device.frame
        stamp.mHostTime = Simulation.ticks(time)
        stamp.mFlags = [.sampleTimeValid, .hostTimeValid]
        return stamp
    }

    mutating func leaks() throws -> Bool {
        var input = device(), output = device()
        let jitter = upTo(1) < 0.5 ? 0 : upTo(0.004), delay = upTo(1) < 0.5 ? 0 : upTo(0.005)
        let startsMuted = upTo(1) < 0.5
        let channels = (mm_channel(buffer: 0, offset: 0, stride: 2), mm_channel(buffer: 0, offset: 1, stride: 2))
        let capture = try #require(mm_capture_create(input.rate.rounded(), channels.0, channels.1))
        let mixer = try #require(mm_output_create(output.rate.rounded(), channels.0, channels.1, false))
        let send = try #require(mm_send_create(capture, output.rate.rounded()))
        mm_output_set_gain(mixer, 1)
        mm_send_set_gain(send, startsMuted ? 0 : 0.8)
        mutedSince = startsMuted ? -1 : nil
        _ = withUnsafePointer(to: send) { mm_output_set_sends(mixer, $0, 1) }
        defer {
            _ = mm_output_set_sends(mixer, nil, 0)
            mm_output_free(mixer)
            mm_send_free(send)
            mm_capture_free(capture)
        }
        var change = startsMuted ? upTo(0.05) : 0.2 + upTo(0.2), now = 0.0
        while true {
            let callbacks = (input.next(after: now), output.next(after: now))
            let time = max(now, min(callbacks.0, callbacks.1, change, input.turn, output.turn))
            guard time < 2.5 else { return false }
            now = time
            if time == change {
                if let since = mutedSince { muted.append(since ... time) }
                mutedSince = mutedSince == nil ? time : nil
                mm_send_set_gain(send, mutedSince == nil ? 0.8 : 0)
                change = time + (upTo(1) < 0.7 ? upTo(0.04) : upTo(0.5))
            } else if time == input.turn {
                stopOrCarryOn(&input, at: time)
            } else if time == output.turn {
                stopOrCarryOn(&output, at: time)
            } else if time == callbacks.0 {
                let began = input.due - Double(input.block) / input.rate
                var samples = (0 ..< input.block * 2).map { index -> Float in
                    wasMuted(at: began + Double(index / 2) / input.rate) ? 0.5 : 0
                }
                var stamp = stamp(input, at: began)
                let start = begin(&input, at: time, delay)
                withBuffers(&samples, channels: 2) { mm_capture_process(capture, $0, &stamp, start) }
                advance(&input, jitter)
            } else {
                var samples = [Float](repeating: 0, count: output.block * 2)
                var stamp = stamp(output, at: output.due + Double(output.block) / output.rate)
                let start = begin(&output, at: time, delay)
                withBuffers(&samples, channels: 2) { mm_output_process(mixer, $0, &stamp, start) }
                if peak(samples) > 0.001 { return true }
                advance(&output, jitter)
            }
        }
    }

    /// When the callback that does its work now began, which can be up to `delay` ago.
    private mutating func begin(_ device: inout Device, at time: Double, _ delay: Double) -> UInt64 {
        let began = max(device.done + 1e-7, time - upTo(delay))
        device.done = time
        return Simulation.ticks(began)
    }

    private mutating func advance(_ device: inout Device, _ jitter: Double) {
        device.frame += Double(device.block)
        device.due += Double(device.block) / device.rate
        device.late = upTo(jitter)
    }
}
