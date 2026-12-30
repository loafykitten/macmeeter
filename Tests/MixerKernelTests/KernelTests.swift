import AudioSimulation
import CoreAudio
import Foundation
import MixerKernel
import Testing

@Test func halfSendAtHalfMasterIsAQuarterOfTheSource() {
    let simulation = Simulation()
    let source = SimulatedSource(rate: 48000, signal: tone(997, 0.8))
    let output = SimulatedOutput(rate: 48000, gain: 0.5)
    output.connect(source, gain: 0.5)
    simulation.add(source)
    simulation.add(output)
    simulation.run(1)
    output.forget()
    simulation.run(1)
    let result = measure(output.left, frequency: 997, rate: 48000)
    #expect(abs(result.amplitude - 0.2) < 0.0001)
    #expect(result.residual < 0.00001)
}

@Test func eachOutputHearsOnlyItsOwnSends() {
    let simulation = Simulation()
    let first = SimulatedSource(rate: 48000, drift: 40, signal: tone(997))
    let second = SimulatedSource(rate: 44100, drift: -60, block: 441, signal: tone(1499))
    let one = SimulatedOutput(rate: 48000, drift: 25)
    let two = SimulatedOutput(rate: 96000, drift: -80, block: 256)
    let three = SimulatedOutput(rate: 44100, block: 1024)
    one.connect(first, gain: 0.8)
    two.connect(second, gain: 0.3)
    three.connect(first, gain: 0.1)
    three.connect(second, gain: 0.6)
    [first, second].forEach(simulation.add)
    [one, two, three].forEach(simulation.add)
    simulation.run(20)
    [one, two, three].forEach { $0.forget() }
    simulation.run(1)
    func level(_ output: SimulatedOutput, _ frequency: Double, _ ppm: Double) -> Double {
        // A source on a fast clock really does play sharp.
        measure(output.left, frequency: frequency * (1 + ppm / 1_000_000), rate: output.actualRate).amplitude
    }
    #expect(abs(level(one, 997, 40) - 0.4) < 0.001)
    // One tone reads as about 0.0001 of the other over a one-second window.
    #expect(level(one, 1499, -60) < 0.0005)
    #expect(level(two, 997, 40) < 0.0005)
    #expect(abs(level(two, 1499, -60) - 0.15) < 0.001)
    #expect(abs(level(three, 997, 40) - 0.05) < 0.001)
    #expect(abs(level(three, 1499, -60) - 0.3) < 0.001)
}

@Test(arguments: [(44100.0, 48000.0), (48000, 44100), (96000, 48000), (48000, 192_000), (192_000, 44100), (8000, 48000),
                  (16000, 44100)])
func resamplingBetweenDeviceRatesStaysClean(from input: Double, to rate: Double) {
    let simulation = Simulation()
    let source = SimulatedSource(rate: input, signal: tone(997))
    let output = SimulatedOutput(rate: rate)
    output.connect(source)
    simulation.add(source)
    simulation.add(output)
    simulation.run(2)
    output.forget()
    simulation.run(0.5)
    let result = measure(output.left, frequency: 997, rate: rate)
    #expect(abs(result.amplitude - 0.5) < 0.0005)
    // Noise and distortion at least 80 dB under the tone.
    #expect(result.residual < result.amplitude / 10000)
}

@Test func toneAboveTheOutputsRangeIsRemovedInsteadOfAliasing() {
    let simulation = Simulation()
    let source = SimulatedSource(rate: 96000, signal: tone(30000))
    let output = SimulatedOutput(rate: 48000)
    output.connect(source)
    simulation.add(source)
    simulation.add(output)
    simulation.run(1)
    output.forget()
    simulation.run(0.5)
    #expect(peak(output.left) < 0.0001)
}

