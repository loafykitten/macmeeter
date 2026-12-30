import CoreAudio
import Foundation
import MixerKernel

extension MixerEngine {
    func openCaptures(for wanted: RoutePlan, processes: [AudioProcess], now: Double) {
        for source in wanted.sources {
            let runtime = sources[source.id] ?? SourceRuntime(kind: source.kind)
            runtime.kind = source.kind
            sources[source.id] = runtime
            if case let .app(bundleID, everyCopy) = source.kind {
                openTaps(
                    for: runtime,
                    everyCopy: everyCopy,
                    processes: processes.filter { $0.app.bundleID == bundleID },
                    now: now
                )
            }
        }
        // Microphones come last, and only once an output that wants one is open.
        for source in wanted.sources {
            guard case let .input(uid, channels) = source.kind, let runtime = sources[source.id] else { continue }
            let isSent = wanted.outputs.contains { $0.sends.contains { $0.source == source.id } }
            if isSent, backend.isConnected(input: uid), !backend.microphoneAllowed {
                runtime.state = .needsMicrophoneAccess
                continue
            }
            openInput(uid, channels, for: runtime, needed: isNeeded(source.id, in: wanted), now: now)
        }
    }

    private func openTaps(for runtime: SourceRuntime, everyCopy: Bool, processes: [AudioProcess], now: Double) {
        guard !processes.isEmpty else {
            runtime.state = .notRunning
            return
        }
        let copies = Set(processes.compactMap(\.app.url)).count
        guard copies < 2 || everyCopy else {
            // Which copy the user meant is a guess, so leave them all alone until the user says.
            let captures = Set(runtime.captures.map { ObjectIdentifier($0) })
            if !captures.isEmpty { remove(captures: captures, outputs: []) }
            runtime.captures.forEach { $0.unit.close() }
            runtime.captures = []
            runtime.state = .severalCopies(copies)
            return
        }
        let playing = Set(processes.filter(\.isPlaying).map(\.id))
        for capture in runtime.captures {
            let isPlaying = !capture.processes.isDisjoint(with: playing)
            capture.history.playingSince = isPlaying ? capture.history.playingSince ?? now : nil
        }

        let isLive = shouldMute(runtime, now: now)
        let ids = Set(processes.map(\.id))
        for old in runtime.captures where runtime.retry.isDue(at: now) {
            let isStuck = needsReplacing(old, runtime, now: now)
            guard isStuck || old.isLive != isLive else { continue }
            let isOpen = openTap(on: old.processes.intersection(ids), for: runtime, muting: isLive, replacing: old,
                                 now: now)
            if isStuck, isOpen {
                old.history.rebuilds += 1
                old.history.rebuiltAt = now
            }
        }
        // A tap can't change which processes it covers, so new ones get their own.
        let covered = runtime.captures.reduce(into: Set()) { $0.formUnion($1.processes) }
        let uncovered = ids.subtracting(covered)
        if !uncovered.isEmpty, runtime.retry.isDue(at: now) {
            openTap(on: uncovered, for: runtime, muting: isLive, replacing: nil, now: now)
        }
        runtime.state = appState(of: runtime, now: now)
    }

    /// Whether to take an app's own playback away. Only when nothing suggests that it would then be lost.
    private func shouldMute(_ runtime: SourceRuntime, now: Double) -> Bool {
        if runtime.captures.contains(where: { $0.heardAt != nil }) {
            runtime.isProven = true
            runtime.listensOnly = false
        }
        guard captureProven else {
            runtime.isProven = false
            runtime.listensOnly = false
            return false
        }
        if !runtime.isProven, runtime.captures.contains(where: { $0.isLive && isSilent($0, now: now) }) {
            // Never heard, although it says it is playing. Its tap may not work, and muting it could lose it for good.
            runtime.listensOnly = true
        }
        return !runtime.listensOnly
    }

    @discardableResult
    private func openTap(on processes: Set<AudioObjectID>, for runtime: SourceRuntime, muting: Bool,
                         replacing old: Capture?, now: Double) -> Bool {
        do {
            let unit = try backend.openTap(on: processes, muting: muting)
            runtime.retry.reset()
            runtime.captures.append(Capture(unit: unit, processes: processes, isLive: muting,
                                            history: old?.history ?? TapHistory(), now: now))
            guard let old else { return true }
            // The new tap is open before the old one closes, so the app is never heard twice or let go.
            connect(plan)
            remove(captures: [ObjectIdentifier(old)], outputs: [])
            old.unit.close()
            runtime.captures.removeAll { $0 === old }
            return true
        } catch {
            runtime.retry.failed(error, at: now)
            return false
        }
    }

    private func appState(of runtime: SourceRuntime, now: Double) -> EngineStatus.SourceState {
        if let message = runtime.retry.message { return .failed(message) }
        if captureProven { return runtime.listensOnly ? .waiting : isQuiet(runtime, now: now) ? .quiet : .running }
        if let allowed = backend.captureAllowed { return allowed ? .waiting : .noSignal }
        // macOS won't say. An app that has been playing for a while without a sound arriving is the only clue.
        return runtime.captures.contains { isSilent($0, for: 3, now: now) } ? .noSignal : .waiting
    }

    /// Whether a tap has stopped calling back, or delivers only silence from an app that was heard and is still
    /// playing. macOS 26 has a fault that causes the second. A pause looks the same, so give up after three tries.
    private func needsReplacing(_ capture: Capture, _ runtime: SourceRuntime, now: Double) -> Bool {
        let history = capture.history
        if let heardAt = capture.heardAt, heardAt > history.rebuiltAt { history.rebuilds = 0 }
        if !capture.unit.isHealthy { return true }
        guard history.rebuilds < 3, now - history.rebuiltAt > 10 else { return false }
        if now - capture.advancedAt > 3 { return true }
        return capture.isLive && runtime.isProven && isSilent(capture, now: now)
    }

    /// Nothing has arrived for a while from processes that say they are playing.
    private func isSilent(_ capture: Capture, for seconds: Double = 8, now: Double) -> Bool {
        guard let playingSince = capture.history.playingSince else { return false }
        return now - max(capture.heardAt ?? capture.openedAt, playingSince) > seconds
    }

    /// New taps brought no sound from anything that says it is playing, so the app is probably just quiet.
    private func isQuiet(_ runtime: SourceRuntime, now: Double) -> Bool {
        let playing = runtime.captures.filter { $0.history.playingSince != nil }
        return !playing.isEmpty && playing.allSatisfy { $0.history.rebuilds >= 3 && isSilent($0, now: now) }
    }

    private func openInput(
        _ uid: String,
        _ channels: InputChannels,
        for runtime: SourceRuntime,
        needed: Bool,
        now: Double
    ) {
        guard backend.isConnected(input: uid) else {
            runtime.state = .disconnected
            runtime.retry.reset()
            return
        }
        guard needed else {
            runtime.state = .idle
            return
        }
        if runtime.captures.isEmpty, runtime.retry.isDue(at: now) {
            do {
                let unit = try backend.openInput(uid: uid, channels: channels)
                runtime.captures = [Capture(unit: unit, isLive: true, now: now)]
                runtime.retry.reset()
            } catch {
                runtime.retry.failed(error, at: now)
            }
        }
        runtime.state = runtime.retry.message.map { .failed($0) } ?? .running
    }
}
