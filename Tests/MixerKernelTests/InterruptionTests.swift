import AudioSimulation
import CoreAudio
import Foundation
import MixerKernel
import Testing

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

@Test func resumedSourceNeverReplaysWhatCameBefore() {
    // Every block size and pause shifts where reading would start.
    for (block, pause) in [(128, 0.2), (512, 0.3), (512, 1), (2048, 0.5)] {
        let simulation = Simulation()
        let source = SimulatedSource(rate: 48000, block: block, signal: { _, _ in 0.5 })
        let output = SimulatedOutput(rate: 48000, block: block)
        output.connect(source)
        simulation.add(source)
        simulation.add(output)
        simulation.run(1)
        #expect(abs((output.left.last ?? 0) - 0.5) < 0.001)
        simulation.remove(source)
        simulation.run(pause)
        output.forget()
        source.signal = { _, _ in -0.5 }
        // Back on the device's clock, as after a pause, and with that clock reset, as after a restart.
        source.skip(Int(pause * 48000))
        simulation.add(source)
        simulation.run(1)
        #expect(output.left.allSatisfy { $0 <= 0.001 })
        #expect(abs((output.left.last ?? 0) + 0.5) < 0.001)
    }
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
