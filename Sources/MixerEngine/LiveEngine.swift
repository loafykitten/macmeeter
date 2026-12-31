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
        /// How many times an open device has changed, as when an interface moves its channels.
        package var deviceChanges = 0

        package init() {}
    }

    /// What the engine still has to do.
    private struct Request {
        /// The newest plan that can be used, or nil to stop.
        var change: (plan: RoutePlan?, endpoints: [Endpoint]?)?
        /// A plan that came after that and can't be. The engine only says why.
        var refused: RoutePlan?
    }

    package let meters: MeterHub

    // `queue` guards everything below except `pending`.
    private let queue = DispatchQueue(label: "MacMeeter.engine", qos: .userInitiated)
    private let backend: any AudioBackend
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
    private var watches: [PropertyWatch] = []
    private var serverRestarts = 0
    private var deviceChanges = 0
    private var isChangePending = false
    private var isProcessChangePending = false
    private var otherDevices: Set<AudioObjectID> = []
    private let pending = Mutex<Request?>(nil)

    private let levels: RouteLevels

    /// `onReport` runs on the engine's queue whenever something changes. Only tests need another backend.
    package init(bufferFrames: Int, backend makeBackend: (DispatchQueue) -> any AudioBackend = CoreAudioBackend.init,
                 onReport: @escaping @Sendable (Report) -> Void) {
        backend = makeBackend(queue)
        backend.bufferFrames = bufferFrames
        engine = MixerEngine(backend: backend)
        meters = engine.meters
        levels = engine.levels
        self.onReport = onReport
        queue.async { [self] in
            backend.onChange = { [weak self] in self?.openDeviceChanged() }
            backend.onProcessChange = { [weak self] in self?.processChanged() }
            backend.onProcessChangeAtOnce = { [levels] in levels.suspect($0) }
            startWatching()
            perform(checkingDriver: true) { _ in }
        }
    }

    /// Use this plan, or stop mixing if it is nil. Whatever it turns down goes down at once. The rest follows when the
    /// engine's queue gets to it, and then only the latest of several quick calls is applied.
    /// `endpoints` lists every virtual microphone that should exist, whether or not this plan feeds it. Nil leaves the
    /// driver alone.
    package func apply(_ plan: RoutePlan?, endpoints: [Endpoint]?) {
        let isRefused = plan?.problem != nil
        if !isRefused { levels.limit(to: plan ?? RoutePlan()) }
        let isIdle = pending.withLock { request in
            defer {
                // One that will be refused must not take the place of a good one that is still waiting.
                request = isRefused ? Request(change: request?.change, refused: plan)
                    : Request(change: (plan, endpoints ?? request?.change?.endpoints))
            }
            return request == nil
        }
        guard isIdle else { return }
        queue.async { [self] in
            let request = pending.withLock { request in
                defer { request = nil }
                return request
            }
            guard let request else { return }
            var endpointsChanged = false
            if let endpoints = request.change?.endpoints, endpoints != self.endpoints {
                self.endpoints = endpoints
                endpointsChanged = true
            }
            perform(checkingDriver: endpointsChanged) { engine in
                if let change = request.change {
                    if let plan = change.plan { engine.apply(plan) } else { engine.stop() }
                }
                if let refused = request.refused { engine.apply(refused) }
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
        onQueue { $0.statistics(output: output) }
    }

    /// Wait for everything asked so far, then look at the engine.
    func onQueue<Result>(_ body: (MixerEngine) -> Result) -> Result {
        queue.sync { body(engine) }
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
        new.deviceChanges = deviceChanges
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
        // The driver may have loaded since. It is quick to ask.
        let isDriverNew = endpoints?.isEmpty == false && report?.driver == .missing && VirtualAudio.state != .missing
        if isDriverNew {
            perform(checkingDriver: true) { $0.refresh() }
        } else if engine.status != report?.status {
            perform { _ in }
        } else {
            schedule()
        }
    }

    // MARK: Watching Core Audio

    /// Everything open on one device hears of a change to it. Look once for all of them.
    private func openDeviceChanged() {
        guard !isChangePending else { return }
        isChangePending = true
        queue.async { [self] in
            isChangePending = false
            deviceChanges += 1
            perform { $0.somethingChanged() }
        }
    }

    /// One process starting to play brings several changes, so look once for all of them.
    private func processChanged() {
        guard !isProcessChangePending else { return }
        isProcessChangePending = true
        queue.async { [self] in
            isProcessChangePending = false
            perform { $0.somethingChanged() }
        }
    }

    /// Listeners and process settings don't survive the audio server restarting, so this runs again when it does.
    private func startWatching() {
        watches = []
        // Open devices normally keep a Mac awake. MacMeeter's are open all day, so leave that to the apps it mixes.
        try? AudioHardwareSystem.shared.setAllowsSleeping(true)
        otherDevices = CoreAudioBackend.otherDevices()
        watch(kAudioHardwarePropertyDevices) { engine in
            // Every tap comes with a device of its own. Taking that for news would try whatever failed again at once,
            // for ever.
            let devices = CoreAudioBackend.otherDevices()
            guard devices != engine.otherDevices else { return }
            engine.otherDevices = devices
            engine.perform(checkingDriver: true) { $0.refresh() }
        }
        watch(kAudioHardwarePropertyProcessObjectList) { $0.perform { $0.refresh() } }
        // The driver can take a while to load after the audio server has started. Without microphones to publish, it
        // adds
        // no devices, so nothing else announces it.
        watch(kAudioHardwarePropertyPlugInList) { $0.perform(checkingDriver: true) { $0.refresh() } }
        watch(kAudioHardwarePropertyServiceRestarted) { engine in
            engine.serverRestarts += 1
            engine.startWatching()
            engine.perform(checkingDriver: true) { $0.reset() }
        }
    }

    private func watch(_ selector: AudioObjectPropertySelector, _ change: @escaping (LiveEngine) -> Void) {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let watch = PropertyWatch(system, PropertyAddress(selector), queue: queue) { [weak self] in
            if let self { change(self) }
        }
        if let watch { watches.append(watch) }
    }
}
