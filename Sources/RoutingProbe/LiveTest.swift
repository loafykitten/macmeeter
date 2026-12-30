import AppKit
import CoreAudio
import MixerEngine
import MixerKernel

/// Two apps to two outputs with a third app left alone, checked step by step on real devices.
final class LiveTest {
    private let one: String
    private let two: String
    private let standard: String
    private let report = Report()
    private let backend = CoreAudioBackend(queue: .main)
    private let system = AudioHardwareSystem.shared
    private let status = LockedStatus()
    private var ears: [String: Listener] = [:]

    init(first: String, second: String) throws {
        one = first
        two = second
        standard = try AudioHardwareSystem.shared.defaultOutputDevice?.uid ?? ""
    }

    /// Returns how many checks failed.
    func run(minutes: Double, to file: URL) async throws -> Int {
        describeSetup()
        for tone in tones {
            try await tone.launch()
        }
        defer { tones.forEach { $0.quit() } }
        await pause(2)
        try await checkDirectPlayback("Apps play normally before mixing")

        let status = status
        let engine = LiveEngine(bufferFrames: 256) { status.set($0.status) }
        engine.apply(plan(one, two, gains: (0.8, 0.3)), endpoints: nil)
        await pause(4)
        let states = status.get().sources
        report.check("Both routes start", states.count == 2 && states.values.allSatisfy { $0 == .running }, "\(states)")
        try await checkLevels(engine)
        try await checkRelaunch(engine)
        await checkLongRun(engine, minutes: minutes)
        stopListening()
        engine.shutDown()
        try await checkDirectPlayback("Apps play normally after quitting")
        try await checkForceQuit()

        try report.check("Default output unchanged", system.defaultOutputDevice?.uid == standard, name(standard))
        report.note("\n" + (report.failures == 0 ? "Everything passed." : "\(report.failures) checks failed."))
        try report.write(to: file)
        return report.failures
    }

    // MARK: Steps

    private func describeSetup() {
        report.note("# Live audio test\n")
        report.note("macOS \(ProcessInfo.processInfo.operatingSystemVersionString), \(Date.now.ISO8601Format()).")
        report.note("First output: \(name(one)). Second: \(name(two)). Default: \(name(standard)).")
        report.note("Tones at \(decibels(level)), measured from what each process played on each device.\n")
        report.note("| Result | Check | Measured |\n| --- | --- | --- |")
    }

    /// All three tones at full level on the default output.
    private func checkDirectPlayback(_ title: String) async throws {
        try listen(mixer: nil)
        await pause(2)
        let measured = heard(on: standard)
        report.check(title, measured.allSatisfy { matches($0, level) }, describe(measured))
        stopListening()
    }

    private func checkLevels(_ engine: LiveEngine) async throws {
        try listen(mixer: getpid())
        await pause(2)
        checkMix("Both at once, each heard once", (0.8, 0.3))
        engine.apply(plan(one, two, gains: (0.8, 0)), endpoints: nil)
        await pause(1.5)
        checkMix("Second muted", (0.8, 0))
        engine.apply(plan(one, two, gains: (0, 0.3)), endpoints: nil)
        await pause(1.5)
        checkMix("First muted", (0, 0.3))
        engine.apply(plan(one, two, gains: (0.5, 0.5), outputs: (0.5, 1)), endpoints: nil)
        await pause(1.5)
        checkMix("Half send at half output is a quarter", (0.25, 0.5))
        first.pause()
        await pause(3)
        checkMix("First paused", (0, 0.5))
        first.resume()
        await pause(3)
        checkMix("First resumed", (0.25, 0.5))
    }

