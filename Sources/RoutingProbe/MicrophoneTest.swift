import AVFoundation
import CoreAudio
import MixerEngine

/// The installed driver: one process feeds two microphones and others record from them. The feeder can see only the
/// test's apps, and this process plays the third tone itself, so it is an app that records and plays, as in a call.
final class MicrophoneTest {
    /// A microphone, and how loud the first app and the desktop are on it. No two are alike, so a mix-up would show.
    private struct Microphone {
        let endpoint: Endpoint
        let own: Float
        let desktop: Float

        var uid: String {
            VirtualAudio.microphoneUID(endpoint.id)
        }

        /// The three tones, while this process records and so isn't sent there.
        var mix: [Double] {
            [Double(own), Double(desktop), 0].map { $0 * level }
        }
    }

    private static let microphones = [
        Microphone(endpoint: Endpoint(id: "live-test-1", name: "MacMeeter test 1"), own: 0.5, desktop: 0.25),
        Microphone(endpoint: Endpoint(id: "live-test-2", name: "MacMeeter test 2"), own: 0.2, desktop: 0.4)
    ]
    private static let feeder = folder.appending(path: "Feeder.app")
    private static let silence = [0.0, 0, 0]

    private let report = Report()
    private let backend = CoreAudioBackend(queue: .main)
    private let system = AudioHardwareSystem.shared
    private let voice = AVAudioEngine()

    // MARK: The feeder

    /// Mix the test's apps into both microphones until killed: the first app by itself, the rest as the desktop.
    static func feed() async throws {
        let ours = Set(tones.map(\.bundleID) + ["io.github.loafykitten.MacMeeter.test.RoutingProbe"])
        let engine = LiveEngine(bufferFrames: 256, backend: { queue in
            let backend = CoreAudioBackend(queue: queue)
            backend.includes = { ours.contains($0.bundleID) }
            return backend
        }, onReport: { print($0.status) })
        let own = RoutePlan.appID(first.bundleID)
        try engine.apply(RoutePlan(sources: [
            .init(id: own, kind: .app(bundleID: first.bundleID, everyCopy: false)),
            .init(id: "desktop", kind: .desktop)
        ], outputs: microphones.map { microphone in
            let id = microphone.endpoint.id
            return .init(id: id, destination: .endpoint(id: id), gain: 1, sends: [
                .init(source: own, gain: microphone.own), .init(source: "desktop", gain: microphone.desktop)
            ])
        }), endpoints: everyoneElses() + microphones.map(\.endpoint))
        while true {
            await pause(60)
        }
    }

    /// The microphones that are there without this test. Without knowing them, it would take them away.
    private static func everyoneElses() throws -> [Endpoint] {
        guard let published = VirtualAudio.published
        else { throw AudioFailure("The driver won’t list its microphones.") }
        return published.filter { !microphones.map(\.endpoint).contains($0) }
    }

    /// Take the test's microphones away again, and leave the others.
    static func tidy() throws {
        try VirtualAudio.publish(everyoneElses())
    }

    // MARK: The test

    /// Returns how many checks failed.
    func run(minutes: Double, to file: URL) async throws -> Int {
        report.note("# Virtual microphone test\n")
        report.note("macOS \(ProcessInfo.processInfo.operatingSystemVersionString), \(Date.now.ISO8601Format()).")
        report.note("Tones at \(decibels(level)), measured from what the microphones deliver.\n")
        report.note("| Result | Check | Measured |\n| --- | --- | --- |")
        report.check("The driver is installed and up to date", VirtualAudio.state == .ready, "\(VirtualAudio.state)")
        guard VirtualAudio.state == .ready, await AVCaptureDevice.requestAccess(for: .audio) else {
            throw AudioFailure("This needs the driver and microphone access.")
        }
        _ = try Self.everyoneElses()
        defer { tones.forEach { $0.quit() } }
        for tone in [first, second] {
            try await tone.launch()
        }
        var mixer = try await ToneApp.open(Self.feeder, ["feed"])
        // The script does the same if this is stopped halfway.
        defer { kill(mixer, SIGKILL) }
        try playVoice()
        await pause(5)
        try await checkEcho(mixer)
        let ears = try Self.microphones.map { try Self.listen($0.uid, backend) }
        defer { ears.forEach { $0.close() } }
        await pause(3)
        await check("Two microphones at once, each with its own mix", ears)
        try await checkLongRun(ears, seconds: minutes * 60)

        kill(mixer, SIGKILL)
        await pause(0.25)
        await check("Silent at once when the mixer is killed", ears, Self.silence)
        await check("And it stays silent", ears, Self.silence, seconds: 3)
        mixer = try await ToneApp.open(Self.feeder, ["feed"])
        await pause(6)
        await check("Back when the mixer is, without choosing the microphone again", ears)
        kill(mixer, SIGKILL)
        await pause(1)
        try Self.tidy()
        report.conclude()
        try report.write(to: file)
        return report.failures
    }

