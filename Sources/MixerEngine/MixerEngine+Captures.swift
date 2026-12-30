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
            runtime.playingSince = nil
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
        let isPlaying = processes.contains(where: \.isPlaying)
        runtime.playingSince = isPlaying ? runtime.playingSince ?? now : nil

        let isLive = shouldMute(runtime, now: now)
        // A tap can't change which processes it covers, so each new one gets its own.
        let ids = Set(processes.map(\.id))
        let current = runtime.captures.filter { $0.isLive == isLive }
        let covered = current.reduce(into: Set()) { $0.formUnion($1.processes) }
        let stuck = stuckCaptures(of: runtime, now: now)
        let replacing = stuck.reduce(into: Set()) { $0.formUnion($1.processes) }
        let opening = ids.subtracting(covered).union(replacing.intersection(ids))
        if !opening.isEmpty, runtime.retry.isDue(at: now) {
            openTap(on: opening, for: runtime, muting: isLive, replacing: stuck, now: now)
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
        if !runtime.isProven, let playingSince = runtime.playingSince,
           let openedAt = runtime.captures.filter(\.isLive).map(\.openedAt).min(),
           now - max(playingSince, openedAt) > 8 {
            // Never heard, although it says it is playing. Its tap may not work, and muting it could lose it for good.
            runtime.listensOnly = true
        }
        return !runtime.listensOnly
    }

    private func openTap(on processes: Set<AudioObjectID>, for runtime: SourceRuntime, muting: Bool,
                         replacing stuck: [Capture], now: Double) {
        do {
            let unit = try backend.openTap(on: processes, muting: muting)
            runtime.retry.reset()
            let old = runtime.captures.filter { capture in
                stuck.contains { $0 === capture } || capture.isLive != muting
            }
            runtime.captures.append(Capture(unit: unit, processes: processes, isLive: muting, now: now))
            if !old.isEmpty {
                // The new tap is open before the old one closes, so the app is never heard twice or let go.
                connect(plan)
                let ids = Set(old.map { ObjectIdentifier($0) })
                remove(captures: ids, outputs: [])
                old.forEach { $0.unit.close() }
                runtime.captures.removeAll { ids.contains(ObjectIdentifier($0)) }
            }
            if !stuck.isEmpty {
                runtime.rebuilds += 1
                runtime.rebuiltAt = now
            }
        } catch {
            runtime.retry.failed(error, at: now)
        }
    }

    private func appState(of runtime: SourceRuntime, now: Double) -> EngineStatus.SourceState {
        if let message = runtime.retry.message { return .failed(message) }
        if captureProven { return runtime.listensOnly ? .waiting : isQuiet(runtime, now: now) ? .quiet : .running }
        if let allowed = backend.captureAllowed { return allowed ? .waiting : .noSignal }
        // macOS won't say. An app that has been playing for a while without a sound arriving is the only clue.
        guard let playingSince = runtime.playingSince,
              let openedAt = runtime.captures.map(\.openedAt).min() else { return .waiting }
        return now - max(playingSince, openedAt) > 3 ? .noSignal : .waiting
    }

    /// Taps that stopped calling back, or that deliver only silence from an app that was heard and is still playing.
    /// macOS 26 has a fault that causes the second. A quiet app looks the same, so give up after three rebuilds.
    private func stuckCaptures(of runtime: SourceRuntime, now: Double) -> [Capture] {
        for capture in runtime.captures where capture.heardAt.map({ $0 > runtime.rebuiltAt }) == true {
            runtime.rebuilds = 0
        }
        let mayRebuild = runtime.rebuilds < 3 && now - runtime.rebuiltAt > 10
        return runtime.captures.filter { capture in
            if !capture.unit.isHealthy { return true }
            if now - capture.advancedAt > 3, now - capture.openedAt > 3 { return mayRebuild }
            return mayRebuild && capture.isLive && isSilent(capture, runtime, now: now)
        }
    }

    /// Nothing has arrived for a while from an app that was heard before and says it is playing.
    private func isSilent(_ capture: Capture, _ runtime: SourceRuntime, now: Double) -> Bool {
        guard runtime.isProven, let playingSince = runtime.playingSince else { return false }
        return now - max(capture.heardAt ?? capture.openedAt, playingSince) > 8
    }

    /// New taps didn't bring the sound back, so the app is probably just quiet.
    private func isQuiet(_ runtime: SourceRuntime, now: Double) -> Bool {
        runtime.rebuilds >= 3 && runtime.captures.allSatisfy { isSilent($0, runtime, now: now) }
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
