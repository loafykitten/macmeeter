import CoreAudio
import Foundation
import MixerKernel

extension MixerEngine {
    func openCaptures(for wanted: RoutePlan, processesByApp: [String: [AudioProcess]], now: Double) {
        for source in wanted.sources {
            let runtime = sources[source.id] ?? SourceRuntime(id: source.id, kind: source.kind)
            // Whatever failed was for something else, so don't make this wait.
            if !runtime.kind.isSameSource(as: source.kind) { runtime.retry.reset() }
            runtime.kind = source.kind
            sources[source.id] = runtime
            if case let .app(bundleID, everyCopy) = source.kind {
                openTaps(
                    for: runtime,
                    everyCopy: everyCopy,
                    processes: processesByApp[bundleID] ?? [],
                    now: now
                )
            }
        }
        // Microphones come last, and only once an output that wants one is open.
        for source in wanted.sources {
            guard case let .input(uid, _, _) = source.kind, let runtime = sources[source.id] else { continue }
            let isSent = wanted.outputs.contains { $0.sends.contains { $0.source == source.id } }
            if isSent, backend.isConnected(input: uid), !backend.microphoneAllowed {
                runtime.state = .needsMicrophoneAccess
                continue
            }
            openInput(for: runtime, needed: isNeeded(source.id, in: wanted), now: now)
        }
    }

    private func openTaps(for runtime: SourceRuntime, everyCopy: Bool, processes: [AudioProcess], now: Double) {
        guard !processes.isEmpty else {
            runtime.state = .notRunning
            return
        }
        if !everyCopy, processes.count > 1 {
            let copies = Set(processes.compactMap(\.app.url)).count
            if copies >= 2 {
                // Which copy the user meant is a guess, so leave them all alone until the user says.
                close(runtime.captures, of: runtime)
                runtime.state = .severalCopies(copies)
                return
            }
        }
        for capture in runtime.captures {
            let isPlaying = processes.contains { $0.isPlaying && capture.processes.contains($0.id) }
            capture.history.playingSince = isPlaying ? capture.history.playingSince ?? now : nil
        }

        letGoOfStalled(runtime, now: now)
        let heard = runtime.captures.filter { $0.heardAt != nil }
        if !heard.isEmpty { proven.insert(runtime.id) }
        // Of the stalled ones, only those still there that haven't been heard since.
        runtime.stalled = heard
            .reduce(runtime.stalled.intersection(processes.map(\.id))) { $0.subtracting($1.processes) }
        if runtime.stalled.isEmpty { runtime.stallRetry.reset() }
        captureAll(Set(processes.map(\.id)), of: runtime, now: now)
        runtime.state = appState(of: runtime, now: now)
    }

    /// Bring an app's taps up to date: replace the ones that are stuck or mute when they shouldn't, or the other way
    /// around, and open one for any processes that have none.
    private func captureAll(_ processes: Set<AudioObjectID>, of runtime: SourceRuntime, now: Double) {
        let isProven = proven.contains(runtime.id)
        if runtime.captures.contains(where: { !$0.unit.isHealthy }) { runtime.retry.stopped(at: now) }
        var isComplete = true
        for old in runtime.captures {
            let isDead = !old.unit.isHealthy
            let isStuck = isDead || needsReplacing(old, now: now)
            let muting = isProven && old.processes.isDisjoint(with: runtime.stalled)
            guard isStuck || old.isLive != muting else { continue }
            isComplete = false
            if runtime.retry.isDue(at: now),
               openTap(on: old.processes.intersection(processes), for: runtime, muting: muting, replacing: old) {
                guard isStuck else { continue }
                old.history.rebuilds += 1
                old.history.rebuiltAt = backend.now
            } else if isDead {
                // It hears nothing, but would go on muting the app. Let the app play as usual until a new one opens.
                close([old], of: runtime)
            }
        }
        // A tap can't change which processes it covers, so new ones get their own. So do the stalled ones.
        let uncovered = runtime.captures.reduce(processes) { $0.subtracting($1.processes) }
        let new = uncovered.subtracting(runtime.stalled), stalled = uncovered.intersection(runtime.stalled)
        if !new.isEmpty, runtime.retry.isDue(at: now) {
            openTap(on: new, for: runtime, muting: isProven, replacing: nil)
        }
        if !stalled.isEmpty, runtime.retry.isDue(at: now), runtime.stallRetry.isDue(at: now) {
            openTap(on: stalled, for: runtime, muting: false, replacing: nil)
        }
        // What couldn't be captured may have quit since. Then there is nothing left to complain about.
        if isComplete, uncovered.isEmpty { runtime.retry.settle() }
    }

    @discardableResult
    private func openTap(on processes: Set<AudioObjectID>, for runtime: SourceRuntime, muting: Bool,
                         replacing old: Capture?) -> Bool {
        do {
            let unit = try backend.openTap(on: processes, muting: muting)
            // That can have taken a while, which mustn't count against it.
            let now = backend.now
            runtime.retry.opened(at: now)
            runtime.captures.append(Capture(unit: unit, processes: processes, isLive: muting,
                                            history: old?.history ?? TapHistory(), now: now))
            metersDirty = true
            // It may have muted the app, so let it be heard at once. Whatever is opened next can take a while.
            connect(resolved)
            // The new tap is open before the old one closes, so the app is never heard twice or let go.
            guard let old else { return true }
            remove(captures: [ObjectIdentifier(old)], outputs: [])
            old.unit.close()
            runtime.captures.removeAll { $0 === old }
            return true
        } catch {
            runtime.retry.failed(error, at: backend.now)
            return false
        }
    }

