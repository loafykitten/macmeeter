import AVFoundation
import CoreAudio
import MixerEngine

/// The installed driver: one process feeds two microphones and others record from them. The feeder can see only the
/// test's apps, and this process plays the third tone itself, so it is an app that records and plays, as in a call.
final class MicrophoneTest {
    private static let callMic = Endpoint(id: "live-test-1", name: "MacMeeter test 1")
    private static let otherMic = Endpoint(id: "live-test-2", name: "MacMeeter test 2")
    private static let feeder = folder.appending(path: "Feeder.app")

    private let report = Report()
    private let backend = CoreAudioBackend(queue: .main)
    private let system = AudioHardwareSystem.shared
    private let before = VirtualAudio.published ?? []
    private let voice = AVAudioEngine()

    // MARK: The feeder

    /// Mix the test's apps into both microphones until killed: the first app by itself, the rest as the desktop.
    static func feed() async {
        let ours = Set(tones.map(\.bundleID) + ["io.github.loafykitten.MacMeeter.test.RoutingProbe"])
        let engine = LiveEngine(bufferFrames: 256, backend: { queue in
            let backend = CoreAudioBackend(queue: queue)
            backend.includes = { ours.contains($0.bundleID) }
            return backend
        }, onReport: { print($0.status) })
        let own = RoutePlan.appID(first.bundleID)
        engine.apply(RoutePlan(sources: [
            .init(id: own, kind: .app(bundleID: first.bundleID, everyCopy: false)),
            .init(id: "desktop", kind: .desktop)
        ], outputs: [callMic, otherMic].map { endpoint in
            .init(id: endpoint.id, destination: .endpoint(id: endpoint.id), gain: 1,
                  sends: [.init(source: own, gain: 0.5), .init(source: "desktop", gain: 0.25)])
        }), endpoints: (VirtualAudio.published ?? []).filter { $0 != callMic && $0 != otherMic } + [callMic, otherMic])
        while true {
            await pause(60)
        }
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
        for tone in [first, second] {
            try await tone.launch()
        }
        var mixer = try await ToneApp.open(Self.feeder, ["feed"])
        defer {
            kill(mixer, SIGKILL)
            tones.forEach { $0.quit() }
            try? VirtualAudio.publish(before)
        }
        try playVoice()
        await pause(5)
        try await checkEcho(mixer)
        let ears = try [Self.callMic, Self.otherMic].map(hear)
        defer { ears.forEach { $0.close() } }
        await pause(3)
        check("Two microphones at once", ears, [0.5, 0.25, 0])
        await checkOthers()
        await checkLongRun(ears, minutes: minutes)

        kill(mixer, SIGKILL)
        await pause(0.5)
        check("Silent at once when the mixer is killed", ears, [0, 0, 0])
        await pause(2)
        check("And it stays silent", ears, [0, 0, 0])
        mixer = try await ToneApp.open(Self.feeder, ["feed"])
        await pause(6)
        check("Back when the mixer is, without choosing the microphone again", ears, [0.5, 0.25, 0])
        report.conclude()
        try report.write(to: file)
        return report.failures
    }

    /// This process plays as part of the desktop. Watch what is fed to a microphone from the outside, first while
    /// nobody
    /// records from it, then as this process starts to.
    private func checkEcho(_ mixer: pid_t) async throws {
        guard let process = try system.process(for: mixer) else { throw AudioFailure("The mixer isn’t playing.") }
        let feed = try Listener(backend: backend, processes: [process.id], uid: VirtualAudio.feedUID(Self.callMic.id),
                                frequencies: tones.map(\.frequency))
        defer { feed.close() }
        await pause(2)
        check("Before it records, an app is in the desktop", [feed], [0.5, 0.25, 0.25])
        feed.skipToNow()
        let ear = try hear(Self.callMic)
        defer { ear.close() }
        await pause(3)
        check("While it records, it isn’t sent to that microphone", [feed], [0.5, 0.25, 0])
        let loud = (feed.unread() ?? []).count { $0.contains { $0.tones[2] > level * 0.01 } }
        report.note("| Info | From opening the microphone until it was out | about \(loud) eighths of a second |")
    }

    /// Another process records from the same microphone at the same time.
    private func checkOthers() async {
        let other = Process()
        let output = Pipe()
        other.executableURL = Bundle.main.executableURL
        other.arguments = ["hear", "--uid", VirtualAudio.microphoneUID(Self.callMic.id)]
        other.standardOutput = output
        try? other.run()
        let data = await Task.detached { output.fileHandleForReading.readDataToEndOfFile() }.value
        other.waitUntilExit()
        let levels = (String(bytes: data, encoding: .utf8) ?? "").split(separator: " ")
            .compactMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let isRight = levels.count == 3 && zip(levels, [0.5, 0.25, 0])
            .allSatisfy { abs($0 - $1 * level) < level * 0.01 }
        report.check("Another process hears the same", isRight, levels.map(decibels).joined(separator: ", "))
    }

    static func hear(_ uid: String) async throws {
        let ear = try listen(uid, CoreAudioBackend(queue: .main))
        await pause(2)
        print((ear.latest()?.first?.tones ?? []).map { "\($0)" }.joined(separator: " "))
        ear.close()
    }

    private func checkLongRun(_ ears: [Listener], minutes: Double) async {
        let begin = ContinuousClock.now
        let wanted = [0.5, 0.25, 0].map { $0 * level }
        var bad = 0, lost = 0
        ears.forEach { $0.skipToNow() }
        while ContinuousClock.now - begin < .seconds(minutes * 60) {
            await pause(0.08)
            for ear in ears {
                guard let stretches = ear.unread() else {
                    lost += 1
                    ear.catchUp()
                    continue
                }
                bad += stretches.flatMap(\.self).count { !$0.matches(wanted) }
            }
        }
        let coverage = ears.map(\.coverage)
        let isWhole = lost == 0 && coverage.allSatisfy { $0.gaps == 0 && $0.seconds > minutes * 60 - 1 }
        report.check(String(format: "Clean and level for %.0f minutes", minutes), bad == 0 && isWhole,
                     "\(bad) bad stretches, \(coverage.map(\.gaps).reduce(0, +)) breaks, lost track \(lost) times")
    }

    // MARK: Parts

    private func hear(_ endpoint: Endpoint) throws -> Listener {
        try Self.listen(VirtualAudio.microphoneUID(endpoint.id), backend)
    }

    private static func listen(_ uid: String, _ backend: CoreAudioBackend) throws -> Listener {
        guard let names = try AudioHardwareSystem.shared.device(forUID: uid)?.inputChannelNames else {
            throw AudioFailure("The microphone isn’t there.")
        }
        let unit = try backend.openInput(uid: uid, channels: .stereo(0, 1), layout: names)
        return Listener(unit, uid: uid, frequencies: tones.map(\.frequency))
    }

    private func check(_ title: String, _ ears: [Listener], _ gains: [Double]) {
        let wanted = gains.map { $0 * level }
        let readings = ears.flatMap { $0.latest() ?? [] }
        let isRight = readings.count == ears.count * 2 && readings.allSatisfy { $0.matches(wanted) }
        let detail = readings.map { $0.tones.map(decibels).joined(separator: ", ") }
        report.check(title, isRight, Set(detail).sorted().joined(separator: "; "))
    }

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
