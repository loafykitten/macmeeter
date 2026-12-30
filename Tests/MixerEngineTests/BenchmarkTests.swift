import AudioSimulation
import CoreAudio
import Foundation
@testable import MixerEngine
import Testing

private let enabled = ProcessInfo.processInfo.environment["BENCHMARK"] != nil

/// Time engine housekeeping and process lookup in a release build, with scripts/benchmark.sh.
@Suite(.serialized, .enabled(if: enabled))
struct EngineBenchmarks {
    private struct EngineRig {
        let mac: SimulatedMac
        let engine: MixerEngine
        let plan: RoutePlan
    }

    @Test func idleReconcile() {
        let rig = Self.busyRig(apps: 21)
        // Advance past the 0.9 s threshold on every iteration without running simulated audio callbacks.
        var times: [Double] = []
        times.reserveCapacity(500)
        for _ in 0 ..< 500 {
            rig.engine.reconciledAt = rig.mac.now - 1
            let start = ContinuousClock.now
            rig.engine.tick()
            times.append((ContinuousClock.now - start).microseconds)
        }
        report("engine-idle-reconcile-21-apps", times)
    }

    @Test func waitingTick() {
        let rig = Self.busyRig(apps: 16, silentApps: 4)
        rig.engine.reconciledAt = rig.mac.now
        var times: [Double] = []
        times.reserveCapacity(5000)
        for _ in 0 ..< 5000 {
            let start = ContinuousClock.now
            rig.engine.tick()
            _ = rig.engine.tickInterval
            times.append((ContinuousClock.now - start).microseconds)
        }
        report("engine-waiting-tick-16-apps", times)
    }

    @Test func applyLevelChange() {
        let rig = Self.busyRig(apps: 21)
        let plan = rig.plan
        var alt = plan
        var outputs = plan.outputs
        if let first = outputs.first {
            var sends = first.sends
            sends[0] = RoutePlan.Send(source: sends[0].source, gain: 0.42)
            outputs[0] = RoutePlan.Output(id: first.id, destination: first.destination, gain: first.gain,
                                          excluded: first.excluded, sends: sends)
            alt = RoutePlan(sources: plan.sources, outputs: outputs)
        }
        var times: [Double] = []
        times.reserveCapacity(2000)
        for step in 0 ..< 2000 {
            let next = step.isMultiple(of: 2) ? alt : plan
            let start = ContinuousClock.now
            rig.engine.apply(next)
            times.append((ContinuousClock.now - start).microseconds)
        }
        report("engine-apply-level-21-apps", times)
    }

    @Test func processDirectoryRead() {
        let directory = ProcessDirectory()
        _ = directory.read()
        var times: [Double] = []
        times.reserveCapacity(100)
        for _ in 0 ..< 100 {
            let start = ContinuousClock.now
            _ = directory.read()
            times.append((ContinuousClock.now - start).microseconds)
        }
        report("process-directory-read", times)
    }

    @Test func processDirectoryUnidentifiedLookup() {
        let selfPID = getpid()
        var times: [Double] = []
        times.reserveCapacity(2000)
        for _ in 0 ..< 2000 {
            let start = ContinuousClock.now
            _ = ProcessDirectory.app(for: selfPID)
            times.append((ContinuousClock.now - start).microseconds)
        }
        report("process-directory-app-lookup", times)
    }

    private static func busyRig(apps count: Int, silentApps: Int = 0) -> EngineRig {
        let mac = SimulatedMac()
        mac.outputDevices = [desk: .init(), room: .init(), headset: .init(), stream: .init()]
        mac.inputDevices = ["mic": .init(signal: { _, _ in 0.1 }), "line": .init(signal: { _, _ in 0.1 })]
        var sources: [RoutePlan.Source] = [input("mic"), input("line")]
        var deskSends: [String: Float] = [:]
        var streamSends: [String: Float] = ["mic": 1]
        for index in 0 ..< count {
            let id = "app.\(index)"
            let silent = index < silentApps
            let appInfo = SimulatedMac.App(id, signal: silent ? { _, _ in 0 } : { _, _ in 0.1 })
            appInfo.isPlaying = !silent
            mac.apps[AudioObjectID(100 + index)] = appInfo
            sources.append(app(id))
            deskSends[id] = 0.8
            streamSends[id] = 0.5
        }
        let plan = RoutePlan(sources: sources, outputs: [
            output(desk, deskSends),
            output(room, [:]),
            output(headset, [:]),
            output(stream, streamSends)
        ])
        let engine = MixerEngine(backend: mac)
        engine.apply(plan)
        mac.wait(0.2)
        engine.tick()
        return EngineRig(mac: mac, engine: engine, plan: plan)
    }

    private func report(_ name: String, _ times: [Double]) {
        let sorted = times.sorted()
        let median = sorted[sorted.count / 2]
        let p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        print("BENCHMARK \(name): median \(median.formatted(.number.precision(.fractionLength(3)))) µs, "
            + "p95 \(p95.formatted(.number.precision(.fractionLength(3)))) µs, n \(times.count)")
    }
}

private extension Duration {
    var microseconds: Double {
        Double(components.seconds) * 1_000_000 + Double(components.attoseconds) / 1e12
    }
}