    private func checkRelaunch(_ engine: LiveEngine) async throws {
        func starts() -> Int {
            Int(engine.statistics(output: .device(uid: two))?.routes.first?.send.starts ?? 0)
        }
        let before = starts()
        first.quit()
        await pause(2)
        try await first.launch()
        await pause(3)
        stopListening()
        try listen(mixer: getpid())
        await pause(2)
        checkMix("First relaunched", (0.25, 0.5))
        let restarts = starts() - before
        report.check("Relaunch left the other route alone", restarts == 0, "\(restarts) restarts")
    }

    /// Listen to every sample on both channels of every device for the whole run.
    private func checkLongRun(_ engine: LiveEngine, minutes: Double) async {
        let begin = ContinuousClock.now
        let cpuBefore = cpuSeconds()
        var watches = [one: RouteWatch(), two: RouteWatch()]
        var bad: [String: Int] = [:], lost: [String: Int] = [:]
        var worstLevel = 0.0, worstResidual = 0.0
        ears.values.forEach { $0.skipToNow() }
        while ContinuousClock.now - begin < .seconds(minutes * 60) {
            await pause(0.08)
            for uid in [one, two] {
                watches[uid]?.observe(engine.statistics(output: .device(uid: uid))?.routes)
            }
            for (uid, ear) in ears {
                guard let stretches = ear.unread() else {
                    lost[uid, default: 0] += 1
                    ear.catchUp()
                    continue
                }
                let wanted = expected(on: uid, (0.25, 0.5))
                for reading in stretches.flatMap(\.self) {
                    let error = zip(reading.tones, wanted).map { abs($0 - $1) }.max() ?? 0
                    worstLevel = max(worstLevel, error / level)
                    worstResidual = max(worstResidual, reading.residual / level)
                    if !reading.matches(wanted) { bad[uid, default: 0] += 1 }
                }
            }
        }
        let elapsed = (ContinuousClock.now - begin) / .seconds(1)
        let cpu = (cpuSeconds() - cpuBefore) / elapsed * 100
        for (uid, ear) in ears.sorted(by: { $0.key < $1.key }) {
            let coverage = ear.coverage
            // The last stretch may still be filling up.
            let isWhole = coverage.seconds > elapsed - 1 && lost[uid] == nil && coverage.gaps == 0
            report.check("All of \(name(uid)) was measured", isWhole,
                         String(
                             format: "%.1f of %.1f seconds, %d breaks, lost track %d times",
                             coverage.seconds,
                             elapsed,
                             coverage.gaps,
                             lost[uid] ?? 0
                         ))
            report.check(String(format: "\(name(uid)) is clean and level for %.0f minutes", elapsed / 60),
                         bad[uid] == nil && coverage.seconds > 0, "\(bad[uid] ?? 0) bad stretches")
        }
        report.note(String(format: "| Info | Worst of the run | level off by %.2f%%, residual %.3f%% |",
                           worstLevel * 100, worstResidual * 100))
        checkRoutes(engine, watches)
        report.note(String(format: "| Info | CPU, including the measurement | %.1f%% of one core |", cpu))
    }

    private func checkRoutes(_ engine: LiveEngine, _ watches: [String: RouteWatch]) {
        for (label, uid) in [("first", one), ("second", two)] {
            let watch = watches[uid] ?? RouteWatch()
            report.check("No interruptions on the \(label) output", watch.interruptions == 0, "\(watch.interruptions)")
            report.check("Drift on the \(label) output is believable", watch.worstDrift < 500,
                         String(format: "at most %.1f ppm", watch.worstDrift))
            noteStatistics(engine, label, uid)
        }
    }

    private func noteStatistics(_ engine: LiveEngine, _ label: String, _ uid: String) {
        guard let statistics = engine.statistics(output: .device(uid: uid)), let route = statistics.routes.first else {
            report.check("Statistics for the \(label) output", false, "none")
            return
        }
        let mixer = statistics.mixer
        report.note(String(
            format: "| Info | Delay in the mixer, %@ output | %.1f ms |",
            label,
            route.send.delay * 1000
        ))
        let scale = 1e6 / mm_host_ticks_per_second()
        let average = Double(mixer.busy_ticks) / Double(max(1, mixer.callbacks)) * scale
        report.note(String(format: "| Info | Mixing time, %@ output | %.1f µs on average, %.1f µs at worst |",
                           label, average, Double(mixer.slowest_ticks) * scale))
    }

