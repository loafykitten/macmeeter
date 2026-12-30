import CoreAudio
import Foundation
import MixerKernel
import Synchronization

/// Runs the mixer on its own queue, so a slow device never holds up the interface.
package final class LiveEngine: @unchecked Sendable {
    package struct Report: Equatable {
        package var status = EngineStatus()
        package var driver = DriverState.missing

        package init() {}
    }

    private struct Request {
        var plan: RoutePlan?
        var endpoints: [Endpoint]
    }

    package let meters: MeterHub

    // `queue` guards everything below except `pending`.
    private let queue = DispatchQueue(label: "MacMeeter.engine", qos: .userInitiated)
    private let backend: CoreAudioBackend
    private let engine: MixerEngine
    private let onReport: @Sendable (Report) -> Void
    private var report: Report?
    private var timer: DispatchSourceTimer?
    private var activity: NSObjectProtocol? {
        didSet { if let oldValue { ProcessInfo.processInfo.endActivity(oldValue) } }
    }

    private var endpoints: [Endpoint] = []
    private var watches: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private let pending = Mutex<Request?>(nil)

    /// `onReport` runs on the engine's queue whenever something changes.
    package init(bufferFrames: Int, onReport: @escaping @Sendable (Report) -> Void) {
        backend = CoreAudioBackend(queue: queue)
        backend.bufferFrames = bufferFrames
        engine = MixerEngine(backend: backend)
        meters = engine.meters
        self.onReport = onReport
        queue.async { [self] in
            // Open devices normally keep a Mac awake. MacMeeter's are open all day, so leave that to the apps it mixes.
            try? AudioHardwareSystem.shared.setAllowsSleeping(true)
            backend.onChange = { [weak self] in self?.perform { $0.refresh() } }
            watch(kAudioHardwarePropertyDevices) { $0.refresh() }
            watch(kAudioHardwarePropertyProcessObjectList) { $0.refresh() }
            watch(kAudioHardwarePropertyServiceRestarted) { $0.reset() }
            perform(checkingDriver: true) { _ in }
        }
    }

    /// Use this plan, or stop mixing if it is nil. Only the latest of several quick calls is applied.
    /// `endpoints` lists every virtual microphone that should exist, whether or not this plan feeds it.
    package func apply(_ plan: RoutePlan?, endpoints: [Endpoint]) {
        let isIdle = pending.withLock { request in
            defer { request = Request(plan: plan, endpoints: endpoints) }
            return request == nil
        }
        guard isIdle else { return }
        queue.async { [self] in
            let request = pending.withLock { request in
                defer { request = nil }
                return request
            }
            guard let request else { return }
            let endpointsChanged = request.endpoints != self.endpoints
            self.endpoints = request.endpoints
            perform(checkingDriver: endpointsChanged) { engine in
                if let plan = request.plan { engine.apply(plan) } else { engine.stop() }
            }
        }
    }

    /// Try anything that failed again, now.
    package func retry() {
        queue.async { [self] in perform(checkingDriver: true) { $0.refresh() } }
    }

    package func setBufferFrames(_ frames: Int) {
        queue.async { [self] in
            guard frames != backend.bufferFrames else { return }
            backend.bufferFrames = frames
            perform { $0.reset() }
        }
    }

    package func statistics(output: RoutePlan.Destination) -> (output: mm_output_stats, sends: [mm_send_stats])? {
        queue.sync { engine.statistics(output: output) }
    }

    /// Give apps their own playback back before quitting. macOS does the same if this runs out of time.
    package func shutDown(timeout: Double = 2) {
        pending.withLock { $0 = nil }
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
            timer?.cancel()
            engine.stop()
            done.signal()
        }
        _ = done.wait(timeout: .now() + timeout)
    }

    private func perform(checkingDriver: Bool = false, _ change: (MixerEngine) -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        change(engine)
        var new = report ?? Report()
        new.status = engine.status
        if checkingDriver {
            new.driver = VirtualAudio.state
            if new.driver != .missing { try? VirtualAudio.publish(endpoints) }
        }
        if new != report {
            report = new
            onReport(new)
        }
        schedule()
    }

    private func schedule() {
        timer?.cancel()
        timer = nil
        guard engine.status.isMixing else {
            activity = nil
            return
        }
        // With its window closed, macOS would otherwise slow these checks right down.
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep,
                reason: "Mixing audio"
            )
        }
        let new = DispatchSource.makeTimerSource(queue: queue)
        new.schedule(deadline: .now() + engine.tickInterval, leeway: .milliseconds(10))
        new.setEventHandler { [weak self] in self?.tick() }
        new.resume()
        timer = new
    }

    private func tick() {
        engine.tick()
        if engine.status != report?.status { perform { _ in } } else { schedule() }
    }

    private func watch(_ selector: AudioObjectPropertySelector, _ change: @escaping (MixerEngine) -> Void) {
        var address = PropertyAddress(selector)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.perform(checkingDriver: selector != kAudioHardwarePropertyProcessObjectList, change)
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener) ==
            noErr {
            watches.append((address, listener))
        }
    }

    deinit {
        for (address, listener) in watches {
            var address = address
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
        }
    }
}
