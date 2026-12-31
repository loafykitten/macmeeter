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
    package let levels = RouteLevels()
    package private(set) var status = EngineStatus()

    /// What the app asked for, and the same with the desktop replaced by its apps. Everything is opened and connected
    /// by
    /// the second.
    var plan = RoutePlan()
    var resolved = RoutePlan()
    private(set) var desktop = DesktopApps()
    var isMixing = false
    var sources: [String: SourceRuntime] = [:]
    var outputs: [RoutePlan.Destination: OutputRuntime] = [:]

    /// Apps that have been heard through a tap. Until then a denied permission, or a tap that doesn't work, would look
    /// the same as a quiet app. So an app's taps listen without muting it, its routes stay silent, and it plays as
    /// usual.
    /// Once heard, it stays here through relaunches, new helpers and restarts, unless permission is taken away.
    var proven: Set<String> = []
    var reconciledAt = -Double.infinity
    var routesMade = 0
    var metersDirty = true
    private var outputsOpened = 0

    package init(backend: AudioBackend) {
        self.backend = backend
    }

    // MARK: Control

    package func apply(_ new: RoutePlan) {
        let onlyLevels = isMixing && new.hasSameRoutes(as: plan)
        let problem = onlyLevels ? new.gainsProblem : new.problem
        status.refusal = problem
        guard problem == nil else { return }
        plan = new
        isMixing = true
        // Dragging a slider lands here many times a second, so skip asking Core Audio about anything.
        if onlyLevels {
            resolved = plan.replacingDesktop(with: desktop)
            connect(resolved)
        } else {
            metersDirty = true
            reconcile()
        }
    }

    /// Close everything and hand each app its own playback back.
    package func stop() {
        isMixing = false
        metersDirty = true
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

    /// Something that is open has changed, or a process started or stopped playing or recording. Whatever failed before
    /// that stays on its own schedule, or a device that
    /// keeps stopping would be opened again and again.
    package func somethingChanged() {
        reconcile()
    }

    /// Give everything that had been given up on another chance, as when the Mac wakes. Apps that have been heard stay
    /// muted, so nothing starts playing where it shouldn't.
    package func retry() {
        for history in sources.values.flatMap(\.captures).map(\.history) {
            history.rebuilds = 0
            history.rebuiltAt = -.infinity
        }
        for runtime in sources.values {
            runtime.stallRetry.tryNow()
        }
        refresh()
    }

    /// The user asked to start over with one app. Close its taps whether or not new ones will open, and let it play as
    /// usual until it is heard. Other apps are left alone.
    package func reconnect(_ source: String) {
        let apps = runtimes(of: source).filter(\.isApp)
        guard !apps.isEmpty else { return }
        for runtime in apps {
            proven.remove(runtime.id)
            runtime.retry.reset()
            runtime.stallRetry.reset()
            runtime.stalled = []
            close(runtime.captures, of: runtime)
        }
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
        connect(resolved)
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
        metersDirty = true
        publishMeters(RoutePlan())
        for (destination, runtime) in outputs {
            let kept = closing.contains(destination)
                ? [] : runtime.routes.filter { !captures.contains(ObjectIdentifier($0.capture)) }
            setRoutes(kept, on: runtime)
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

// MARK: Reconciling

private extension MixerEngine {
    func reconcile() {
        let now = backend.now
        reconciledAt = now
        resolved = isMixing ? plan.replacingDesktop(with: desktop) : RoutePlan()
        restrict(to: resolved)
        observeCaptures(now: now)
        let trustsAnApp = !proven.isEmpty || sources.values.contains { runtime in
            runtime.isApp && runtime.captures.contains { $0.isLive || $0.heardAt != nil }
        }
        if isMixing, trustsAnApp, backend.captureAllowed == false { releaseApps() }
        let hasDesktop = isMixing && plan.desktopID != nil
        if backend.watchesProcesses != hasDesktop { backend.watchesProcesses = hasDesktop }
        let processes = isMixing ? backend.processes : []
        var byApp: [String: [AudioProcess]] = [:]
        var processApp: [AudioObjectID: String] = [:]
        byApp.reserveCapacity(processes.count)
        processApp.reserveCapacity(processes.count)
        for process in processes {
            byApp[process.app.bundleID, default: []].append(process)
            processApp[process.id] = process.app.bundleID
        }
        if hasDesktop {
            desktop = desktopApps(byApp, processApp: processApp)
            resolved = plan.replacingDesktop(with: desktop)
            // Some may have started listening to where they are being sent.
            restrict(to: resolved)
        }
        let wanted = resolved
        let useful = usefulDestinations(in: wanted, apps: byApp)
        close(notIn: wanted, useful: useful, processApp: processApp, now: now)
        openOutputs(useful, now: now)
        openCaptures(for: wanted, processesByApp: byApp, now: now)
        connect(wanted)
        if metersDirty {
            publishMeters(wanted)
            metersDirty = false
        }
        status.isMixing = isMixing
        var outputStates: [String: EngineStatus.OutputState] = [:]
        outputStates.reserveCapacity(wanted.outputs.count)
        for output in wanted.outputs {
            outputStates[output.id] = state(of: output.destination, isUseful: useful.contains(output.destination))
        }
        status.outputs = outputStates
        var sourceStates: [String: EngineStatus.SourceState] = [:]
        sourceStates.reserveCapacity(plan.sources.count)
        for source in isMixing ? plan.sources : [] {
            sourceStates[source.id] = source.kind == .desktop ? desktopState : sources[source.id]?.state ?? .idle
        }
        status.sources = sourceStates
    }

    func observeCaptures(now: Double) {
        for runtime in sources.values {
            runtime.captures.forEach { $0.observe(now: now) }
        }
    }

    /// Connected outputs that something could be heard on. An open device uses power, and wakes displays and
    /// headphones, so leave the rest closed.
    func usefulDestinations(
        in wanted: RoutePlan,
        apps: [String: [AudioProcess]]
    ) -> Set<RoutePlan.Destination> {
        var present = Set<String>(minimumCapacity: wanted.sources.count)
        for source in wanted.sources {
            let available = switch source.kind {
            case let .app(bundleID, _): apps[bundleID] != nil
            case .desktop: false
            case let .input(uid, _, _): backend.microphoneAllowed && backend.isConnected(input: uid)
            }
            if available { present.insert(source.id) }
        }
        var result = Set<RoutePlan.Destination>(minimumCapacity: wanted.outputs.count)
        for output in wanted.outputs
            where output.sends.contains(where: { present.contains($0.source) }) &&
            backend.isConnected(output.destination) {
            result.insert(output.destination)
        }
        return result
    }

    func outputsToClose(
        useful: Set<RoutePlan.Destination>,
        now: Double
    ) -> [RoutePlan.Destination: OutputRuntime] {
        var result: [RoutePlan.Destination: OutputRuntime] = [:]
        for (destination, runtime) in outputs {
            let shouldClose = !useful.contains(destination) ||
                (runtime.unit.map { !$0.isHealthy || isStalled(runtime, unit: $0, now: now) } ?? false)
            if shouldClose { result[destination] = runtime }
        }
        return result
    }

    func close(
        notIn wanted: RoutePlan,
        useful: Set<RoutePlan.Destination>,
        processApp: [AudioObjectID: String],
        now: Double
    ) {
        let closingOutputs = outputsToClose(useful: useful, now: now)
        var kinds: [String: RoutePlan.Kind] = [:]
        kinds.reserveCapacity(wanted.sources.count)
        for source in wanted.sources {
            kinds[source.id] = source.kind
        }
        let closingKeys = closingOutputs.isEmpty ? Set<RoutePlan.Destination>() : Set(closingOutputs.keys)
        let closing = capturesToClose(in: wanted, kinds: kinds, without: closingKeys, processApp: processApp, now: now)
        if closingOutputs.isEmpty, closing.isEmpty {
            if sources.count != kinds.count || sources.keys.contains(where: { kinds[$0] == nil }) {
                sources = sources.filter { kinds[$0.key] != nil }
                metersDirty = true
            }
            return
        }

        metersDirty = true
        remove(captures: closing, outputs: closingKeys)
        for (destination, runtime) in closingOutputs {
            runtime.unit?.close()
            runtime.unit = nil
            if useful.contains(destination) { runtime.retry.stopped(at: now) } else { outputs[destination] = nil }
        }
        for (id, runtime) in sources {
            runtime.captures = runtime.captures.filter { capture in
                guard closing.contains(ObjectIdentifier(capture)) else { return true }
                let hasStopped = !capture.unit.isHealthy || now - capture.advancedAt > 3
                if !runtime.isApp, hasStopped { runtime.retry.stopped(at: now) }
                capture.unit.close()
                return false
            }
            if kinds[id] == nil { sources[id] = nil }
        }
    }

    func isStalled(_ runtime: OutputRuntime, unit: OutputUnit, now: Double) -> Bool {
        let callbacks = mm_output_get_stats(unit.mixer).callbacks
        if callbacks != runtime.callbacks {
            runtime.callbacks = callbacks
            runtime.advancedAt = now
        }
        return now - runtime.advancedAt > 3
    }

    func openOutputs(_ useful: Set<RoutePlan.Destination>, now: Double) {
        for destination in useful {
            let runtime = outputs[destination] ?? OutputRuntime()
            outputs[destination] = runtime
            guard runtime.unit == nil, runtime.retry.isDue(at: now) else { continue }
            do {
                let unit = try backend.openOutput(destination)
                // Levels are set on each route. This one is only for fading out when it closes.
                mm_output_set_gain(unit.mixer, 1)
                runtime.unit = unit
                metersDirty = true
                runtime.opened = outputsOpened
                outputsOpened += 1
                runtime.callbacks = 0
                // Opening it, or something before it, can have taken a while. That mustn't count against it.
                runtime.advancedAt = backend.now
                runtime.retry.opened(at: backend.now)
            } catch {
                runtime.retry.failed(error, at: backend.now)
            }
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
