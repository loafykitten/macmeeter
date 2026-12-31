import AudioToolbox
import AVFoundation
import MixerEngine

extension LiveTest {
    /// All three apps through the desktop, then one of them given a source of its own while the others play on. The
    /// engine can see only the test's apps here, so nobody else's are touched.
    func checkDesktop() async throws {
        let engine = LiveEngine(bufferFrames: 256, backend: { queue in
            let backend = CoreAudioBackend(queue: queue)
            let ours = Set(tones.map(\.bundleID) + ["systemsoundserverd"])
            backend.includes = { ours.contains($0.bundleID) }
            return backend
        }, onReport: { _ in })
        defer { engine.shutDown() }
        engine.apply(desktopPlan(own: nil), endpoints: nil)
        await pause(4)
        guard let mixer = try system.process(for: getpid()) else { throw AudioFailure("The mixer isn’t playing.") }
        try listen(to: [mixer.id])
        defer { stopListening() }
        await pause(2)
        check("Desktop audio is every app", on: one, [0.5, 0.5, 0.5].map { $0 * level })

        await checkHandover("One gets a source of its own", engine, desktopPlan(own: 0.5))
        engine.apply(desktopPlan(own: 0.25), endpoints: nil)
        await pause(1.5)
        check("Its level is its own", on: one, [0.25, 0.5, 0.5].map { $0 * level })
        engine.apply(desktopPlan(own: 0.5), endpoints: nil)
        await pause(1.5)
        await checkHandover("It goes back to the desktop", engine, desktopPlan(own: nil))

        bystander.quit()
        await pause(2)
        check("An app quits", on: one, [0.5, 0.5, 0].map { $0 * level })
        try await bystander.launch()
        await pause(3)
        check("It is back in the desktop", on: one, [0.5, 0.5, 0.5].map { $0 * level })
        try await checkAlert()
    }

    /// Alert sounds come from a part of macOS, not from the app that asks for them. This one plays the first app's tone
    /// in its place. How loud depends on the Mac's alert volume, so only look for it.
    private func checkAlert() async throws {
        first.quit()
        await pause(2)
        check("The first app quits", on: one, [0, 0.5, 0.5].map { $0 * level })
        let file = FileManager.default.temporaryDirectory.appending(path: "MacMeeter alert.caf")
        defer { try? FileManager.default.removeItem(at: file) }
        try writeTone(first.frequency, seconds: 5, to: file)
        var alert: SystemSoundID = 0
        guard AudioServicesCreateSystemSoundID(file as CFURL, &alert) == noErr else {
            report.skip("Alert sounds are in the desktop", "macOS wouldn’t play one")
            return
        }
        defer { AudioServicesDisposeSystemSoundID(alert) }
        AudioServicesPlayAlertSound(alert)
        await pause(3)
        let heard = ears[one]?.latest()?.map { $0.tones[0] }.min() ?? 0
        report.check("Alert sounds are in the desktop", heard > level * 0.01, decibels(heard))
        await pause(3)
        try await first.launch()
        await pause(2)
    }

    private func writeTone(_ frequency: Double, seconds: Double, to url: URL) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(seconds * 48000)),
              let channels = buffer.floatChannelData else { throw AudioFailure("The alert couldn’t be made.") }
        buffer.frameLength = buffer.frameCapacity
        for frame in 0 ..< Int(buffer.frameLength) {
            let sample = Float(level * sin(2 * .pi * frequency * Double(frame) / 48000))
            channels[0][frame] = sample
            channels[1][frame] = sample
        }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    }

    /// Every sample while an app moves in or out of the desktop at the same level.
    private func checkHandover(_ title: String, _ engine: LiveEngine, _ plan: RoutePlan) async {
        guard let ear = ears[one] else { return }
        ear.skipToNow()
        engine.apply(plan, endpoints: nil)
        var bad = 0
        for _ in 0 ..< 25 {
            await pause(0.08)
            guard let stretches = ear.unread() else {
                report.check("\(title), and nobody notices", false, "lost track")
                return
            }
            bad += stretches.flatMap(\.self).count { !$0.matches([0.5, 0.5, 0.5].map { $0 * level }) }
        }
        report.check("\(title), and nobody notices", bad == 0 && ear.coverage.seconds > 1,
                     String(format: "%d bad stretches in %.1f seconds", bad, ear.coverage.seconds))
    }

    private func desktopPlan(own gain: Float?) -> RoutePlan {
        let own = RoutePlan.Source(id: RoutePlan.appID(first.bundleID),
                                   kind: .app(bundleID: first.bundleID, everyCopy: false))
        let desktop = RoutePlan.Source(id: "desktop", kind: .desktop)
        var sends = [RoutePlan.Send(source: desktop.id, gain: 0.5)]
        if let gain { sends.append(.init(source: own.id, gain: gain)) }
        return RoutePlan(sources: gain == nil ? [desktop] : [own, desktop], outputs: [
            .init(id: "one", destination: .device(uid: one), gain: 1, sends: sends)
        ])
    }
}
