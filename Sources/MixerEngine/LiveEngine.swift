import CoreAudio
import Foundation
import MixerKernel
import Synchronization

/// Runs the mixer on its own queue, so a slow device never holds up the interface.
package final class LiveEngine: @unchecked Sendable {
    package struct Report: Equatable {
        package var status = EngineStatus()
        package var driver = DriverState.missing
        /// Why the driver's microphones don't match the profiles, if they don't.
        package var endpointProblem: String?
        /// How many times the audio server has restarted. Anything listening to it has to start over.
        package var serverRestarts = 0

        package init() {}
    }

    private struct Request {
        var plan: RoutePlan?
        var endpoints: [Endpoint]?
    }

    package let meters: MeterHub

    // `queue` guards everything below except `pending`.
    private let queue = DispatchQueue(label: "MacMeeter.engine", qos: .userInitiated)
    private let backend: CoreAudioBackend
    private let engine: MixerEngine
    private let onReport: @Sendable (Report) -> Void
    private var report: Report?
    private var timer: DispatchSourceTimer?
    private var timerInterval = 0.0
    private var activity: NSObjectProtocol? {
        didSet { if let oldValue { ProcessInfo.processInfo.endActivity(oldValue) } }
    }

    /// Nil until the profiles have said. Publishing an empty list would take microphones away from apps using them.
    private var endpoints: [Endpoint]?
    private var watches: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var serverRestarts = 0
    private let pending = Mutex<Request?>(nil)

    /// `onReport` runs on the engine's queue whenever something changes.
    package init(bufferFrames: Int, onReport: @escaping @Sendable (Report) -> Void) {
        backend = CoreAudioBackend(queue: queue)
        backend.bufferFrames = bufferFrames
        engine = MixerEngine(backend: backend)
        meters = engine.meters
        self.onReport = onReport
        queue.async { [self] in
            backend.onChange = { [weak self] in self?.perform { $0.refresh() } }
            startWatching()
            perform(checkingDriver: true) { _ in }
        }
    }

    /// Use this plan, or stop mixing if it is nil. Only the latest of several quick calls is applied.
    /// `endpoints` lists every virtual microphone that should exist, whether or not this plan feeds it. Nil leaves the
    /// driver alone.
    package func apply(_ plan: RoutePlan?, endpoints: [Endpoint]?) {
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
        queue.async { [self] in perform(checkingDriver: true) { $0.retry() } }
    }

    /// Start over with one app, which plays as usual until it is heard.
    package func reconnect(_ source: String) {
        queue.async { [self] in perform { $0.reconnect(source) } }
    }

    package func setBufferFrames(_ frames: Int) {
        queue.async { [self] in
            guard frames != backend.bufferFrames else { return }
            backend.bufferFrames = frames
            perform { $0.setBufferFrames(frames) }
        }
    }

    package func statistics(output: RoutePlan.Destination) -> OutputStatistics? {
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
        var new = report ?? Report()
        if checkingDriver {
            new.driver = VirtualAudio.state
            backend.canUseEndpoints = new.driver == .ready
            new.serverRestarts = serverRestarts
            new.endpointProblem = publishEndpoints(to: new.driver)
        }
        change(engine)
        new.status = engine.status
        if new != report {
            report = new
            onReport(new)
        }
        schedule()
    }

    private func publishEndpoints(to driver: DriverState) -> String? {
        guard driver == .ready, let endpoints else { return nil }
        do {
            try VirtualAudio.publish(endpoints)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Keep one steady timer. Edits must not put it off, or dragging a slider would hold up every check.
    private func schedule() {
        guard engine.status.isMixing else {
            timer?.cancel()
            timer = nil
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
        let interval = engine.tickInterval
        guard timer == nil || interval != timerInterval else { return }
        timer?.cancel()
        let new = DispatchSource.makeTimerSource(queue: queue)
        new.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(10))
        new.setEventHandler { [weak self] in self?.tick() }
        new.resume()
        timer = new
        timerInterval = interval
    }

    private func tick() {
        engine.tick()
        if engine.status != report?.status { perform { _ in } } else { schedule() }
    }

    // MARK: Watching Core Audio

    /// Listeners and process settings don't survive the audio server restarting, so this runs again when it does.
    private func startWatching() {
        stopWatching()
        // Open devices normally keep a Mac awake. MacMeeter's are open all day, so leave that to the apps it mixes.
        try? AudioHardwareSystem.shared.setAllowsSleeping(true)
        watch(kAudioHardwarePropertyDevices) { $0.perform(checkingDriver: true) { $0.refresh() } }
        watch(kAudioHardwarePropertyProcessObjectList) { $0.perform { $0.refresh() } }
        watch(kAudioHardwarePropertyServiceRestarted) { engine in
            engine.serverRestarts += 1
            engine.startWatching()
            engine.perform(checkingDriver: true) { $0.reset() }
        }
    }

    private func watch(_ selector: AudioObjectPropertySelector, _ change: @escaping (LiveEngine) -> Void) {
        var address = PropertyAddress(selector)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            if let self { change(self) }
        }
        let system = AudioObjectID(kAudioObjectSystemObject)
        if AudioObjectAddPropertyListenerBlock(system, &address, queue, listener) == noErr {
            watches.append((address, listener))
        }
    }

    private func stopWatching() {
        for (address, listener) in watches {
            var address = address
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
        }
        watches = []
    }

    deinit {
        stopWatching()
    }
}