    private func checkForceQuit() async throws {
        let victim = Process()
        victim.executableURL = Bundle.main.executableURL
        victim.arguments = ["hold", "--first", one, "--second", two]
        victim.standardOutput = FileHandle.nullDevice
        try victim.run()
        // Whatever happens next, don't leave a second mixer running.
        defer {
            if victim.isRunning { kill(victim.processIdentifier, SIGKILL) }
            victim.waitUntilExit()
        }
        await pause(5)
        try listen(mixer: victim.processIdentifier)
        await pause(2)
        let held = heard(on: one, wanted: expected(on: one, (0.5, 0.5)))[0]
        report.check("A second mixer process takes over", matches(held, level * 0.5), decibels(held))
        kill(victim.processIdentifier, SIGKILL)
        stopListening()
        await pause(1)
        try await checkDirectPlayback("Apps play normally after a force quit")
    }

    // MARK: Measuring

    private func listen(mixer: pid_t?) throws {
        var processes = Set(tones.compactMap(\.process))
        if let mixer, let process = try system.process(for: mixer) { processes.insert(process.id) }
        for uid in Set([one, two, standard]) {
            ears[uid] = try Listener(
                backend: backend,
                processes: processes,
                uid: uid,
                frequencies: tones.map(\.frequency)
            )
        }
    }

    private func stopListening() {
        ears.values.forEach { $0.close() }
        ears = [:]
    }

    /// The level of each tone on one device, on whichever channel is further from `wanted`.
    private func heard(on uid: String, wanted: [Double]? = nil) -> [Double] {
        guard let readings = ears[uid]?.latest() else { return [0, 0, 0] }
        let wanted = wanted ?? expected(on: uid, nil)
        func error(_ reading: Reading) -> Double {
            zip(reading.tones, wanted).map { abs($0 - $1) }.max() ?? 0
        }
        return readings.max { error($0) < error($1) }?.tones ?? [0, 0, 0]
    }

    /// The third app plays on the default output throughout. Everything else, everywhere, is the mix. With no mix,
    /// all three play there.
    private func expected(on uid: String, _ gains: (Double, Double)?) -> [Double] {
        let direct = uid == standard ? 1.0 : 0
        guard let gains else { return [direct, direct, direct].map { $0 * level } }
        return [uid == one ? gains.0 : 0, uid == two ? gains.1 : 0, direct].map { $0 * level }
    }

    private func checkMix(_ title: String, _ gains: (Double, Double)) {
        for uid in Set([one, two, standard]).sorted() {
            let wanted = expected(on: uid, gains)
            let measured = heard(on: uid, wanted: wanted)
            report.check("\(title), on \(name(uid))", zip(measured, wanted).allSatisfy(matches), describe(measured))
        }
    }

    private func matches(_ measured: Double, _ expected: Double) -> Bool {
        abs(measured - expected) < level * 0.03
    }

    private func describe(_ levels: [Double]) -> String {
        zip(tones, levels).map { "\(Int($0.frequency)) Hz \(decibels($1))" }.joined(separator: ", ")
    }

    private func name(_ uid: String) -> String {
        (try? system.device(forUID: uid)?.name) ?? uid
    }
}

final nonisolated class LockedStatus: @unchecked Sendable {
    private let lock = NSLock()
    private var status = EngineStatus()

    func set(_ new: EngineStatus) {
        lock.withLock { status = new }
    }

    func get() -> EngineStatus {
        lock.withLock { status }
    }
}

func cpuSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    let microseconds = usage.ru_utime.tv_usec + usage.ru_stime.tv_usec
    return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(microseconds) / 1e6
}
