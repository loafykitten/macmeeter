import AudioSimulation
import CoreAudio
import Foundation
import MixerKernel
import Testing

// What is muted, off or no longer the chosen input must not be heard, not even for a moment.

@Test func gainChangesRampInsteadOfClicking() {
    let simulation = Simulation()
    let source = SimulatedSource(rate: 48000, signal: { _, _ in 0.5 })
    let output = SimulatedOutput(rate: 48000)
    let send = output.connect(source)
    simulation.add(source)
    simulation.add(output)
    simulation.run(1)
    output.forget()
    mm_send_set_gain(send, 0)
    simulation.run(0.2)
    #expect(mm_send_is_silent(send))
    mm_send_set_gain(send, 1)
    simulation.run(0.2)
    mm_output_set_gain(output.output, 0)
    simulation.run(0.2)
    #expect(mm_output_is_silent(output.output))
    // 0 to 1 takes 10 ms, or 480 frames. Coming back from silence fades over 128.
    #expect(largestStep(output.left) <= 0.5 / 128 * 1.1)
    #expect(output.left.last == 0)
}

/// The mixer plays a little behind, so there is always something captured before the change on its way.
@Test(arguments: ["new", "muted", "off"], [64, 256, 1024])
func whatWasSaidWhileMutedStaysUnheard(before: String, block: Int) {
    for step in 0 ..< 7 {
        let simulation = Simulation()
        // When the send opens, at no particular point in a callback.
        let opening = 1 + Double(step) * 0.0031
        // Said while muted, then something else. Positive and negative, so there is no mistaking them.
        let source = SimulatedSource(rate: 48000, block: block, signal: { time, _ in time < opening ? 0.5 : -0.5 })
        let speakers = SimulatedOutput(rate: 48000, block: block)
        let call = SimulatedOutput(rate: 48000, block: 256)
        speakers.connect(source)
        var send = before == "new" ? nil : call.connect(source, gain: before == "off" ? 0 : 1)
        simulation.add(source)
        simulation.add(speakers)
        simulation.add(call)
        simulation.run(0.5)
        if before == "muted", let send { mm_send_set_gain(send, 0) }
        simulation.run(opening - 0.5)
        call.forget()
        if let send { mm_send_set_gain(send, 1) } else { send = call.connect(source) }
        simulation.run(0.5)
        #expect(abs((call.left.last ?? 0) + 0.5) < 0.001)
        // Not even the step up to the new sound may ring with the old.
        let first = call.left.firstIndex { abs($0) > 0.0001 } ?? 0
        #expect(call.left[first] < 0, "\(before), \(block) frames, step \(step)")
        var run = 0, longest = 0
        for sample in call.left {
            run = sample > 0.001 ? run + 1 : 0
            longest = max(longest, run)
        }
        #expect(longest <= 3, "\(before), \(block) frames, step \(step)")
        // It opens promptly all the same.
        #expect(Double(first) < 48000 * 0.02 + Double(block) * 4)
        #expect(speakers.left.suffix(100).allSatisfy { abs($0 + 0.5) < 0.001 })
    }
}

/// The longest run of positive samples. Ringing changes sign too often to make a long one.
private func longestPositiveRun(_ samples: [Float]) -> Int {
    var run = 0, longest = 0
    for sample in samples {
        run = sample > 0.005 ? run + 1 : 0
        longest = max(longest, run)
    }
    return longest
}

/// The first block a capture delivers can hold sound from before the send opened.
@Test(arguments: [0.002, 0.01, 0.018, 0.021, 0.03])
func sendOpenedBeforeTheFirstCallbackWaitsItsTurn(opening: Double) {
    for block in [128, 512] {
        let simulation = Simulation()
        let source = SimulatedSource(rate: 48000, block: 1024, signal: { time, _ in time < opening ? 0.5 : -0.5 })
        let output = SimulatedOutput(rate: 48000, block: block)
        simulation.add(output)
        simulation.add(source)
        simulation.run(opening)
        output.connect(source)
        simulation.run(0.5)
        #expect(longestPositiveRun(output.left) <= 3, "\(block) frames")
        #expect(abs((output.left.last ?? 0) + 0.5) < 0.001)
    }
}

