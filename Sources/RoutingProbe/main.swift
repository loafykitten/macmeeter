import AppKit
import CoreAudio
import MixerEngine
import MixerKernel

// The live audio test: two apps, two outputs, one bystander, real devices. Run it with scripts/live-test.sh.
//
//   list                                     show devices and audio apps, without opening anything
//   run --minutes N --first UID --second UID --report FILE
//   hold --first UID --second UID            mix until killed, for the force-quit check

let arguments = CommandLine.arguments
func option(_ name: String) -> String? {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
    return arguments[index + 1]
}

func pause(_ seconds: Double) async {
    try? await Task.sleep(for: .seconds(seconds))
}

let level = 0.001 // 60 dB under full scale
let folder = Bundle.main.bundleURL.deletingLastPathComponent()
let first = ToneApp(name: "ToneOne", frequency: 997, level: level, folder: folder)
let second = ToneApp(name: "ToneTwo", frequency: 1499, level: level, folder: folder)
let bystander = ToneApp(name: "ToneThree", frequency: 2203, level: level, folder: folder)
let tones = [first, second, bystander]

func plan(_ one: String, _ two: String, gains: (Float, Float), masters: (Float, Float) = (1, 1)) -> RoutePlan {
    RoutePlan(
        sources: [first, second].map { .init(id: $0.bundleID, kind: .app(bundleID: $0.bundleID, everyCopy: false)) },
        outputs: [
            .init(id: "one", destination: .device(uid: one), gain: masters.0, sends: [.init(source: first.bundleID, gain: gains.0)]),
            .init(id: "two", destination: .device(uid: two), gain: masters.1, sends: [.init(source: second.bundleID, gain: gains.1)])
        ]
    )
}

func list() {
    for device in (try? AudioHardwareSystem.shared.devices) ?? [] {
        let outputs = ((try? device.outputStreamConfiguration) ?? []).map(\.mNumberChannels)
        guard !outputs.isEmpty, let uid = try? device.uid, let name = try? device.name else { continue }
        print("\(uid)\t\(name)\t\((try? device.nominalSampleRate) ?? 0) Hz")
    }
    print()
    for process in ProcessDirectory().read().sorted(by: { $0.app.name < $1.app.name }) {
        print("\(process.app.bundleID)\t\(process.app.name)\(process.isPlaying ? "\tplaying" : "")")
    }
}

func hold(_ one: String, _ two: String) async {
    let engine = LiveEngine(bufferFrames: 256) { print($0.status) }
    engine.apply(plan(one, two, gains: (0.5, 0.5)), endpoints: [])
    while true {
        await pause(60)
    }
}