/// Real devices differ by tens of parts per million. In these three minutes, 400 ppm slips 3,400 frames.
@Test(arguments: [-400.0, 400])
func driftNeverAccumulatesOrDropsOut(ppm: Double) {
    let simulation = Simulation()
    let source = SimulatedSource(rate: 48000, drift: ppm, jitter: 0.001, signal: tone(200))
    let output = SimulatedOutput(rate: 48000, jitter: 0.001)
    let send = output.connect(source)
    simulation.add(source)
    simulation.add(output)
    simulation.run(30)
    let early = mm_send_get_stats(send)
    for _ in 0 ..< 5 {
        output.forget()
        simulation.run(30)
        // A 200 Hz tone at 0.5 moves at most this far between samples. A click or repeat would move further.
        #expect(largestStep(output.left) < 0.0135)
    }
    let late = mm_send_get_stats(send)
    #expect(late.dropouts == 0)
    #expect(late.starts == 1)
    #expect(late.delay == early.delay)
    #expect(abs(late.drift_ppm - ppm) < 5)
    #expect(late.delay < 0.045)
}

@Test func slowAndUnevenCallbacksSettleWithoutRepeatedDropouts() {
    let simulation = Simulation()
    // Callbacks up to 15 ms late, against 5 ms blocks.
    let source = SimulatedSource(rate: 48000, drift: 100, block: 256, jitter: 0.015, signal: tone(200))
    let output = SimulatedOutput(rate: 48000, block: 256, jitter: 0.004)
    let send = output.connect(source)
    simulation.add(source)
    simulation.add(output)
    simulation.run(20)
    let settled = mm_send_get_stats(send).dropouts
    simulation.run(60)
    #expect(mm_send_get_stats(send).dropouts == settled)
}

@Test func callbacksLongerThanOneMixingBlockAreWhole() {
    let simulation = Simulation()
    let source = SimulatedSource(rate: 48000, signal: tone(200))
    let output = SimulatedOutput(rate: 48000, block: 4096)
    let send = output.connect(source)
    simulation.add(source)
    simulation.add(output)
    simulation.run(5)
    output.forget()
    simulation.run(5)
    #expect(mm_send_get_stats(send).dropouts == 0)
    #expect(largestStep(output.left) < 0.0135)
}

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

@Test func stoppingOneSourceLeavesTheOthersIntact() {
    let simulation = Simulation()
    let stays = SimulatedSource(rate: 48000, drift: 30, signal: tone(200, 0.4))
    let goes = SimulatedSource(rate: 48000, drift: -30, signal: tone(300, 0.4))
    let output = SimulatedOutput(rate: 48000)
    let kept = output.connect(stays)
    let lost = output.connect(goes)
    simulation.add(stays)
    simulation.add(goes)
    simulation.add(output)
    simulation.run(20)
    output.forget()
    simulation.remove(goes)
    simulation.run(1)
    // The end of the lost source fades. Neither source could make a larger step on its own.
    #expect(largestStep(output.left) < 0.03)
    #expect(!mm_send_get_stats(lost).running)
    output.forget()
    simulation.run(1)
    let steady = measure(output.left, frequency: 200 * 1.00003, rate: 48000)
    #expect(abs(steady.amplitude - 0.4) < 0.0001)
    #expect(steady.residual < 0.0001)
    #expect(mm_send_get_stats(kept).starts == 1)
    simulation.add(goes)
    simulation.run(1)
    #expect(mm_send_get_stats(lost).running)
    // Away for two seconds is an app that went quiet, not a dropout.
    #expect(mm_send_get_stats(lost).dropouts == 0)
    output.disconnect(lost)
    simulation.run(0.5)
    #expect(mm_send_get_stats(kept).starts == 1)
}

@Test func shortGapInTheSourceKeepsItsPlaceOnTheClock() {
    let simulation = Simulation()
    let source = SimulatedSource(rate: 48000, signal: tone(200))
    let output = SimulatedOutput(rate: 48000)
    let send = output.connect(source)
    simulation.add(source)
    simulation.add(output)
    simulation.run(2)
    source.skip(300)
    simulation.run(2)
    #expect(mm_capture_get_stats(source.capture).gaps == 1)
    #expect(mm_send_get_stats(send).starts <= 2)
    output.forget()
    simulation.run(1)
    #expect(largestStep(output.left) < 0.0135)
}

