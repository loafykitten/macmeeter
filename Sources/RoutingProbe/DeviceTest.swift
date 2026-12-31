import AVFoundation
import CoreAudio
import Foundation
import MixerEngine
import MixerKernel

/// One real input to up to three real outputs, 110 dB down. It needs microphone access but no permission to capture
/// apps, and shows how routes hold up between real clocks. What the input carries is never looked at.
final class DeviceTest {
    private let input: String
    private let outputs: [String]
    private let report = Report()
    private let status = LockedStatus()
    private let system = AudioHardwareSystem.shared
    private let labels: DeviceLabels

    init(input: String, outputs: [String]) {
        self.input = input
        self.outputs = outputs
        labels = DeviceLabels([input] + outputs)
    }

    /// Returns how many checks failed.
    func run(minutes: Double, to file: URL) async throws -> Int {
        describeSetup()
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            report.check("Microphone access", false, "denied")
            try report.write(to: file)
            return report.failures
        }
        let status = status
        let engine = LiveEngine(bufferFrames: 256) { status.set($0.status) }
        engine.apply(plan(outputs), endpoints: nil)
        await pause(4)
        let state = status.get()
        let running = state.outputs.values.count { $0 == .running }
        report.check("The input and every output open", state.sources["input"] == .running && running == outputs.count,
                     "\(running) of \(outputs.count) outputs")
        await checkLatency(engine)
        await checkIndependence(engine)
        await checkLongRun(engine, minutes: minutes)
        engine.shutDown()
        report.conclude()
        try report.write(to: file)
        return report.failures
    }

    private func plan(_ uids: [String]) -> RoutePlan {
        let layout = (try? AudioHardwareSystem.shared.device(forUID: input))?.inputChannelNames ?? []
        return RoutePlan(
            sources: [.init(id: "input", kind: .input(uid: input, channels: .stereo(0, 1), layout: layout))],
            outputs: uids.map {
                .init(
                    id: $0,
                    destination: .device(uid: $0),
                    gain: 1,
                    sends: [.init(source: "input", gain: Float(level))]
                )
            }
        )
    }

    private func describeSetup() {
        report.note("# Real device test\n")
        report.note("macOS \(ProcessInfo.processInfo.operatingSystemVersionString), \(Date.now.ISO8601Format()).")
        report.note("From \(name(input)) at \(rate(input)) Hz to:\n")
        for uid in outputs {
            report.note("- \(name(uid)) at \(rate(uid)) Hz")
        }
        report.note("\n| Result | Check | Measured |\n| --- | --- | --- |")
    }

    /// Delay follows the setting on devices that stay open.
    private func checkLatency(_ engine: LiveEngine) async {
        var delays: [Int: [Double]] = [:]
        for frames in [128, 512, 256] {
            engine.setBufferFrames(frames)
            await pause(3)
            delays[frames] = outputs.map { (route(engine, $0)?.send.delay ?? 0) * 1000 }
        }
        for (index, uid) in outputs.enumerated() {
            let values = [128, 256, 512].map { delays[$0]?[index] ?? 0 }
            let isOrdered = values[0] > 0 && values[0] < values[1] && values[1] < values[2]
            report.check("Latency setting works on \(name(uid))", isOrdered,
                         String(format: "%.1f, %.1f and %.1f ms in the mixer", values[0], values[1], values[2]))
        }
    }

    /// Closing and reopening one output leaves the others' routes exactly as they were.
    private func checkIndependence(_ engine: LiveEngine) async {
        for removed in outputs where outputs.count > 1 {
            let others = outputs.filter { $0 != removed }
            var watches = others.map { _ in RouteWatch() }
            func look() {
                for (index, uid) in others.enumerated() {
                    watches[index].observe(engine.statistics(output: .device(uid: uid)))
                }
            }
            look()
            engine.apply(plan(others), endpoints: nil)
            await pause(2)
            let isClosed = engine.statistics(output: .device(uid: removed)) == nil
            engine.apply(plan(outputs), endpoints: nil)
            await pause(2)
            let isBack = route(engine, removed)?.send.running == true
            look()
            let interruptions = watches.reduce(0) { $0 + $1.interruptions }
            report.check("Closing \(name(removed)) leaves the rest alone", isClosed && isBack && interruptions == 0,
                         "\(interruptions) interruptions")
        }
    }

    private func checkLongRun(_ engine: LiveEngine, minutes: Double) async {
        let begin = ContinuousClock.now
        let cpuBefore = cpuSeconds()
        var watches = Dictionary(uniqueKeysWithValues: outputs.map { ($0, RouteWatch()) })
        func look() {
            for uid in outputs {
                watches[uid]?.observe(engine.statistics(output: .device(uid: uid)))
            }
        }
        look()
        while ContinuousClock.now - begin < .seconds(minutes * 60) {
            await pause(0.5)
            look()
        }
        let elapsed = (ContinuousClock.now - begin) / .seconds(1)
        let cpu = (cpuSeconds() - cpuBefore) / elapsed * 100
        for uid in outputs {
            note(watches[uid] ?? RouteWatch(), on: uid, elapsed: elapsed, delay: route(engine, uid)?.send.delay ?? 0)
        }
        report.note(String(format: "| Info | CPU | %.2f%% of one core |", cpu))
    }

    private func note(_ watch: RouteWatch, on uid: String, elapsed: Double, delay: Double) {
        let captured = Double(watch.frames) / Double(max(1, rate(input)))
        report.check(String(format: "No interruptions on \(name(uid)) in %.0f minutes", elapsed / 60),
                     watch.interruptions == 0, "\(watch.interruptions)")
        report.check("The input to \(name(uid)) arrived whole", abs(captured - elapsed) < elapsed * 0.001 + 1,
                     String(format: "%.1f of %.1f seconds", captured, elapsed))
        report.check("Drift on \(name(uid)) is under \(Int(RouteWatch.driftLimit)) ppm",
                     watch.worstDrift < RouteWatch.driftLimit, String(format: "at most %.1f ppm", watch.worstDrift))
        let microseconds = 1e6 / mm_host_ticks_per_second()
        let callbacks = Double(max(1, watch.callbacks))
        report.note(String(format: "| Info | \(name(uid)) | %.1f ms in the mixer, mixing %.1f µs on average and "
                + "%.0f at worst, %.0f callbacks a second |",
            delay * 1000, Double(watch.busyTicks) / callbacks * microseconds,
            Double(watch.slowestTicks) * microseconds, callbacks / elapsed))
    }

    private func route(_ engine: LiveEngine, _ uid: String) -> OutputStatistics.Route? {
        engine.statistics(output: .device(uid: uid))?.routes.first
    }

    private func name(_ uid: String) -> String {
        labels[uid]
    }

    private func rate(_ uid: String) -> Int {
        Int((try? system.device(forUID: uid)?.nominalSampleRate) ?? 0)
    }
}
