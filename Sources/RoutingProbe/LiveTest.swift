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
        engine.apply(plan(one, two, gains: (0.8, 0.3)), endpoints: [])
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
        engine.apply(plan(one, two, gains: (0.8, 0)), endpoints: [])
        await pause(1.5)
        checkMix("Second muted", (0.8, 0))
        engine.apply(plan(one, two, gains: (0, 0.3)), endpoints: [])
        await pause(1.5)
        checkMix("First muted", (0, 0.3))
        engine.apply(plan(one, two, gains: (0.5, 0.5), outputs: (0.5, 1)), endpoints: [])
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
            Int(engine.statistics(output: .device(uid: two))?.sends.first?.starts ?? 0)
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

    private func checkLongRun(_ engine: LiveEngine, minutes: Double) async {
        let begin = Date.now
        let cpuBefore = cpuSeconds()
        var worst = 0.0
        var checks = 0
        while Date.now.timeIntervalSince(begin) < minutes * 60 {
            await pause(5)
            worst = max(worst, abs(heard(on: one)[0] / level - 0.25), abs(heard(on: two)[1] / level - 0.5))
            checks += 1
        }
        let elapsed = max(Date.now.timeIntervalSince(begin), 1)
        let cpu = (cpuSeconds() - cpuBefore) / elapsed * 100
        let detail = String(format: "worst error %.2f%% over %d checks", worst * 100, checks)
        report.check(String(format: "Levels hold for %.0f minutes", elapsed / 60), checks > 0 && worst < 0.03, detail)
        for (label, uid) in [("first", one), ("second", two)] {
            noteStatistics(engine, label, uid)
        }
        report.note(String(format: "| Info | CPU, including the measurement | %.1f%% of one core |", cpu))
    }

    private func noteStatistics(_ engine: LiveEngine, _ label: String, _ uid: String) {
        guard let statistics = engine.statistics(output: .device(uid: uid)), let send = statistics.sends.first else {
            report.check("Statistics for the \(label) output", false, "none")
            return
        }
        let output = statistics.output
        report.check("No dropouts on the \(label) output", send.dropouts == 0, "\(send.dropouts) dropouts")
        report.note(String(format: "| Info | Delay and drift, %@ output | %.1f ms in the mixer, %.1f ppm corrected |",
                           label, send.delay * 1000, send.drift_ppm))
        let scale = 1e6 / mm_host_ticks_per_second()
        let average = Double(output.busy_ticks) / Double(max(1, output.callbacks)) * scale
        report.note(String(format: "| Info | Mixing time, %@ output | %.1f µs on average, %.1f µs at worst |",
                           label, average, Double(output.slowest_ticks) * scale))
    }

    private func checkForceQuit() async throws {
        let victim = Process()
        victim.executableURL = Bundle.main.executableURL
        victim.arguments = ["hold", "--first", one, "--second", two]
        victim.standardOutput = FileHandle.nullDevice
        try victim.run()
        await pause(5)
        try listen(mixer: victim.processIdentifier)
        await pause(2)
        let held = heard(on: one)[0]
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
            ears[uid] = try Listener(backend: backend, processes: processes, uid: uid)
        }
    }

    private func stopListening() {
        ears.values.forEach { $0.close() }
        ears = [:]
    }

    /// The level of each tone on one device.
    private func heard(on uid: String) -> [Double] {
        ears[uid]?.levels(of: tones.map(\.frequency))?.tones ?? [0, 0, 0]
    }

    /// The third app plays on the default output throughout. Everything else, everywhere, is the mix.
    private func checkMix(_ title: String, _ gains: (Double, Double)) {
        for (label, uid, expected) in [("first", one, [gains.0, 0, 0]), ("second", two, [0, gains.1, 0])] {
            let wanted = zip(expected, [0, 0, uid == standard ? 1.0 : 0]).map { ($0 + $1) * level }
            let measured = heard(on: uid)
            report.check("\(title), \(label) output", zip(measured, wanted).allSatisfy(matches), describe(measured))
        }
        guard standard != one, standard != two else { return }
        let measured = heard(on: standard)
        let passed = zip(measured, [0, 0, level]).allSatisfy(matches)
        report.check("\(title), nothing extra on the default output", passed, describe(measured))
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
