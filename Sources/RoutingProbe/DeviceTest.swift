import AVFoundation
import CoreAudio
import Foundation
import MixerEngine
import MixerKernel

/// One real input to up to three real outputs, 60 dB down. It needs microphone access but no permission to capture
/// apps, and shows how routes hold up between real clocks. What the input carries is never looked at.
final class DeviceTest {
    private let input: String
    private let outputs: [String]
    private let report = Report()
    private let status = LockedStatus()
    private let system = AudioHardwareSystem.shared

    init(input: String, outputs: [String]) {
        self.input = input
        self.outputs = outputs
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
        report.check("The input and every output open", state.sources.values.allSatisfy { $0 == .running } &&
            state.outputs.values.allSatisfy { $0 == .running }, "\(state.sources) \(state.outputs)")
        await checkLatency(engine)
        await checkIndependence(engine)
        await checkLongRun(engine, minutes: minutes)
        engine.shutDown()
        report.note("\n" + (report.failures == 0 ? "Everything passed." : "\(report.failures) checks failed."))
        try report.write(to: file)
        return report.failures
    }

    private func plan(_ uids: [String]) -> RoutePlan {
        RoutePlan(
            sources: [.init(id: "input", kind: .input(uid: input, channels: .stereo(0, 1)))],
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
            func marks() -> [String] {
                others.map { uid in
                    let route = route(engine, uid)
                    return "\(route?.id ?? -1) \(route?.send.starts ?? 0) \(route?.send.dropouts ?? 0)"
                }
            }
            let before = marks()
            engine.apply(plan(others), endpoints: nil)
            await pause(2)
            let isClosed = engine.statistics(output: .device(uid: removed)) == nil
            engine.apply(plan(outputs), endpoints: nil)
            await pause(2)
            let isBack = route(engine, removed)?.send.running == true
            report.check("Closing \(name(removed)) leaves the rest alone", isClosed && isBack && marks() == before,
                         "\(before) then \(marks())")
        }
    }

    private func checkLongRun(_ engine: LiveEngine, minutes: Double) async {
        let begin = ContinuousClock.now
        let cpuBefore = cpuSeconds()
        let first = Dictionary(uniqueKeysWithValues: outputs.map { (
            $0,
            engine.statistics(output: .device(uid: $0))?.mixer
        ) })
        var watches = Dictionary(uniqueKeysWithValues: outputs.map { ($0, RouteWatch()) })
        while ContinuousClock.now - begin < .seconds(minutes * 60) {
            await pause(0.5)
            for uid in outputs {
                watches[uid]?.observe(engine.statistics(output: .device(uid: uid))?.routes)
            }
        }
        let elapsed = (ContinuousClock.now - begin) / .seconds(1)
        let cpu = (cpuSeconds() - cpuBefore) / elapsed * 100
        let microseconds = 1e6 / mm_host_ticks_per_second()
        for uid in outputs {
            let watch = watches[uid] ?? RouteWatch()
            report.check(String(format: "No interruptions on \(name(uid)) in %.0f minutes", elapsed / 60),
                         watch.interruptions == 0, "\(watch.interruptions)")
            guard let mixer = engine.statistics(output: .device(uid: uid))?.mixer, let start = first[uid] ?? nil,
                  let send = route(engine, uid)?.send else { continue }
            let callbacks = Double(max(1, mixer.callbacks - start.callbacks))
            report.note(String(format: "| Info | \(name(uid)) | %.1f ms in the mixer, drift %.1f ppm (at most %.1f), "
                    + "mixing %.1f µs on average and %.0f at worst, %.0f callbacks a second |",
                send.delay * 1000, send.drift_ppm, watch.worstDrift,
                Double(mixer.busy_ticks - start.busy_ticks) / callbacks * microseconds,
                Double(mixer.slowest_ticks) * microseconds, callbacks / elapsed))
        }
        report.note(String(format: "| Info | CPU | %.2f%% of one core |", cpu))
    }

    private func route(_ engine: LiveEngine, _ uid: String) -> OutputStatistics.Route? {
        engine.statistics(output: .device(uid: uid))?.routes.first
    }

    private func name(_ uid: String) -> String {
        (try? system.device(forUID: uid)?.name) ?? uid
    }

    private func rate(_ uid: String) -> Int {
        Int((try? system.device(forUID: uid)?.nominalSampleRate) ?? 0)
    }
}