    private func appState(of runtime: SourceRuntime, now: Double) -> EngineStatus.SourceState {
        let isMixed = runtime.captures.contains(where: \.isLive)
        if !isMixed, backend.captureAllowed == false { return .noSignal }
        if let message = runtime.retry.message { return isMixed ? .partial(message) : .failed(message) }
        if !runtime.stalled.isEmpty {
            let message = runtime.stallRetry.message ?? ""
            if isMixed { return .partial(message) }
            // It is only waiting to be heard if the tap that listens works.
            guard runtime.captures.contains(where: { $0.callbacks > 0 }) else { return .failed(message) }
            // As below, but it has been heard before, so only the others can tell.
            let isAnotherHeard = sources.values.contains { other in
                other !== runtime && other.isApp && other.captures.contains { $0.isLive && !isSilent(
                    $0,
                    for: 3,
                    now: now
                ) }
            }
            let isDeaf = runtime.captures.contains { isSilent($0, for: 3, now: now) }
            return isDeaf && !isAnotherHeard && backend.captureAllowed == nil ? .noSignal : .waiting
        }
        if proven.contains(runtime.id) { return isQuiet(runtime, now: now) ? .quiet : .running }
        if let allowed = backend.captureAllowed { return allowed ? .waiting : .noSignal }
        // macOS won't say. Another app being heard means capture is allowed. Otherwise the only clue is an app that has
        // been playing for a while without a sound arriving.
        return proven.isEmpty && runtime.captures.contains { isSilent($0, for: 3, now: now) } ? .noSignal : .waiting
    }

    /// Close taps that have stopped calling back.
    private func letGoOfStalled(_ runtime: SourceRuntime, now: Double) {
        let stalled = runtime.captures.filter { $0.unit.isHealthy && now - $0.advancedAt > 3 }
        guard !stalled.isEmpty else { return }
        runtime.stalled = stalled.reduce(runtime.stalled) { $0.union($1.processes) }
        runtime.stallRetry.failed(AudioFailure("Its capture stopped."), at: now)
        close(stalled, of: runtime)
    }

    /// Whether a tap delivers only silence from an app that was heard and is still playing. macOS 26 has a fault that
    /// causes this. A pause looks the same, so give up after three tries.
    private func needsReplacing(_ capture: Capture, now: Double) -> Bool {
        let history = capture.history
        if let heardAt = capture.heardAt, heardAt > history.rebuiltAt { history.rebuilds = 0 }
        guard history.rebuilds < 3, now - history.rebuiltAt > 10 else { return false }
        return capture.isLive && isSilent(capture, now: now)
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

    private func openInput(for runtime: SourceRuntime, needed: Bool, now: Double) {
        guard case let .input(uid, channels, layout) = runtime.kind else { return }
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
                let unit = try backend.openInput(uid: uid, channels: channels, layout: layout)
                runtime.captures = [Capture(unit: unit, isLive: true, now: backend.now)]
                metersDirty = true
                runtime.retry.opened(at: backend.now)
            } catch {
                runtime.retry.failed(error, at: backend.now)
            }
        }
        runtime.state = runtime.retry.message.map { .failed($0) } ?? .running
    }

    /// Permission was taken away, so taps bring only silence. Close the ones that mute at once. Waiting for listening
    /// ones to replace them could leave apps silent if those won't open. Every app has to be heard again before it is
    /// muted, whatever was heard before.
    func releaseApps() {
        proven = []
        for runtime in sources.values where runtime.isApp {
            runtime.retry.reset()
            runtime.stallRetry.reset()
            runtime.stalled = []
            runtime.captures.forEach { $0.forgetSound() }
            close(runtime.captures.filter(\.isLive), of: runtime)
        }
    }

    /// Fade out and close some of a source's captures now, with nothing to take their place.
    func close(_ captures: [Capture], of runtime: SourceRuntime) {
        guard !captures.isEmpty else { return }
        let ids = Set(captures.map { ObjectIdentifier($0) })
        remove(captures: ids, outputs: [])
        captures.forEach { $0.unit.close() }
        runtime.captures.removeAll { ids.contains(ObjectIdentifier($0)) }
    }

    func capturesToClose(
        in wanted: RoutePlan,
        kinds: [String: RoutePlan.Kind],
        without closingOutputs: Set<RoutePlan.Destination>,
        processApp: [AudioObjectID: String],
        now: Double
    ) -> Set<ObjectIdentifier> {
        // By app as well as by process, because the audio server reuses its numbers when it restarts.
        var result: Set<ObjectIdentifier> = []
        for (id, runtime) in sources {
            let kindMatches = kinds[id]?.isSameSource(as: runtime.kind) == true
            for capture in runtime.captures {
                if !kindMatches {
                    result.insert(ObjectIdentifier(capture))
                    continue
                }
                let keep = switch runtime.kind {
                case let .app(bundleID, _):
                    // Some of its processes may have quit, but none may have turned into another app's.
                    Self.captureBelongs(capture.processes, to: bundleID, in: processApp)
                case .desktop: false
                case let .input(uid, _, _):
                    backend.isConnected(input: uid) && backend.microphoneAllowed && capture.unit.isHealthy &&
                        now - capture.advancedAt <= 3 && isNeeded(id, in: wanted, ignoring: closingOutputs)
                }
                if !keep { result.insert(ObjectIdentifier(capture)) }
            }
        }
        return result
    }

    private static func captureBelongs(
        _ processes: Set<AudioObjectID>,
        to bundleID: String,
        in processApp: [AudioObjectID: String]
    ) -> Bool {
        var hasOwn = false
        for process in processes {
            guard let owner = processApp[process] else { continue }
            if owner == bundleID {
                hasOwn = true
            } else {
                return false
            }
        }
        return hasOwn
    }
}
