import AudioSimulation
import CoreAudio
import Foundation
import MixerKernel
import Testing

private let enabled = ProcessInfo.processInfo.environment["BENCHMARK"] != nil

/// Time the audio callbacks in a release build, with scripts/benchmark.sh. Each callback here has 5.3 ms to finish.
@Suite(.serialized, .enabled(if: enabled))
struct KernelBenchmarks {
    @Test(arguments: [(1, 48000.0, 48000.0), (16, 48000, 48000), (16, 96000, 48000), (16, 44100, 48000)])
    func mixOneOutput(sources: Int, from input: Double, to rate: Double) {
        let simulation = Simulation()
        let output = SimulatedOutput(rate: rate, block: 256)
        for index in 0 ..< sources {
            let source = SimulatedSource(rate: input, drift: Double(index) * 7, block: 256) { _, _ in 0.01 }
            output.connect(source, gain: 0.5)
            simulation.add(source)
        }
        simulation.add(output)
        simulation.run(1)
        let before = mm_output_get_stats(output.output)
        simulation.run(20)
        let after = mm_output_get_stats(output.output)
        let ticks = Double(after.busy_ticks - before.busy_ticks) / Double(after.callbacks - before.callbacks)
        report("mix-callback-\(sources)-sources-\(Int(input))-to-\(Int(rate))", ticks)
    }

    @Test func mixWhileLimiting() {
        let simulation = Simulation()
        let output = SimulatedOutput(rate: 48000, block: 256)
        for _ in 0 ..< 4 {
            let source = SimulatedSource(rate: 48000, block: 256, signal: tone(100, 0.7))
            output.connect(source)
            simulation.add(source)
        }
        simulation.add(output)
        simulation.run(1)
        let before = mm_output_get_stats(output.output)
        simulation.run(10)
        let after = mm_output_get_stats(output.output)
        let ticks = Double(after.busy_ticks - before.busy_ticks) / Double(after.callbacks - before.callbacks)
        report("mix-callback-4-sources-limiting", ticks)
    }

    @Test(arguments: [2, 18])
    func captureOneBlock(channels: Int) throws {
        let stride = UInt32(channels)
        let capture = try #require(mm_capture_create(48000, mm_channel(buffer: 0, offset: 0, stride: stride),
                                                     mm_channel(buffer: 0, offset: 1, stride: stride)))
        defer { mm_capture_free(capture) }
        var samples = (0 ..< 256 * channels).map { Float($0 % 100) / 100 }
        var total: UInt64 = 0
        let rounds = 100_000
        for round in 0 ..< rounds {
            var time = AudioTimeStamp()
            time.mSampleTime = Double(round * 256)
            time.mHostTime = Simulation.ticks(Double(round) * 256 / 48000)
            time.mFlags = [.sampleTimeValid, .hostTimeValid]
            withBuffers(&samples, channels: channels) { list in
                let start = mach_absolute_time()
                mm_capture_process(capture, list, &time, time.mHostTime)
                total += mach_absolute_time() - start
            }
        }
        report("capture-callback-\(channels)-channels", Double(total) / Double(rounds))
    }

    private func report(_ name: String, _ ticks: Double) {
        let microseconds = ticks / mm_host_ticks_per_second() * 1_000_000
        print("BENCHMARK \(name): mean \(microseconds.formatted(.number.precision(.fractionLength(3)))) µs")
    }
}
