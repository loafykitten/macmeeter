import CoreAudio
import Foundation
import MixerKernel

/// Keeps the open devices matching the latest plan. Not thread-safe: `LiveEngine` runs it on one queue.
///
/// Every source has its own capture and every output its own callback, so opening, closing or losing one never
/// interrupts another. Anything about to be removed fades out first.
package final class MixerEngine {
    let backend: AudioBackend
    package let meters = MeterHub()
    package private(set) var status = EngineStatus()

    var plan = RoutePlan()
    var isMixing = false
    var sources: [String: SourceRuntime] = [:]
    var outputs: [RoutePlan.Destination: OutputRuntime] = [:]

    /// Apps that have been heard through a tap. Until then a denied permission, or a tap that doesn't work, would look
    /// the
    /// same as a quiet app. So an app's taps listen without muting it, its routes stay silent, and it plays as usual.
    /// Once heard, it stays here through relaunches, new helpers and restarts, unless permission is taken away.
    var proven: Set<String> = []
    var reconciledAt = -Double.infinity
    var routesMade = 0
    private var outputsOpened = 0

    package init(backend: AudioBackend) {
        self.backend = backend
    }

    // MARK: Control

    package func apply(_ new: RoutePlan) {
        status.refusal = new.problem
        guard new.problem == nil else { return }
        let onlyLevels = isMixing && new.hasSameRoutes(as: plan)
        plan = new
        isMixing = true
        // Dragging a slider lands here many times a second, so skip asking Core Audio about anything.
        if onlyLevels { connect(plan) } else { reconcile() }
    }

    /// Close everything and hand each app its own playback back.
    package func stop() {
        isMixing = false
        reconcile()
    }

    /// Devices or processes came or went.
    package func refresh() {
        for runtime in outputs.values {
            runtime.retry.tryNow()
        }
        for runtime in sources.values {
            runtime.retry.tryNow()
        }
        reconcile()
    }

    /// Give everything that had been given up on another chance, as when the Mac wakes. Apps that have been heard stay
    /// muted, so nothing starts playing where it shouldn't.
    package func retry() {
        for history in sources.values.flatMap(\.captures).map(\.history) {
            history.rebuilds = 0
            history.rebuiltAt = -.infinity
        }
        refresh()
    }

    /// The user asked to start over with one app. Close its taps whether or not new ones will open, and let it play as
    /// usual until it is heard. Other apps are left alone.
    package func reconnect(_ source: String) {
        guard let runtime = sources[source], runtime.isApp else { return }
        proven.remove(source)
        runtime.retry.reset()
        close(runtime.captures, of: runtime)
        reconcile()
    }

    /// The audio server restarted, so nothing that was open still exists.
    package func reset() {
        backend.forgetProcesses()
        let resume = isMixing
        stop()
        isMixing = resume
        reconcile()
    }

    /// Change how often devices call back. They stay open, so apps stay muted and only a moment is lost.
    package func setBufferFrames(_ frames: Int) {
        let routes = outputs.values.flatMap(\.routes)
        routes.forEach { $0.gain = 0 }
        waitUntil { routes.allSatisfy { mm_send_is_silent($0.send) } }
        for unit in outputs.values.compactMap(\.unit) {
            unit.setBufferFrames(frames)
        }
        for unit in sources.values.flatMap(\.captures).map(\.unit) {
            unit.setBufferFrames(frames)
        }
        // Each route chooses its delay from the sizes in use when it starts again, so let the new ones settle in.
        if !routes.isEmpty { backend.wait(0.1) }
        connect(isMixing ? plan : RoutePlan())
    }

    /// Watch over open routes. Call every `tickInterval`.
    package func tick() {
        guard isMixing else { return }
        let now = backend.now
        observeCaptures(now: now)
        let justHeard = sources.values.contains { runtime in
            runtime.isApp && runtime.captures.contains { !$0.isLive && $0.heardAt != nil }
        }
        if justHeard || now - reconciledAt > 0.9 { reconcile() }
    }

    /// Some app is still playing outside the mixer, and should be taken over as soon as it is heard.
    package var tickInterval: Double {
        let isListening = sources.values.contains { runtime in
            runtime.isApp && runtime.captures.contains { !$0.isLive }
        }
        return isListening ? 0.05 : 1
    }

    package func statistics(output destination: RoutePlan.Destination) -> OutputStatistics? {
        guard let runtime = outputs[destination], let unit = runtime.unit else { return nil }
        let routes = runtime.routes.map { route in
            OutputStatistics.Route(id: route.id, source: route.source, send: mm_send_get_stats(route.send),
                                   capture: mm_capture_get_stats(route.capture.unit.capture))
        }
        return OutputStatistics(id: runtime.opened, mixer: mm_output_get_stats(unit.mixer), routes: routes)
    }

    // MARK: Reconciling

    private func reconcile() {
        let now = backend.now
        reconciledAt = now
        let wanted = isMixing ? plan : RoutePlan()
        restrict(to: wanted)
        let isMuting = sources.values.contains { $0.isApp && $0.captures.contains(where: \.isLive) }
        if isMixing, isMuting || !proven.isEmpty, backend.captureAllowed == false { releaseApps() }
        let processes = isMixing ? backend.processes : []
        let useful = usefulDestinations(in: wanted, processes: processes)
        observeCaptures(now: now)

        close(notIn: wanted, useful: useful, processes: processes, now: now)
        openOutputs(useful, now: now)
        openCaptures(for: wanted, processes: processes, now: now)
        connect(wanted)
        publishMeters(wanted)
        status.isMixing = isMixing
        status.outputs = Dictionary(uniqueKeysWithValues: wanted.outputs.map {
            ($0.id, state(of: $0.destination, isUseful: useful.contains($0.destination)))
        })
        status.sources = Dictionary(uniqueKeysWithValues: wanted.sources.map {
            ($0.id, sources[$0.id]?.state ?? .idle)
        })
    }

    private func observeCaptures(now: Double) {
        for runtime in sources.values {
            runtime.captures.forEach { $0.observe(now: now) }
        }
    }

    /// Connected outputs that something could be heard on. An open device uses power, and wakes displays and
    /// headphones, so leave the rest closed.
    private func usefulDestinations(in wanted: RoutePlan, processes: [AudioProcess]) -> Set<RoutePlan.Destination> {
        let apps = Set(processes.map(\.app.bundleID))
        let present = Set(wanted.sources.filter { source in
            switch source.kind {
            case let .app(bundleID, _): apps.contains(bundleID)
            case let .input(uid, _): backend.microphoneAllowed && backend.isConnected(input: uid)
            }
        }.map(\.id))
        return Set(wanted.outputs.filter { output in
            output.sends.contains { present.contains($0.source) } && backend.isConnected(output.destination)
        }.map(\.destination))
    }

    private func close(
        notIn wanted: RoutePlan,
        useful: Set<RoutePlan.Destination>,
        processes: [AudioProcess],
        now: Double
    ) {
        let closingOutputs = outputs.filter { destination, runtime in
            guard useful.contains(destination) else { return true }
            return runtime.unit.map { !$0.isHealthy || isStalled(runtime, unit: $0, now: now) } ?? false
        }
        let kinds = Dictionary(uniqueKeysWithValues: wanted.sources.map { ($0.id, $0.kind) })
        let closing = capturesToClose(in: wanted, without: Set(closingOutputs.keys), processes: processes, now: now)
        if closingOutputs.isEmpty, closing.isEmpty {
            sources = sources.filter { kinds[$0.key] != nil }
            return
        }

        remove(captures: closing, outputs: Set(closingOutputs.keys))
        for (destination, runtime) in closingOutputs {
            runtime.unit?.close()
            runtime.unit = nil
            if !useful.contains(destination) { outputs[destination] = nil }
        }
        for (id, runtime) in sources {
            runtime.captures = runtime.captures.filter { capture in
                guard closing.contains(ObjectIdentifier(capture)) else { return true }
                capture.unit.close()
                return false
            }
            if kinds[id] == nil { sources[id] = nil }
        }
    }

    private func capturesToClose(in wanted: RoutePlan, without closingOutputs: Set<RoutePlan.Destination>,
                                 processes: [AudioProcess], now: Double) -> Set<ObjectIdentifier> {
        // By app as well as by process, because the audio server reuses its numbers when it restarts.
        let running = Dictionary(grouping: processes, by: \.app.bundleID).mapValues { Set($0.map(\.id)) }
        let everyone = Set(processes.map(\.id))
        let kinds = Dictionary(uniqueKeysWithValues: wanted.sources.map { ($0.id, $0.kind) })
        var result: Set<ObjectIdentifier> = []
        for (id, runtime) in sources {
            for capture in runtime.captures {
                let keep = switch runtime.kind {
                case let .app(bundleID, _):
                    // Some of its processes may have quit, but none may have turned into another app's.
                    !capture.processes.isDisjoint(with: running[bundleID] ?? []) &&
                        capture.processes.isDisjoint(with: everyone.subtracting(running[bundleID] ?? []))
                case let .input(uid, _):
                    backend.isConnected(input: uid) && backend.microphoneAllowed && capture.unit.isHealthy &&
                        now - capture.advancedAt <= 3 && isNeeded(id, in: wanted, ignoring: closingOutputs)
                }
                if kinds[id] != runtime.kind || !keep { result.insert(ObjectIdentifier(capture)) }
            }
        }
        return result
    }

    /// Fade out everything that uses these, then disconnect it. Other routes carry on.
    func remove(captures: Set<ObjectIdentifier>, outputs closing: Set<RoutePlan.Destination>) {
        var fading: [() -> Bool] = []
        for (destination, runtime) in outputs {
            guard let unit = runtime.unit else { continue }
            if closing.contains(destination) {
                mm_output_set_gain(unit.mixer, 0)
                if unit.isHealthy { fading.append { mm_output_is_silent(unit.mixer) } }
            }
            for route in runtime.routes where captures.contains(ObjectIdentifier(route.capture)) {
                route.gain = 0
                if unit.isHealthy { fading.append { mm_send_is_silent(route.send) } }
            }
        }
        waitUntil { fading.allSatisfy { $0() } }
        // Meters read these units from another thread. Take them away first.
        publishMeters(RoutePlan())
        for (destination, runtime) in outputs {
            let kept = closing.contains(destination)
                ? [] : runtime.routes.filter { !captures.contains(ObjectIdentifier($0.capture)) }
            setRoutes(kept, on: runtime)
        }
    }

    private func isStalled(_ runtime: OutputRuntime, unit: OutputUnit, now: Double) -> Bool {
        let callbacks = mm_output_get_stats(unit.mixer).callbacks
        if callbacks != runtime.callbacks {
            runtime.callbacks = callbacks
            runtime.advancedAt = now
        }
        return now - runtime.advancedAt > 3
    }

    private func openOutputs(_ useful: Set<RoutePlan.Destination>, now: Double) {
        for destination in useful {
            let runtime = outputs[destination] ?? OutputRuntime()
            outputs[destination] = runtime
            guard runtime.unit == nil, runtime.retry.isDue(at: now) else { continue }
            do {
                let unit = try backend.openOutput(destination)
                // Levels are set on each route. This one is only for fading out when it closes.
                mm_output_set_gain(unit.mixer, 1)
                runtime.unit = unit
                runtime.opened = outputsOpened
                outputsOpened += 1
                runtime.callbacks = 0
                runtime.advancedAt = now
                runtime.retry.reset()
            } catch {
                runtime.retry.failed(error, at: now)
            }
        }
    }

    /// Whether an open output wants this input. Closing the last one closes the input in the same step.
    func isNeeded(_ source: String, in wanted: RoutePlan,
                  ignoring closing: Set<RoutePlan.Destination> = []) -> Bool {
        wanted.outputs.contains { output in
            output.sends.contains { $0.source == source } && !closing.contains(output.destination) &&
                outputs[output.destination]?.unit != nil
        }
    }
}

package struct OutputStatistics {
    package struct Route {
        /// Changes when the route is replaced, which starts its counts again.
        package let id: Int
        package let source: String
        package let send: mm_send_stats
        package let capture: mm_capture_stats

        package init(id: Int, source: String, send: mm_send_stats, capture: mm_capture_stats) {
            self.id = id
            self.source = source
            self.send = send
            self.capture = capture
        }
    }

    /// Changes when the output is reopened, which starts its counts again.
    package let id: Int
    package let mixer: mm_output_stats
    package let routes: [Route]

    package init(id: Int, mixer: mm_output_stats, routes: [Route]) {
        self.id = id
        self.mixer = mixer
        self.routes = routes
    }
}
