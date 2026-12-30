import CoreAudio
import Foundation
import MixerKernel

/// Keeps the open devices matching the latest plan. Not thread-safe: `LiveEngine` runs it on one queue.
///
/// Every source has its own capture and every output its own callback, so opening, closing or losing one never
/// interrupts another. Anything about to be removed fades out first.
package final class MixerEngine {
    private let backend: AudioBackend
    package let meters = MeterHub()
    package private(set) var status = EngineStatus()

    private var plan = RoutePlan()
    private var isMixing = false
    private var sources: [String: SourceRuntime] = [:]
    private var outputs: [RoutePlan.Destination: OutputRuntime] = [:]

    /// Whether any tap has delivered sound. Until one has, a denied permission would look the same as a quiet app,
    /// so taps listen without muting and their routes stay silent. A refusal then leaves apps playing normally.
    private var captureProven = false
    private var reconciledAt = -Double.infinity

    private final class Capture {
        let unit: CaptureUnit
        let processes: Set<AudioObjectID>
        /// Whether the source's own playback is off, so its routes may be heard.
        let isLive: Bool
        let openedAt: Double
        var callbacks: UInt64 = 0
        var advancedAt: Double
        var signals: UInt64 = 0
        var heardAt: Double?

        init(unit: CaptureUnit, processes: Set<AudioObjectID> = [], isLive: Bool, now: Double) {
            self.unit = unit
            self.processes = processes
            self.isLive = isLive
            openedAt = now
            advancedAt = now
        }

        func observe(now: Double) {
            let stats = mm_capture_get_stats(unit.capture)
            if stats.callbacks != callbacks {
                callbacks = stats.callbacks
                advancedAt = now
            }
            if stats.signal_callbacks != signals {
                signals = stats.signal_callbacks
                heardAt = now
            }
        }
    }

    private final class SourceRuntime {
        var kind: RoutePlan.Kind
        var captures: [Capture] = []
        var state = EngineStatus.SourceState.idle
        var retry = Retry()
        var playingSince: Double?
        var rebuilds = 0
        var rebuiltAt = -Double.infinity

        init(kind: RoutePlan.Kind) {
            self.kind = kind
        }

        var isApp: Bool {
            if case .app = kind { true } else { false }
        }
    }

    private final class Route {
        let capture: Capture
        let send: OpaquePointer

        init?(capture: Capture, output: OutputUnit) {
            guard let send = mm_send_create(capture.unit.capture, mm_output_sample_rate(output.mixer)) else { return nil }
            self.capture = capture
            self.send = send
        }

        deinit {
            mm_send_free(send)
        }
    }

    private final class OutputRuntime {
        var unit: OutputUnit?
        var routes: [Route] = []
        var retry = Retry()
        var callbacks: UInt64 = 0
        var advancedAt = 0.0
    }

    /// Waits longer after each failure in a row.
    private struct Retry {
        private(set) var message: String?
        private var failures = 0
        private var next = -Double.infinity

        func isDue(at now: Double) -> Bool {
            now >= next
        }

        mutating func failed(_ error: Error, at now: Double) {
            message = error.localizedDescription
            next = now + min(30, pow(2, Double(failures)))
            failures += 1
        }

        mutating func reset() {
            self = Retry()
        }

        mutating func tryNow() {
            next = -.infinity
        }
    }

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

    /// Devices or processes came or went, or the user asked to try again.
    package func refresh() {
        for runtime in outputs.values {
            runtime.retry.tryNow()
        }
        for runtime in sources.values {
            runtime.retry.tryNow()
        }
        reconcile()
    }

    /// The audio server restarted, so nothing that was open still exists.
    package func reset() {
        captureProven = false
        let resume = isMixing
        stop()
        isMixing = resume
        reconcile()
    }

    /// Watch over open routes. Call about once a second, or `tickInterval` apart.
    package func tick() {
        guard isMixing else { return }
        let now = backend.now
        for runtime in sources.values {
            runtime.captures.forEach { $0.observe(now: now) }
        }
        if !captureProven {
            captureProven = sources.values.contains { runtime in
                runtime.isApp && runtime.captures.contains { $0.heardAt != nil }
            }
            if !captureProven, now - reconciledAt < 1 { return }
        }
        reconcile()
    }

    /// The first sound from an app is what proves capture works, so look for it often until then.
    package var tickInterval: Double {
        let waiting = !captureProven && sources.values.contains { $0.isApp && !$0.captures.isEmpty }
        return waiting ? 0.05 : 1
    }

    package func statistics(output destination: RoutePlan.Destination) -> (output: mm_output_stats, sends: [mm_send_stats])? {
        guard let runtime = outputs[destination], let unit = runtime.unit else { return nil }
        return (mm_output_get_stats(unit.mixer), runtime.routes.map { mm_send_get_stats($0.send) })
    }

    // MARK: Reconciling

    private func reconcile() {
        let now = backend.now
        reconciledAt = now
        let wanted = isMixing ? plan : RoutePlan()
        let processes = isMixing ? backend.processes : []

        close(notIn: wanted, processes: processes, now: now)
        openOutputs(for: wanted, now: now)
        openCaptures(for: wanted, processes: processes, now: now)
        connect(wanted)
        publishMeters(wanted)
        status.isMixing = isMixing
        status.outputs = Dictionary(uniqueKeysWithValues: wanted.outputs.map { ($0.id, state(of: $0.destination)) })
        status.sources = Dictionary(uniqueKeysWithValues: wanted.sources.map {
            ($0.id, sources[$0.id]?.state ?? .idle)
        })
    }

    private func close(notIn wanted: RoutePlan, processes: [AudioProcess], now: Double) {
        let destinations = Set(wanted.outputs.map(\.destination))
        let closingOutputs = outputs.filter { destination, runtime in
            guard destinations.contains(destination), backend.isConnected(destination) else { return true }
            return runtime.unit.map { !$0.isHealthy || isStalled(runtime, unit: $0, now: now) } ?? false
        }
        let running = Set(processes.map(\.id))
        let kinds = Dictionary(uniqueKeysWithValues: wanted.sources.map { ($0.id, $0.kind) })
        var closingCaptures: Set<ObjectIdentifier> = []
        for (id, runtime) in sources {
            for capture in runtime.captures {
                let keep = switch runtime.kind {
                case .app: !capture.processes.isDisjoint(with: running)
                case let .input(uid, _): backend.isConnected(input: uid) && backend.microphoneAllowed &&
                    capture.unit.isHealthy && isNeeded(id, in: wanted, ignoring: Set(closingOutputs.keys))
                }
                if kinds[id] != runtime.kind || !keep { closingCaptures.insert(ObjectIdentifier(capture)) }
            }
        }
        if closingOutputs.isEmpty, closingCaptures.isEmpty {
            sources = sources.filter { kinds[$0.key] != nil }
            return
        }

        remove(captures: closingCaptures, outputs: Set(closingOutputs.keys))
        for (destination, runtime) in closingOutputs {
            runtime.unit?.close()
            runtime.unit = nil
            if !destinations.contains(destination) || !backend.isConnected(destination) { outputs[destination] = nil }
        }
        for (id, runtime) in sources {
            runtime.captures = runtime.captures.filter { capture in
                guard closingCaptures.contains(ObjectIdentifier(capture)) else { return true }
                capture.unit.close()
                return false
            }
            if kinds[id] == nil { sources[id] = nil }
        }
    }

    /// Fade out everything that uses these, then disconnect it. Other routes carry on.
    private func remove(captures: Set<ObjectIdentifier>, outputs closing: Set<RoutePlan.Destination>) {
        var fading: [() -> Bool] = []
        for (destination, runtime) in outputs {
            guard let unit = runtime.unit else { continue }
            if closing.contains(destination) {
                mm_output_set_gain(unit.mixer, 0)
                if unit.isHealthy { fading.append { mm_output_is_silent(unit.mixer) } }
            }
            for route in runtime.routes where captures.contains(ObjectIdentifier(route.capture)) {
                mm_send_set_gain(route.send, 0)
                if unit.isHealthy { fading.append { mm_send_is_silent(route.send) } }
            }
        }
        // A device that has stopped calling back never finishes its fade, so don't wait for long.
        var waited = 0.0
        while waited < 0.06, !fading.allSatisfy({ $0() }) {
            backend.wait(0.005)
            waited += 0.005
        }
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

    private func openOutputs(for wanted: RoutePlan, now: Double) {
        for output in wanted.outputs where backend.isConnected(output.destination) {
            let runtime = outputs[output.destination] ?? OutputRuntime()
            outputs[output.destination] = runtime
            guard runtime.unit == nil, runtime.retry.isDue(at: now) else { continue }
            do {
                runtime.unit = try backend.openOutput(output.destination)
                runtime.callbacks = 0
                runtime.advancedAt = now
                runtime.retry.reset()
            } catch {
                runtime.retry.failed(error, at: now)
            }
        }
    }

    private func openCaptures(for wanted: RoutePlan, processes: [AudioProcess], now: Double) {
        for source in wanted.sources {
            let runtime = sources[source.id] ?? SourceRuntime(kind: source.kind)
            runtime.kind = source.kind
            sources[source.id] = runtime
            if case let .app(bundleID, everyCopy) = source.kind {
                openTaps(for: runtime, everyCopy: everyCopy, processes: processes.filter { $0.app.bundleID == bundleID },
                         now: now)
            }
        }
        // Microphones come last, and only once an output that wants one is open.
        for source in wanted.sources {
            guard case let .input(uid, channels) = source.kind, let runtime = sources[source.id] else { continue }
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

        // A tap can't change which processes it covers, so each new one gets its own.
        let covered = runtime.captures.filter { $0.isLive == captureProven }.reduce(into: Set()) { $0.formUnion($1.processes) }
        let uncovered = Set(processes.map(\.id)).subtracting(covered)
        let stuck = stuckCaptures(of: runtime, now: now)
        let replacing = stuck.reduce(into: Set()) { $0.formUnion($1.processes) }.intersection(processes.map(\.id))
        let opening = uncovered.union(replacing)
        if !opening.isEmpty, runtime.retry.isDue(at: now) {
            do {
                let unit = try backend.openTap(on: opening, muting: captureProven)
                let capture = Capture(unit: unit, processes: opening, isLive: captureProven, now: now)
                runtime.retry.reset()
                // Open the new tap before closing what it replaces, so the app is never heard twice or let go.
                let replaced = runtime.captures.filter { old in stuck.contains { $0 === old } || old.isLive != captureProven }
                runtime.captures.append(capture)
                if !replaced.isEmpty {
                    connect(plan)
                    let ids = Set(replaced.map { ObjectIdentifier($0) })
                    remove(captures: ids, outputs: [])
                    replaced.forEach { $0.unit.close() }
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
        if let message = runtime.retry.message {
            runtime.state = .failed(message)
        } else if captureProven {
            runtime.state = .running
        } else {
            let silentFor = runtime.playingSince.map { now - max($0, runtime.captures.map(\.openedAt).min() ?? now) }
            runtime.state = (silentFor ?? 0) > 3 ? .noSignal : .waiting
        }
    }

    /// Taps that stopped calling back, or that deliver only silence from an app that was heard and is still playing.
    /// macOS 26 has a fault that causes the second. A quiet app looks the same, so give up after three rebuilds.
    private func stuckCaptures(of runtime: SourceRuntime, now: Double) -> [Capture] {
        for capture in runtime.captures where capture.heardAt.map({ $0 > runtime.rebuiltAt }) == true {
            runtime.rebuilds = 0
        }
        let mayRebuild = runtime.rebuilds < 3 && now - runtime.rebuiltAt > 30
        return runtime.captures.filter { capture in
            if !capture.unit.isHealthy { return true }
            if now - capture.advancedAt > 3, now - capture.openedAt > 3 { return mayRebuild }
            guard mayRebuild, let playingSince = runtime.playingSince, capture.isLive else { return false }
            guard let heardAt = capture.heardAt ?? (runtime.rebuilds > 0 ? capture.openedAt : nil) else { return false }
            return now - max(heardAt, playingSince) > 8
        }
    }

    private func openInput(_ uid: String, _ channels: InputChannels, for runtime: SourceRuntime, needed: Bool, now: Double) {
        guard backend.isConnected(input: uid) else {
            runtime.state = .disconnected
            runtime.retry.reset()
            return
        }
        guard needed else {
            runtime.state = .idle
            return
        }
        guard backend.microphoneAllowed else {
            runtime.state = .needsMicrophoneAccess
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

    /// Whether an open output wants this input. Closing the last one closes the input in the same step.
    private func isNeeded(_ source: String, in wanted: RoutePlan, ignoring closing: Set<RoutePlan.Destination> = []) -> Bool {
        wanted.outputs.contains { output in
            output.sends.contains { $0.source == source } && !closing.contains(output.destination) &&
                outputs[output.destination]?.unit != nil
        }
    }

    /// Give every open output a route from every capture its sends name, at the level the plan says.
    private func connect(_ wanted: RoutePlan) {
        for output in wanted.outputs {
            guard let runtime = outputs[output.destination], let unit = runtime.unit else { continue }
            var old = Dictionary(uniqueKeysWithValues: runtime.routes.map { (ObjectIdentifier($0.capture), $0) })
            var routes: [Route] = []
            var changed = false
            for send in output.sends where !output.excluded.contains(send.source) {
                for capture in sources[send.source]?.captures ?? [] {
                    let route: Route
                    if let existing = old.removeValue(forKey: ObjectIdentifier(capture)) {
                        route = existing
                    } else if let new = Route(capture: capture, output: unit) {
                        route = new
                        changed = true
                    } else {
                        continue
                    }
                    mm_send_set_gain(route.send, capture.isLive ? send.gain : 0)
                    routes.append(route)
                }
            }
            if !old.isEmpty {
                // These sends were switched off. Fade them while the rest carry on, then let them go.
                old.values.forEach { mm_send_set_gain($0.send, 0) }
                setRoutes(routes + old.values, on: runtime)
                var waited = 0.0
                while waited < 0.06, !old.values.allSatisfy({ mm_send_is_silent($0.send) }) {
                    backend.wait(0.005)
                    waited += 0.005
                }
                changed = true
            }
            if changed { setRoutes(routes, on: runtime) }
            mm_output_set_gain(unit.mixer, output.gain)
        }
    }

    private func setRoutes(_ routes: [Route], on runtime: OutputRuntime) {
        guard let unit = runtime.unit else {
            runtime.routes = []
            return
        }
        let sends = routes.map(\.send)
        // Returns once the audio thread has let go of the old set, so the old routes can be freed.
        let accepted = sends.withUnsafeBufferPointer { mm_output_set_sends(unit.mixer, $0.baseAddress, UInt32($0.count)) }
        if accepted { runtime.routes = routes }
    }

    private func publishMeters(_ wanted: RoutePlan) {
        var captures: [String: [OpaquePointer]] = [:]
        for source in wanted.sources {
            captures[source.id] = sources[source.id]?.captures.map(\.unit.capture)
        }
        var mixers: [String: OpaquePointer] = [:]
        for output in wanted.outputs {
            mixers[output.id] = outputs[output.destination]?.unit?.mixer
        }
        meters.update(sources: captures, outputs: mixers)
    }

    private func state(of destination: RoutePlan.Destination) -> EngineStatus.OutputState {
        guard backend.isConnected(destination) else { return .disconnected }
        guard let runtime = outputs[destination] else { return .disconnected }
        if let message = runtime.retry.message { return .failed(message) }
        return runtime.unit == nil ? .disconnected : .running
    }
}