func run(_ one: String, _ two: String, minutes: Double, to file: URL) async throws -> Int {
    let report = Report()
    let backend = CoreAudioBackend(queue: .main)
    let system = AudioHardwareSystem.shared
    let standard = try system.defaultOutputDevice?.uid ?? ""
    let frequencies = tones.map(\.frequency)
    func name(_ uid: String) -> String {
        (try? system.device(forUID: uid)?.name) ?? uid
    }

    report.note("# Live audio test\n")
    report.note("macOS \(ProcessInfo.processInfo.operatingSystemVersionString), \(Date.now.ISO8601Format()).")
    report.note("First output: \(name(one)). Second output: \(name(two)). Default output: \(name(standard)).")
    report.note("Tones at \(decibels(level)), measured from what each process played on each device.\n")
    report.note("| Result | Check | Measured |\n| --- | --- | --- |")

    for tone in tones {
        try await tone.launch()
    }
    defer { tones.forEach { $0.quit() } }
    await pause(2)

    func listeners(mixer: AudioObjectID?) throws -> [String: Listener] {
        let processes = Set(tones.compactMap(\.process) + [mixer].compactMap(\.self))
        return try Dictionary(uniqueKeysWithValues: Set([one, two, standard]).map { uid in
            try (uid, Listener(backend: backend, processes: processes, uid: uid))
        })
    }
    func heard(_ listeners: [String: Listener], _ uid: String) -> [Double] {
        listeners[uid]?.levels(of: frequencies)?.tones ?? [0, 0, 0]
    }
    func matches(_ measured: Double, _ expected: Double) -> Bool {
        abs(measured - expected) < level * 0.03
    }
    func describe(_ levels: [Double]) -> String {
        zip(frequencies, levels).map { "\(Int($0)) Hz \(decibels($1))" }.joined(separator: ", ")
    }

    // Before mixing, all three play on the default output. This also proves the measurement works.
    var ears = try listeners(mixer: nil)
    await pause(2)
    let before = heard(ears, standard)
    report.check("Apps play normally before mixing", before.allSatisfy { matches($0, level) }, describe(before))
    ears.values.forEach { $0.close() }

    let states = LockedStatus()
    let engine = LiveEngine(bufferFrames: 256) { states.set($0.status) }
    engine.apply(plan(one, two, gains: (0.8, 0.3)), endpoints: [])
    await pause(4)
    report.check("Both routes start", states.get().sources.values.allSatisfy { $0 == .running }, "\(states.get().sources)")
    ears = try listeners(mixer: system.process(for: getpid())?.id)
    await pause(2)

    /// On the default output, the bystander plays as well. Everywhere else, only the mix does.
    func verify(_ name: String, _ gains: (Double, Double)) {
        for (uid, expected) in [(one, [gains.0, 0, 0]), (two, [0, gains.1, 0])] {
            let measured = heard(ears, uid)
            let wanted = zip(expected, [0, 0, uid == standard ? 1.0 : 0]).map { ($0 + $1) * level }
            report.check("\(name), \(uid == one ? "first" : "second") output", zip(measured, wanted).allSatisfy(matches), describe(measured))
        }
        if standard != one, standard != two {
            let measured = heard(ears, standard)
            report.check("\(name), nothing extra on the default output", zip(measured, [0, 0, level]).allSatisfy(matches), describe(measured))
        }
    }
    verify("Both at once, each heard once", (0.8, 0.3))
    engine.apply(plan(one, two, gains: (0.8, 0)), endpoints: [])
    await pause(1.5)
    verify("Second muted", (0.8, 0))
    engine.apply(plan(one, two, gains: (0, 0.3)), endpoints: [])
    await pause(1.5)
    verify("First muted", (0, 0.3))
    engine.apply(plan(one, two, gains: (0.5, 0.5), masters: (0.5, 1)), endpoints: [])
    await pause(1.5)
    verify("Half send at half master is a quarter", (0.25, 0.5))

    first.pause()
    await pause(3)
    verify("First paused", (0, 0.5))
    first.resume()
    await pause(3)
    verify("First resumed", (0.25, 0.5))

    let starts = engine.statistics(output: .device(uid: two))?.sends.first?.starts ?? 0
    first.quit()
    await pause(2)
    try await first.launch()
    await pause(3)
    ears.values.forEach { $0.close() }
    ears = try listeners(mixer: system.process(for: getpid())?.id)
    await pause(2)
    verify("First relaunched", (0.25, 0.5))
    report.check("Relaunch left the other route alone", engine.statistics(output: .device(uid: two))?.sends.first?.starts == starts,
                 "restarts: \((engine.statistics(output: .device(uid: two))?.sends.first?.starts ?? 0) - starts)")

    // The long run.
    let begin = Date.now
    let usage = cpuSeconds()
    var worst = 0.0
    var samples = 0
    while Date.now.timeIntervalSince(begin) < minutes * 60 {
        await pause(5)
        for (uid, index, expected) in [(one, 0, 0.25), (two, 1, 0.5)] {
            worst = max(worst, abs(heard(ears, uid)[index] / level - expected))
        }
        samples += 1
    }
    let elapsed = Date.now.timeIntervalSince(begin)
    let cpu = (cpuSeconds() - usage) / elapsed * 100
    report.check("Levels hold for \(Int(elapsed / 60)) minutes", worst < 0.03, String(format: "worst error %.2f%% over %d checks", worst * 100, samples))
    for (label, uid) in [("first", one), ("second", two)] {
        guard let statistics = engine.statistics(output: .device(uid: uid)), let send = statistics.sends.first else { continue }
        report.check("No dropouts on the \(label) output", send.dropouts == 0, "\(send.dropouts) dropouts")
        report.note(String(format: "| Info | Delay and drift, %@ output | %.1f ms in the mixer, %.1f ppm corrected |", label, send.delay * 1000, send.drift_ppm))
        let ticks = mm_host_ticks_per_second()
        report.note(String(format: "| Info | Mixing time, %@ output | %.1f µs on average, %.1f µs at worst |", label,
                           Double(statistics.output.busy_ticks) / Double(max(1, statistics.output.callbacks)) / ticks * 1e6,
                           Double(statistics.output.slowest_ticks) / ticks * 1e6))
    }
    report.note(String(format: "| Info | CPU, including the measurement | %.1f%% of one core |", cpu))

    // Leaving normally.
    ears.values.forEach { $0.close() }
    engine.shutDown()
    ears = try listeners(mixer: nil)
    await pause(2)
    let after = heard(ears, standard)
    report.check("Apps play normally after quitting", after.allSatisfy { matches($0, level) }, describe(after))
    ears.values.forEach { $0.close() }

    // Being killed.
    let victim = Process()
    victim.executableURL = Bundle.main.executableURL
    victim.arguments = ["hold", "--first", one, "--second", two]
    victim.standardOutput = FileHandle.nullDevice
    try victim.run()
    await pause(5)
    ears = try listeners(mixer: system.process(for: victim.processIdentifier)?.id)
    await pause(2)
    let held = heard(ears, one)[0]
    report.check("A second mixer process takes over", matches(held, level * 0.5), decibels(held))
    kill(victim.processIdentifier, SIGKILL)
    await pause(3)
    let recovered = heard(ears, standard)
    report.check("Apps play normally after a force quit", recovered.allSatisfy { matches($0, level) }, describe(recovered))
    ears.values.forEach { $0.close() }

    let unchanged = try system.defaultOutputDevice?.uid == standard
    report.check("Default output unchanged", unchanged, name(standard))
    report.note("\n\(report.failures == 0 ? "Everything passed." : "\(report.failures) checks failed.")")
    try report.write(to: file)
    return report.failures
}

nonisolated final class LockedStatus: @unchecked Sendable {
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
    return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
}

switch arguments.dropFirst().first {
case "list":
    list()
case "hold":
    guard let one = option("--first"), let two = option("--second") else { exit(64) }
    await hold(one, two)
case "run":
    guard let one = option("--first"), let two = option("--second"), one != two, let file = option("--report") else {
        print("run needs --first, --second and --report")
        exit(64)
    }
    do {
        let failures = try await run(one, two, minutes: Double(option("--minutes") ?? "1") ?? 1, to: URL(filePath: file))
        exit(failures == 0 ? 0 : 1)
    } catch {
        tones.forEach { $0.quit() }
        print("Stopped: \(error.localizedDescription)")
        exit(2)
    }
default:
    print("Use list, run or hold. scripts/live-test.sh explains.")
}