/// However short the mute, and wherever it falls between two callbacks. The audio thread may never see it.
@Test(arguments: [(48000.0, 256), (48000, 3072), (16000, 1024)], [0.001, 0.01, 0.03, 0.06, 0.123, 0.3])
func shortMuteStaysUnheard(device: (rate: Double, block: Int), length: Double) {
    for step in 0 ..< 9 {
        let muting = 1 + Double(step) * 0.0071
        let simulation = Simulation()
        let source = SimulatedSource(rate: 48000, block: 512) { time, _ in
            (muting ..< muting + length).contains(time) ? 0.5 : -0.5
        }
        let output = SimulatedOutput(rate: device.rate, block: device.block)
        let send = output.connect(source)
        simulation.add(source)
        simulation.add(output)
        simulation.run(muting)
        mm_send_set_gain(send, 0)
        simulation.run(length)
        mm_send_set_gain(send, 1)
        simulation.run(1)
        #expect(longestPositiveRun(output.left) <= 4, "\(device), \(length) s, step \(step)")
        #expect(abs((output.left.last ?? 0) + 0.5) < 0.001)
        // It fades out and in, without a click.
        #expect(largestStep(output.left.dropFirst(4096)) < 0.05)
    }
}

/// It never got to play before the mute, so nothing from before it may turn up afterwards either.
@Test func muteWhileWaitingToStartLeavesNoBlip() {
    for step in 0 ..< 60 {
        let simulation = Simulation()
        let muting = 1 + Double(step) * 0.0005
        let source = SimulatedSource(rate: 48000, block: 256) { time, _ in time < muting ? 0.5 : 0 }
        let output = SimulatedOutput(rate: 48000, block: 256)
        let send = output.connect(source, gain: 0)
        simulation.add(source)
        simulation.add(output)
        simulation.run(1)
        mm_send_set_gain(send, 1)
        simulation.run(muting - 1)
        guard !mm_send_get_stats(send).running else { continue }
        output.forget()
        mm_send_set_gain(send, 0)
        mm_send_set_gain(send, 1)
        simulation.run(0.3)
        #expect(peak(output.left) < 0.001, "muted after \(step * 5 / 10) ms")
    }
}

/// With small buffers, sound arrives so soon that even the fade has to stop short of what is muted.
@Test(arguments: [48000.0, 96000, 192_000], [64, 128, 256])
func fadeNeverReachesWhatIsMuted(rate: Double, block: Int) {
    for length in [0.001, 0.02, 0.3] {
        for step in 0 ..< 9 {
            let muting = 1 + Double(step) * 0.00037
            let simulation = Simulation()
            // Silent, except while muted.
            let source = SimulatedSource(rate: rate, block: block) { time, _ in
                (muting ..< muting + length).contains(time) ? 0.5 : 0
            }
            let output = SimulatedOutput(rate: rate, block: block)
            let send = output.connect(source)
            simulation.add(source)
            simulation.add(output)
            simulation.run(muting)
            mm_send_set_gain(send, 0)
            simulation.run(length)
            mm_send_set_gain(send, 1)
            simulation.run(0.5)
            #expect(peak(output.left) < 0.001, "\(rate) Hz, \(block) frames, \(length) s, step \(step)")
        }
    }
}