@Test func overloadsAreLimitedWithoutClippingAndReported() {
    let simulation = Simulation()
    let output = SimulatedOutput(rate: 48000)
    for _ in 0 ..< 4 {
        let source = SimulatedSource(rate: 48000, signal: tone(100, 0.7))
        output.connect(source)
        simulation.add(source)
    }
    simulation.add(output)
    simulation.run(1)
    output.forget()
    #expect(mm_output_take_peak(output.output) > 2.7)
    simulation.run(1)
    #expect(peak(output.left) <= 1)
    #expect(mm_output_get_stats(output.output).overloads > 0)
    // Hard clipping a sine 2.8 times too loud leaves a residual near 0.2.
    #expect(measure(output.left, frequency: 100, rate: 48000).residual < 0.03)
}

@Test func fullScaleSignalPassesTheLimiterUntouched() {
    let simulation = Simulation()
    let source = SimulatedSource(rate: 48000, signal: { _, channel in channel == 0 ? 1 : -1 })
    let output = SimulatedOutput(rate: 48000)
    output.connect(source)
    simulation.add(source)
    simulation.add(output)
    simulation.run(1)
    output.forget()
    simulation.run(0.1)
    #expect(output.left.allSatisfy { abs($0 - 1) < 0.000001 })
    #expect(output.right.allSatisfy { abs($0 + 1) < 0.000001 })
}

@Test func picksTheChosenChannelsOfAMultichannelInput() throws {
    let simulation = Simulation()
    // Channel n carries a constant n / 100.
    let mono = SimulatedSource(rate: 48000, channels: 18, left: 11, right: 11) { _, channel in Float(channel) / 100 }
    let stereo = SimulatedSource(rate: 48000, channels: 18, left: 4, right: 5) { _, channel in Float(channel) / 100 }
    let one = SimulatedOutput(rate: 48000)
    let two = SimulatedOutput(rate: 48000)
    one.connect(mono)
    two.connect(stereo)
    [mono, stereo].forEach(simulation.add)
    [one, two].forEach(simulation.add)
    simulation.run(1)
    #expect(try abs(#require(one.left.last) - 0.11) < 0.00001 && abs(#require(one.right.last) - 0.11) < 0.00001)
    #expect(try abs(#require(two.left.last) - 0.04) < 0.00001 && abs(#require(two.right.last) - 0.05) < 0.00001)
}

@Test func silenceAndMissingChannelsAreNotSignal() {
    let silent = SimulatedSource(rate: 48000) { _, _ in 0 }
    let simulation = Simulation()
    simulation.add(silent)
    simulation.run(0.5)
    let stats = mm_capture_get_stats(silent.capture)
    #expect(stats.callbacks > 40)
    #expect(stats.signal_callbacks == 0 && stats.last_signal_time == 0)
    silent.signal = { _, _ in 0.00001 }
    simulation.run(0.5)
    #expect(mm_capture_get_stats(silent.capture).signal_callbacks > 40)
    // A channel past the end of the buffer is refused, not read.
    let missing = SimulatedSource(rate: 48000, channels: 2, left: 7, right: 7) { _, _ in 1 }
    simulation.add(missing)
    simulation.run(0.1)
    #expect(mm_capture_get_stats(missing.capture).frames == 0)
}

@Test func badSamplesNeverReachAnOutput() {
    let simulation = Simulation()
    var count = 0
    let source = SimulatedSource(rate: 48000) { _, _ in
        count += 1
        return [Float.nan, .infinity, -.infinity, 1e30, 0.25][count % 5]
    }
    let output = SimulatedOutput(rate: 48000)
    output.connect(source)
    simulation.add(source)
    simulation.add(output)
    simulation.run(1)
    #expect(output.left.allSatisfy { $0.isFinite && abs($0) <= 1 })
}

