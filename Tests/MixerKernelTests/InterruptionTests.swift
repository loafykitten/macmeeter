import AudioSimulation
import CoreAudio
import Foundation
import MixerKernel
import Testing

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

/// Some sources stop their own clock while they pause, some keep counting, and some start over.
@Test(arguments: ["stopped", "kept counting", "started over"], [0.005, 0.02, 0.05, 0.1, 0.15, 0.2, 0.3, 1])
func resumedSourceNeverReplaysWhatCameBefore(clock: String, pause: Double) {
    for block in [128, 512, 2048] {
        let simulation = Simulation()
        // Positive before the pause and negative after, so there is no mistaking one for the other.
        let source = SimulatedSource(rate: 48000, block: block, signal: { _, _ in 0.5 })
        let output = SimulatedOutput(rate: 48000, block: block)
        output.connect(source)
        simulation.add(source)
        simulation.add(output)
        simulation.run(1)
        let heard = output.left.count
        simulation.remove(source)
        simulation.run(pause)
        source.signal = { _, _ in -0.5 }
        if clock == "kept counting" { source.skip(Int(pause * 48000)) }
        if clock == "started over" { source.resetClock() }
        simulation.add(source)
        simulation.run(1)
        #expect(abs((output.left.last ?? 0) + 0.5) < 0.001)
        // The end of the old sound may still play out. Once it has stopped, it must not come back. The step from
        // silence
        // to the new sound rings, but that changes sign with every sample. Old sound stays positive.
        let after = output.left[heard...]
        guard let quiet = after.firstIndex(where: { abs($0) < 0.0001 }) else { continue }
        var run = 0, longest = 0
        for sample in after[quiet...] {
            run = sample > 0.001 ? run + 1 : 0
            longest = max(longest, run)
        }
        #expect(longest <= 3, "\(clock), \(pause) s, \(block) frames")
    }
}

/// A device can be suspended for a while and then carry on. What it was about to play belongs to a mix that may be
/// gone.
@Test(arguments: ["stopped", "kept counting", "started over"], [0.1, 0.4, 5])
func resumedOutputPlaysNothingFromBefore(clock: String, pause: Double) {
    for change in ["send removed", "send muted", "output muted"] {
        let simulation = Simulation()
        // Loud enough for the limiter to be working too.
        let source = SimulatedSource(rate: 48000, signal: { _, _ in 1.5 })
        let output = SimulatedOutput(rate: 48000)
        let send = output.connect(source)
        simulation.add(source)
        simulation.add(output)
        simulation.run(1)
        #expect(output.left.last ?? 0 > 0.9)
        output.forget()
        simulation.remove(output)
        switch change {
        case "send removed": output.disconnect(send)
        case "send muted": mm_send_set_gain(send, 0)
        default: mm_output_set_gain(output.output, 0)
        }
        simulation.run(pause)
        if clock == "kept counting" { output.skip(Int(pause * 48000)) }
        if clock == "started over" { output.resetClock() }
        simulation.add(output)
        simulation.run(0.5)
        #expect(output.left.count > 4096)
        #expect(output.left.allSatisfy { $0 == 0 }, "\(change), \(clock), \(pause) s")
        #expect(!mm_output_get_stats(output.output).is_limiting)
    }
}