/// Devices stop and carry on at the same moments that people mute and unmute. Heard is only what is said while unmuted:
/// nothing at all, here, because the only sound comes while muted.
@Test(arguments: [64, 128, 512], [48000.0, 96000])
func interruptionsNeverUncoverAMute(block: Int, rate: Double) {
    for (stops, pause) in [("source", 0.0001), ("source", 0.003), ("source", 0.02), ("source", 0.3),
                           ("output", 0.02), ("output", 0.104), ("both", 0.01), ("both", 0.104)] {
        // Seconds after the interruption begins, or ends for the last.
        for (mute, unmute) in [(0.0, 0.0095), (0.0, 0.002), (0.0, 0.4), (-0.004, 0.0005), (0.001, 0.02)] {
            for step in 0 ..< 5 {
                let start = 0.48 + Double(step) * 0.00061
                let simulation = Simulation()
                nonisolated(unsafe) var isMuted = false
                let source = SimulatedSource(rate: rate, block: block) { _, _ in isMuted ? 0.5 : 0 }
                let output = SimulatedOutput(rate: rate, block: block)
                let send = output.connect(source)
                let stopping = [stops == "output" ? nil : source, stops == "source" ? nil : output].compactMap(\.self)
                    as [SimulatedDevice]
                simulation.add(output)
                simulation.run(0.001)
                simulation.add(source)
                let events: [(time: Double, action: () -> Void)] = [
                    (start, { stopping.forEach(simulation.remove) }),
                    (start + mute, { mm_send_set_gain(send, 0); isMuted = true }),
                    (start + pause, { stopping.forEach(simulation.add) }),
                    // A block still being captured when it is unmuted is all sound here, so leave that out.
                    (start + max(pause, mute) + unmute, { isMuted = false; mm_send_set_gain(send, 1) })
                ]
                // In order of time, and as listed when two fall together.
                for (_, event) in events.enumerated()
                    .sorted(by: { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }) {
                    simulation.run(max(0, event.time - simulation.now))
                    event.action()
                }
                simulation.run(0.5)
                let leaked = output.left.count { abs($0) > 0.001 }
                #expect(leaked == 0, "\(stops) for \(pause) s, muted \(mute), unmuted \(unmute), step \(step)")
            }
        }
    }
}

/// Unmuted before anything has been captured, and then the capture stops for a moment. Nothing but what was said while
/// muted has ever made a sound.
@Test(arguments: [0.002, 0.004, 0.02])
func pauseDuringTheFirstBlocksUncoversNothing(pause: Double) {
    for step in 0 ..< 12 {
        let opening = Double(step) * 0.001
        let simulation = Simulation()
        let source = SimulatedSource(rate: 48000, block: 512) { time, _ in time < opening ? 0.5 : 0 }
        let output = SimulatedOutput(rate: 48000, block: 256)
        let send = output.connect(source, gain: 0)
        simulation.add(source)
        simulation.run(min(0.0033, opening))
        simulation.add(output)
        simulation.run(max(0, opening - simulation.now))
        mm_send_set_gain(send, 1)
        simulation.run(max(0, 0.0107 - simulation.now))
        simulation.remove(source)
        simulation.run(pause)
        simulation.add(source)
        simulation.run(0.3)
        #expect(peak(output.left) < 0.001, "opened at \(opening) s")
    }
}

/// A callback that is slow to get to its work sees an unmute that came after it began.
@Test func openingCountsFromWhenItWasSeen() throws {
    let rate = 48000.0, channel = mm_channel(buffer: 0, offset: 0, stride: 1)
    let capture = try #require(mm_capture_create(rate, channel, channel))
    let output = try #require(mm_output_create(rate, channel, channel, true))
    let send = try #require(mm_send_create(capture, rate))
    defer {
        _ = mm_output_set_sends(output, nil, 0)
        mm_output_free(output)
        mm_send_free(send)
        mm_capture_free(capture)
    }
    mm_output_set_gain(output, 1)
    _ = withUnsafePointer(to: send) { mm_output_set_sends(output, $0, 1) }
    // Each output callback of 256 frames begins on time, but gets to its work 192 frames later.
    let unmuted = 48000 - 48000 % 256 + 180
    var loudest: Float = 0, captured = 0
    var stamp = AudioTimeStamp()
    stamp.mFlags = [.sampleTimeValid, .hostTimeValid]
    for began in stride(from: 0, to: 96000, by: 256) {
        let working = began + 192
        // Captured in larger blocks, so that some of it is always still on its way.
        while captured + 512 <= working {
            stamp.mSampleTime = Double(captured)
            stamp.mHostTime = Simulation.ticks(Double(captured) / rate)
            var samples = (captured ..< captured + 512).map { Float($0 < unmuted ? 0.5 : 0) }
            captured += 512
            withBuffers(&samples, channels: 1) {
                mm_capture_process(capture, $0, &stamp, Simulation.ticks(Double(captured) / rate))
            }
        }
        if working >= unmuted { mm_send_set_gain(send, 1) }
        var samples = [Float](repeating: 0, count: 256)
        stamp.mSampleTime = Double(began)
        stamp.mHostTime = Simulation.ticks(Double(began + 256) / rate)
        withBuffers(&samples, channels: 1) {
            mm_output_process(output, $0, &stamp, Simulation.ticks(Double(began) / rate))
        }
        loudest = max(loudest, peak(samples))
    }
    #expect(loudest < 0.001 && mm_send_get_stats(send).running)
}