@Test func monoAndSplitChannelOutputs() throws {
    let simulation = Simulation()
    let source = SimulatedSource(rate: 48000) { _, channel in channel == 0 ? 0.6 : 0.2 }
    simulation.add(source)
    // A device with one buffer per channel, playing through its third and fourth.
    let split = try #require(mm_output_create(48000, mm_channel(buffer: 2, offset: 0, stride: 1),
                                              mm_channel(buffer: 3, offset: 0, stride: 1), false))
    let mono = try #require(mm_output_create(48000, mm_channel(buffer: 0, offset: 0, stride: 1),
                                             mm_channel(buffer: 0, offset: 0, stride: 1), true))
    let sends = [split, mono].map { output in
        var send: OpaquePointer? = mm_send_create(source.capture, 48000)
        mm_send_set_gain(send!, 1)
        mm_output_set_gain(output, 1)
        withUnsafePointer(to: &send) { pointer in
            pointer.withMemoryRebound(to: OpaquePointer.self, capacity: 1) {
                precondition(mm_output_set_sends(output, $0, 1))
            }
        }
        return send!
    }
    var samples = [[Float]](repeating: [Float](repeating: 9, count: 512), count: 4)
    var single = [Float](repeating: 9, count: 512)
    for _ in 0 ..< 60 {
        simulation.run(512.0 / 48000)
        let now = Simulation.ticks(simulation.now)
        var time = AudioTimeStamp()
        time.mHostTime = now + UInt64(512.0 / 48000 * mm_host_ticks_per_second())
        time.mFlags = .hostTimeValid
        let list = AudioBufferList.allocate(maximumBuffers: 4)
        let storage = samples.indices.map { index in
            let buffer = UnsafeMutableBufferPointer<Float>.allocate(capacity: 512)
            _ = buffer.initialize(from: samples[index])
            list[index] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 2048, mData: buffer.baseAddress)
            return buffer
        }
        mm_output_process(split, list.unsafeMutablePointer, &time, now)
        for index in samples.indices {
            samples[index] = Array(storage[index])
            storage[index].deallocate()
        }
        free(list.unsafeMutablePointer)
        withBuffers(&single, channels: 1) { mm_output_process(mono, $0, &time, now) }
    }
    #expect(samples[0].allSatisfy { $0 == 0 } && samples[1].allSatisfy { $0 == 0 })
    #expect(abs(samples[2][511] - 0.6) < 0.0001 && abs(samples[3][511] - 0.2) < 0.0001)
    #expect(abs(single[511] - 0.4) < 0.0001)
    [split, mono].forEach { mm_output_set_sends($0, nil, 0) }
    sends.forEach(mm_send_free)
    [split, mono].forEach(mm_output_free)
}

/// Run with `swift test --sanitize=thread` to check the hand-off between threads.
@Test func routesCanChangeWhileAudioRuns() async {
    let source = SimulatedSource(rate: 48000, signal: tone(997))
    let output = SimulatedOutput(rate: 48000)
    nonisolated(unsafe) let captured = source
    nonisolated(unsafe) let played = output
    let rounds = 1500
    let writer = Task.detached {
        let simulation = Simulation()
        simulation.add(captured)
        for _ in 0 ..< rounds {
            simulation.run(512.0 / 48000)
        }
    }
    let reader = Task.detached {
        var samples = [Float](repeating: 0, count: 1024)
        for round in 0 ..< rounds {
            var time = AudioTimeStamp()
            let now = Simulation.ticks(Double(round) * 512 / 48000)
            time.mHostTime = now
            time.mFlags = .hostTimeValid
            withBuffers(&samples, channels: 2) { mm_output_process(played.output, $0, &time, now) }
        }
    }
    for round in 0 ..< 300 {
        let send = output.connect(source, gain: Float(round % 3) / 2)
        _ = mm_send_get_stats(send)
        _ = mm_output_take_peak(output.output)
        output.disconnect(send)
    }
    await writer.value
    await reader.value
    #expect(mm_output_get_stats(output.output).callbacks == UInt64(rounds))
}