/// As when the Mac sleeps. Both clocks stop together, so the send can't tell by comparing them.
@Test(arguments: ["stopped", "kept counting", "started over"], [0.045, 0.05, 0.06, 0.1, 0.4, 5])
func soundFromBeforeSleepingIsNotHeardAfterwards(clock: String, pause: Double) {
    for (sourceFirst, block) in [(true, 256), (false, 256), (true, 1024), (false, 64)] {
        for isMuted in [false, true] {
            let simulation = Simulation()
            // Positive before and negative after, so there is no mistaking one for the other.
            let source = SimulatedSource(rate: 48000, block: block, signal: { _, _ in 0.5 })
            let output = SimulatedOutput(rate: 48000, block: block)
            let send = output.connect(source)
            simulation.add(source)
            simulation.add(output)
            simulation.run(1)
            output.forget()
            simulation.remove(source)
            simulation.remove(output)
            if isMuted { mm_send_set_gain(send, 0) }
            source.signal = { _, _ in -0.5 }
            simulation.run(pause)
            for device in [source, output] as [SimulatedDevice] {
                if clock == "kept counting" { device.skip(Int(pause * 48000)) }
                if clock == "started over" { device.resetClock() }
            }
            simulation.add(sourceFirst ? source : output)
            simulation.run(0.003)
            simulation.add(sourceFirst ? output : source)
            simulation.run(1)
            let end: Float = isMuted ? 0 : -0.5
            #expect(abs((output.left.last ?? 1) - end) < 0.001)
            // The step from silence to the new sound rings, but changes sign with every sample. Old sound stays
            // positive.
            var run = 0, longest = 0
            for sample in output.left {
                run = sample > 0.001 ? run + 1 : 0
                longest = max(longest, run)
            }
            #expect(longest <= 3, "\(clock), \(pause) s, source first \(sourceFirst), muted \(isMuted), \(block)")
            if isMuted { #expect(output.left.allSatisfy { $0 == 0 }) }
            // Sleeping isn't a dropout, so it mustn't add delay.
            #expect(mm_send_get_stats(send).dropouts == 0 && mm_send_get_stats(send).starts <= 2)
        }
    }
}

@Test func skippedOutputCallbacksAreCounted() {
    let simulation = Simulation()
    let output = SimulatedOutput(rate: 48000, block: 64)
    simulation.add(output)
    simulation.run(1)
    #expect(mm_output_get_stats(output.output).gaps == 0)
    output.skip(64)
    simulation.run(1)
    #expect(mm_output_get_stats(output.output).gaps == 1)
}

/// As after a stall, or on waking. It says nothing about the callbacks to come.
@Test(arguments: [(48000.0, 3.0), (192_000, 0.35), (192_000, 3), (16000, 1)])
func oneVeryLateCallbackDoesNotSilenceWhatOpensNext(rate: Double, late: Double) throws {
    let channel = mm_channel(buffer: 0, offset: 0, stride: 1)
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
    mm_send_set_gain(send, 1)
    var heardAt: Double?
    for block in 0 ..< Int(2 * rate / 512) {
        let time = Double(block * 512) / rate
        var stamp = AudioTimeStamp()
        stamp.mFlags = [.sampleTimeValid, .hostTimeValid]
        stamp.mSampleTime = Double(block * 512)
        // The very first is stamped as if it had been captured long ago.
        stamp.mHostTime = Simulation.ticks(block == 0 ? time - late : time)
        var samples = [Float](repeating: 0.5, count: 512)
        let now = Simulation.ticks(time + 512 / rate)
        withBuffers(&samples, channels: 1) { mm_capture_process(capture, $0, &stamp, now) }
        stamp.mHostTime = Simulation.ticks(time + 1024 / rate)
        withBuffers(&samples, channels: 1) { mm_output_process(output, $0, &stamp, now) }
        if heardAt == nil, peak(samples) > 0.4 { heardAt = time }
    }
    #expect(try #require(heardAt) < 0.45)
}

/// Some inputs deliver everything well after it was recorded, and one block can come late on any of them.
@Test(arguments: [(0.0, 0.105), (0, 0.128), (0, 0.17), (0, 0.6), (0.05, 0.05), (0.13, 0.13), (0.17, 0.17), (0.3, 0.3)],
      [128, 512])
func lateInputsStartOnceAndStay(late: (always: Double, once: Double), block: Int) throws {
    let rate = 48000.0
    for lateBlock in [40, 41, 42, 44, 48] {
        let channel = mm_channel(buffer: 0, offset: 0, stride: 1)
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
        var delivered = 0, loudest: Float = 0
        for step in 0 ..< Int(4 * rate) / block {
            let now = Double((step + 1) * block) / rate
            if step == 40 { mm_send_set_gain(send, 1) }
            var stamp = AudioTimeStamp()
            stamp.mFlags = [.sampleTimeValid, .hostTimeValid]
            // Blocks arrive in order, so one that is late holds up those behind it.
            while true {
                let ready = Double((delivered + 1) * block) / rate + (delivered == lateBlock ? late.once : late.always)
                guard ready <= now + 1e-9 else { break }
                stamp.mSampleTime = Double(delivered * block)
                stamp.mHostTime = Simulation.ticks(Double(delivered * block) / rate)
                var samples = [Float](repeating: 0.5, count: block)
                withBuffers(&samples, channels: 1) { mm_capture_process(capture, $0, &stamp, Simulation.ticks(now)) }
                delivered += 1
            }
            stamp.mSampleTime = Double(step * block)
            stamp.mHostTime = Simulation.ticks(now + Double(block) / rate)
            var samples = [Float](repeating: 0, count: block)
            withBuffers(&samples, channels: 1) { mm_output_process(output, $0, &stamp, Simulation.ticks(now)) }
            loudest = max(loudest, peak(samples))
        }
        let stats = mm_send_get_stats(send)
        #expect(loudest > 0.49 && stats.running, "block \(lateBlock)")
        // One block that keeps everyone waiting can be heard to drop out, but only that once.
        #expect(stats.starts <= (late.once > late.always ? 2 : 1), "\(stats.starts) starts, block \(lateBlock)")
        #expect(stats.delay < late.always + 0.06 + Double(block) * 4 / rate, "\(stats.delay) s, block \(lateBlock)")
    }
}

/// Run with `--sanitize=thread`. Frames say where they belong, so a read that mixes old and new gives itself away.
@Test func readersNeverSeeHistoryChange() async throws {
    let capture = try #require(mm_capture_create(48000, mm_channel(buffer: 0, offset: 0, stride: 2),
                                                 mm_channel(buffer: 0, offset: 1, stride: 2)))
    nonisolated(unsafe) let shared = capture
    let blocks = 6000
    let writer = Task.detached {
        var samples = [Float](repeating: 0, count: 1024)
        for block in 0 ..< blocks {
            for index in 0 ..< 512 {
                let position = block * 512 + index
                samples[index * 2] = Float(position % 4096) / 4096
                samples[index * 2 + 1] = Float(position / 4096) / 4096
            }
            var time = AudioTimeStamp()
            time.mSampleTime = Double(block * 512)
            time.mHostTime = Simulation.ticks(Double(block) * 512 / 48000)
            time.mFlags = [.sampleTimeValid, .hostTimeValid]
            withBuffers(&samples, channels: 2) { mm_capture_process(shared, $0, &time, time.mHostTime) }
        }
    }
    var left = [Float](repeating: 0, count: 4096), right = left
    var whole = 0, dropped = 0, wrong = 0
    while mm_capture_get_stats(capture).frames < UInt64(blocks * 512) {
        let written = mm_capture_get_stats(capture).frames
        // Right at the edge of what is kept, where the writer is about to be.
        guard written > 65536 else { continue }
        let from = written - 65536 + 256
        guard mm_capture_read(capture, from, &left, &right, 4096) else {
            dropped += 1
            continue
        }
        whole += 1
        for index in 0 ..< 4096 {
            let position = Int(from) + index
            if left[index] != Float(position % 4096) / 4096 || right[index] != Float(position / 4096) /
                4096 { wrong += 1 }
        }
    }
    await writer.value
    #expect(wrong == 0 && dropped > 0, "whole \(whole), dropped \(dropped)")
    mm_capture_free(capture)
}