@Test(arguments: [64, 256, 1024])
func fadesAreStillSmooth(block: Int) {
    let simulation = Simulation()
    let source = SimulatedSource(rate: 48000, block: block, signal: { _, _ in 0.5 })
    let output = SimulatedOutput(rate: 48000, block: block)
    let send = output.connect(source)
    simulation.add(source)
    simulation.add(output)
    simulation.run(1)
    output.forget()
    mm_send_set_gain(send, 0)
    simulation.run(0.2)
    #expect(output.left.last == 0 && mm_send_is_silent(send))
    // At the very least over the 2 ms that are always kept in hand.
    #expect(largestStep(output.left) < 0.5 / 90)
}

/// A device can change its streams while it is running. Reading on with the old layout would pick up another input.
@Test func buffersInAnotherLayoutAreIgnored() throws {
    let capture = try #require(mm_capture_create(48000, mm_channel(buffer: 0, offset: 0, stride: 1),
                                                 mm_channel(buffer: 0, offset: 0, stride: 1)))
    defer { mm_capture_free(capture) }
    var mono = [Float](repeating: 0.25, count: 512)
    // The picked channel is silent. The one beside it isn't.
    var stereo = (0 ..< 1024).map { Float($0 % 2) }
    var time = AudioTimeStamp()
    time.mFlags = [.sampleTimeValid, .hostTimeValid]
    withBuffers(&mono, channels: 1) { mm_capture_process(capture, $0, &time, 1) }
    #expect(mm_capture_get_stats(capture).frames == 512 && mm_capture_take_peak(capture) == 0.25)
    time.mSampleTime = 512
    withBuffers(&stereo, channels: 2) { mm_capture_process(capture, $0, &time, 2) }
    #expect(mm_capture_get_stats(capture).frames == 512 && mm_capture_take_peak(capture) == 0)

    let output = try #require(mm_output_create(48000, mm_channel(buffer: 0, offset: 0, stride: 1),
                                               mm_channel(buffer: 0, offset: 0, stride: 1), true))
    defer { mm_output_free(output) }
    withBuffers(&stereo, channels: 2) { mm_output_process(output, UnsafeMutablePointer(mutating: $0), &time, 3) }
    #expect(stereo.allSatisfy { $0 == 0 } && mm_output_get_stats(output).callbacks == 0)
}

@Test func heldCaptureDeliversNothing() {
    let simulation = Simulation()
    let source = SimulatedSource(rate: 48000, signal: { _, _ in 0.5 })
    let output = SimulatedOutput(rate: 48000)
    output.connect(source)
    simulation.add(source)
    simulation.add(output)
    simulation.run(1)
    mm_capture_hold(source.capture)
    mm_capture_hold(source.capture)
    mm_capture_release(source.capture)
    source.signal = { _, _ in -0.5 }
    let callbacks = mm_capture_get_stats(source.capture).callbacks
    simulation.run(1)
    // It is still running, so it doesn't count as stalled.
    #expect(mm_capture_get_stats(source.capture).callbacks > callbacks)
    #expect(output.left.last == 0 && output.left.allSatisfy { $0 > -0.1 })
    mm_capture_release(source.capture)
    simulation.run(0.5)
    #expect(abs((output.left.last ?? 0) + 0.5) < 0.001)
}