    /// This process plays as part of the desktop. Watch what is fed to a microphone from the outside, first while
    /// nobody
    /// records from it, then as this process starts to.
    private func checkEcho(_ mixer: pid_t) async throws {
        let microphone = Self.microphones[0]
        guard let process = try system.process(for: mixer) else { throw AudioFailure("The mixer isn’t playing.") }
        let feed = try Listener(backend: backend, processes: [process.id],
                                uid: VirtualAudio.feedUID(microphone.endpoint.id), frequencies: tones.map(\.frequency))
        defer { feed.close() }
        await pause(2)
        let everyone = [microphone.own, microphone.desktop, microphone.desktop].map { Double($0) * level }
        await check("Before it records, an app is in the desktop", [feed], everyone)
        feed.skipToNow()
        let ear = try Self.listen(microphone.uid, backend)
        defer { ear.close() }
        var loud = 0, isLost = false
        for _ in 0 ..< 25 {
            await pause(0.08)
            guard let stretches = feed.unread() else {
                isLost = true
                break
            }
            loud += stretches.count { $0.contains { $0.tones[2] > level * 0.01 } }
        }
        report.check("Once it records, it is out of that microphone within half a second", !isLost && loud <= 4,
                     isLost ? "lost track" : "heard in \(loud) eighths of a second")
        await check("And it stays out", [feed], microphone.mix)
    }

    /// Three listeners for the whole run, in two processes, two of them on one microphone.
    private func checkLongRun(_ ears: [Listener], seconds: Double) async throws {
        let other = Process()
        let output = Pipe()
        other.executableURL = Bundle.main.executableURL
        other.arguments = ["hear", "--seconds", "\(seconds)"]
        other.standardOutput = output
        try other.run()
        let mine = await Self.observe(ears, Self.microphones.map(\.mix), seconds: seconds)
        for _ in 0 ..< 100 where other.isRunning {
            await pause(0.1)
        }
        if other.isRunning { other.terminate() }
        other.waitUntilExit()
        let text = String(bytes: output.fileHandleForReading.availableData, encoding: .utf8) ?? ""
        report.check(String(format: "Clean and level for %.0f minutes", seconds / 60), mine.isClean, mine.description)
        report.check("The same for another process on one of them", other.terminationStatus == 0,
                     text.isEmpty ? "it said nothing" : text)
    }

    /// The other process. Fails unless everything it hears on the first microphone is right.
    static func hear(seconds: Double) async throws -> Bool {
        let microphone = microphones[0]
        let ear = try listen(microphone.uid, CoreAudioBackend(queue: .main))
        defer { ear.close() }
        await pause(1)
        let observed = await observe([ear], [microphone.mix], seconds: seconds)
        print(observed.description, terminator: "")
        return observed.isClean
    }

    // MARK: Measuring

    private struct Observation {
        var expected = 0.0
        /// The least that was measured by any listener.
        var seconds = 0.0
        var bad = 0
        var lost = 0
        var gaps: UInt64 = 0
        var loudest: [Double] = [0, 0, 0]

        /// The last stretch may still be filling up.
        var isClean: Bool {
            bad == 0 && lost == 0 && gaps == 0 && seconds > 0 && seconds > expected - 0.5
        }

        var description: String {
            String(format: "%.1f of %.1f seconds, %d bad stretches, %d breaks, lost track %d times",
                   seconds, expected, bad, Int(gaps), lost)
        }
    }

    /// Hear every sample on both channels from now on, and compare it with what each listener should get.
    private static func observe(_ ears: [Listener], _ wanted: [[Double]], seconds: Double) async -> Observation {
        var result = Observation(expected: seconds)
        let begin = ContinuousClock.now
        ears.forEach { $0.skipToNow() }
        while ContinuousClock.now - begin < .seconds(seconds) {
            await pause(0.08)
            for (ear, wanted) in zip(ears, wanted) {
                guard let stretches = ear.unread() else {
                    result.lost += 1
                    ear.catchUp()
                    continue
                }
                for reading in stretches.flatMap(\.self) {
                    if !reading.matches(wanted) { result.bad += 1 }
                    result.loudest = zip(result.loudest, reading.tones).map(max)
                }
            }
        }
        result.gaps = ears.map(\.coverage.gaps).reduce(0, +)
        result.seconds = ears.map(\.coverage.seconds).min() ?? 0
        return result
    }

    private func check(_ title: String, _ ears: [Listener], _ wanted: [Double]? = nil, seconds: Double = 1) async {
        let mixes = wanted.map { wanted in ears.map { _ in wanted } } ?? Self.microphones.map(\.mix)
        let heard = await Self.observe(ears, mixes, seconds: seconds)
        let levels = heard.loudest.map(decibels).joined(separator: ", ")
        report.check(title, heard.isClean, "\(heard.description), at most \(levels)")
    }

    private static func listen(_ uid: String, _ backend: CoreAudioBackend) throws -> Listener {
        guard let names = try AudioHardwareSystem.shared.device(forUID: uid)?.inputChannelNames else {
            throw AudioFailure("The microphone isn’t there.")
        }
        let unit = try backend.openInput(uid: uid, channels: .stereo(0, 1), layout: names)
        return Listener(unit, uid: uid, frequencies: tones.map(\.frequency))
    }

    // MARK: The voice

    /// The third tone, from this process.
    private func playVoice() throws {
        let rate = voice.outputNode.outputFormat(forBus: 0).sampleRate
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else { return }
        let source = Self.makeTone(bystander.frequency, Float(level), rate)
        voice.attach(source)
        voice.connect(source, to: voice.mainMixerNode, format: format)
        try voice.start()
    }

    private nonisolated static func makeTone(_ frequency: Double, _ level: Float, _ rate: Double) -> AVAudioSourceNode {
        nonisolated(unsafe) var frame = 0.0
        return AVAudioSourceNode { @Sendable _, _, count, buffers in
            for index in 0 ..< Int(count) {
                let sample = level * Float(sin(2 * .pi * frequency * (frame + Double(index)) / rate))
                for buffer in UnsafeMutableAudioBufferListPointer(buffers) {
                    buffer.mData?.assumingMemoryBound(to: Float.self)[index] = sample
                }
            }
            frame += Double(count)
            return noErr
        }
    }
}