@Test func readerHeldUpForTooLongDropsToSilence() {
    let source = SimulatedSource(rate: 48000, signal: { _, _ in 0.5 })
    let simulation = Simulation()
    simulation.add(source)
    simulation.run(1)
    var left = [Float](repeating: 0, count: 512), right = left
    let written = mm_capture_get_stats(source.capture).frames
    #expect(mm_capture_read(source.capture, written - 512, &left, &right, 512))
    #expect(mm_capture_read(source.capture, 0, &left, &right, 512))
    simulation.run(1)
    // The first second has been written over.
    #expect(!mm_capture_read(source.capture, 0, &left, &right, 512))
}

@Test(arguments: [44100.0, 48000, 96000, 192_000])
func limiterLetsGoAfterAnOverload(rate: Double) {
    let simulation = Simulation()
    let output = SimulatedOutput(rate: rate)
    let source = SimulatedSource(rate: rate, signal: tone(100, 1))
    let extra = SimulatedSource(rate: rate, signal: tone(100, 1))
    output.connect(source)
    let send = output.connect(extra)
    [source, extra].forEach(simulation.add)
    simulation.add(output)
    simulation.run(1)
    #expect(mm_output_get_stats(output.output).is_limiting)
    mm_send_set_gain(send, 0)
    simulation.run(3)
    #expect(!mm_output_get_stats(output.output).is_limiting)
}

@Test func anyNumberOfSampleRatesWorks() {
    let source = SimulatedSource(rate: 192_000) { _, _ in 0 }
    for step in 0 ..< 80 {
        let send = mm_send_create(source.capture, 44100 + Double(step) * 100)
        #expect(send != nil)
        mm_send_free(send)
    }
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
