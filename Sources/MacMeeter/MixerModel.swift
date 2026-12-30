import AppKit
import AVFoundation
import CoreAudio
import MixerEngine
import SwiftUI
import UniformTypeIdentifiers

/// What the app needs from the audio engine. Tests record these calls instead of making sound.
protocol EngineControl: AnyObject, Sendable {
    func apply(_ plan: RoutePlan?, endpoints: [Endpoint]?)
    func retry()
    func reconnect(_ source: String)
    func setBufferFrames(_ frames: Int)
    func shutDown(timeout: Double)
}

extension LiveEngine: EngineControl {}

/// Frames per callback. Smaller buffers are heard sooner and leave less room for a busy Mac.
enum Latency: Int, CaseIterable {
    case low = 128, balanced = 256, safe = 512

    var name: String {
        switch self {
        case .low: "Low"
        case .balanced: "Balanced"
        case .safe: "Safe"
        }
    }
}

private enum LevelKey: Hashable {
    case send(Source, Bus)
    case output(Bus)
}

@MainActor
@Observable
private final class LevelBox {
    var value: Int

    init(_ value: Int) {
        self.value = value
    }
}

/// Owns the profiles for as long as the app runs, whether or not its window is open. Every edit goes through
/// `profiles`, which hands it to the saver and the engine as it happens.
@MainActor
@Observable
final class MixerModel {
    let isDemo: Bool
    /// Nil in the demo, which makes no sound.
    @ObservationIgnored private(set) var engine: (any EngineControl)?
    @ObservationIgnored private(set) var meters: MeterStore?
    @ObservationIgnored private let saver: ProfileSaver
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let readHardware: () throws -> Hardware
    @ObservationIgnored private var applied: (plan: RoutePlan?, endpoints: [Endpoint])?
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var hardwareTask: Task<Void, Never>?
    @ObservationIgnored private var askingForMicrophone = false

    @ObservationIgnored private var stored: Profiles
    @ObservationIgnored private var levelBoxes: [LevelKey: LevelBox] = [:]
    private var panelRevision = 0
    /// Nil until the engine has looked at this Mac.
    private(set) var report: LiveEngine.Report?
    private(set) var isMixing: Bool
    private(set) var latency: Latency
    private(set) var runningApps: [AppInfo] = []
    var notice: ProfileStore.Notice?

    private static let mixingKey = "isMixing"
    private static let latencyKey = "latency"

    /// Current profiles without registering panel-wide observation.
    var liveProfiles: Profiles {
        stored
    }

    var profiles: Profiles {
        get {
            _ = panelRevision
            return stored
        }
        set {
            let previous = stored
            stored = newValue
            publishChanges(from: previous, to: newValue)
            // What the last report means depends on the mix it is shown in.
            showReport()
            saver.schedule(newValue)
            applyToEngine()
        }
    }

    /// Device loading is synchronous here on purpose. Loading later briefly showed a blank window.
    init(
        store: ProfileStore,
        demo: Bool = false,
        readHardware: @escaping () throws -> Hardware = Hardware.read,
        center: NotificationCenter = .default
    ) {
        isDemo = demo
        let hardware = (try? readHardware()) ?? Hardware()
        let isNew = store.defaults.data(forKey: ProfileStore.key) == nil
        let loaded = demo && isNew ? .init(profiles: .demo(hardware: hardware)) : store.load(hardware: hardware)
        stored = loaded.profiles
        notice = loaded.notice
        // Remembered, so relaunching doesn't start a profile the user never chose.
        if !loaded.isSafeToStart { store.defaults.set(false, forKey: Self.mixingKey) }
        saver = ProfileSaver(store: store, center: center)
        defaults = store.defaults
        self.readHardware = readHardware
        isMixing = store.defaults.object(forKey: Self.mixingKey) as? Bool ?? true
        latency = Latency(rawValue: store.defaults.integer(forKey: Self.latencyKey)) ?? .balanced
        store.save(stored)
    }

    /// Start mixing for real. Call before showing a window, which looks different without live audio.
    func startLiveAudio() {
        let live = LiveEngine(bufferFrames: latency.rawValue) { [weak self] report in
            // The main queue keeps reports in order. Separate tasks might not.
            DispatchQueue.main.async { self?.receive(report) }
        }
        meters = MeterStore(hub: live.meters)
        attach(live)
    }

    func attach(_ engine: any EngineControl) {
        self.engine = engine
        applyToEngine()
        refreshApps()
    }

    /// Follow devices and apps as they come and go.
    func watch() {
        guard tasks.isEmpty else { return }
        watchHardware()
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            tasks.append(Task { [weak self] in
                for await _ in workspace.notifications(named: name).map({ _ in }) {
                    self?.refreshApps()
                }
            })
        }
        tasks.append(Task { [weak self] in
            for await _ in workspace.notifications(named: NSWorkspace.didWakeNotification).map({ _ in }) {
                self?.refreshDevices()
                self?.engine?.retry()
            }
        })
    }

    private func watchHardware() {
        hardwareTask?.cancel()
        hardwareTask = Task { [weak self] in
            for await _ in Hardware.changes() {
                self?.refreshDevices()
            }
        }
    }

    func saveNow() {
        saver.flush()
    }

    func backup(_ key: String) -> Data? {
        defaults.data(forKey: key)
    }

    func shutDown() {
        saver.flush()
        engine?.shutDown(timeout: 2)
    }

    // MARK: Actions

    func setMixing(_ mixing: Bool) {
        isMixing = mixing
        defaults.set(mixing, forKey: Self.mixingKey)
        applyToEngine()
    }

    func setLatency(_ new: Latency) {
        latency = new
        defaults.set(new.rawValue, forKey: Self.latencyKey)
        engine?.setBufferFrames(new.rawValue)
    }

    func retry() {
        refreshDevices()
        requestMicrophoneIfNeeded()
        engine?.retry()
    }

    /// Start over with one app that seems silent when it shouldn't be.
    func reconnect(_ source: Source) {
        engine?.reconnect(source.rawValue)
    }

    func refreshDevices() {
        guard let devices = try? readHardware() else { return }
        var updated = stored
        updated.updateHardware(devices)
        if updated != stored { profiles = updated }
    }

    /// Whether quitting now would make some app louder or move it to another output.
    var quittingChangesPlayback: Bool {
        !isDemo && isMixing && stored.mix.sources.contains { source in
            !source.isInput && report?.status.sources[source.rawValue] == .running
        }
    }

    // MARK: Engine

    private func applyToEngine() {
        guard let engine else { return }
        let plan = isMixing ? stored.mix.routePlan : nil
        let endpoints = stored.endpoints
        if let applied, applied.plan == plan, applied.endpoints == endpoints { return }
        applied = (plan, endpoints)
        engine.apply(plan, endpoints: endpoints)
        requestMicrophoneIfNeeded()
    }

    /// Ask only once an input is really being sent somewhere.
    private func requestMicrophoneIfNeeded() {
        guard engine is LiveEngine, isMixing, stored.mix.usesMicrophone, !askingForMicrophone,
              AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined else { return }
        askingForMicrophone = true
        Task {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            askingForMicrophone = false
            engine?.retry()
        }
    }

    /// Show what the engine says without treating it as an edit.
    func receive(_ new: LiveEngine.Report) {
        let serverRestarted = new.serverRestarts != (report?.serverRestarts ?? 0)
        report = new
        showReport()
        if serverRestarted {
            // Listeners don't survive the audio server restarting, and devices may have changed meanwhile.
            if hardwareTask != nil { watchHardware() }
            refreshDevices()
        }
    }

    private func showReport() {
        guard let report else { return }
        let session = Session(report: report, mix: stored.mix)
        if session != stored.mix.session {
            stored.mix.session = session
            panelRevision &+= 1
        }
    }

    // MARK: Apps

    /// Apps that could be added: anything with a window, and anything else that uses audio.
    var addableApps: [AppInfo] {
        (isDemo ? AppInfo.demo : runningApps).filter { stored.mix.channels[.app($0.bundleID)] == nil }
    }

    func refreshApps() {
        guard !isDemo else { return }
        AppIcons.forgetMissing()
        let regular = NSWorkspace.shared.runningApplications.compactMap { app -> AppInfo? in
            guard app.activationPolicy == .regular, let id = app.bundleIdentifier,
                  id != Bundle.main.bundleIdentifier
            else {
                return nil
            }
            return AppInfo(bundleID: id, name: app.localizedName ?? id)
        }
        Task {
            // Asking about every audio process can take a few milliseconds, so keep it off the main thread.
            let audible = await Task.detached {
                ProcessDirectory().read().map { AppInfo(bundleID: $0.app.bundleID, name: $0.app.name) }
            }.value
            var seen: Set<String> = []
            runningApps = (regular + audible).filter { seen.insert($0.bundleID).inserted }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    /// Add an app that isn't open.
    func addApp(at url: URL) {
        guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier,
              id != Bundle.main.bundleIdentifier else { return }
        let name = FileManager.default.displayName(atPath: url.path)
        profiles.mix.add(AppInfo(bundleID: id, name: name.hasSuffix(".app") ? String(name.dropLast(4)) : name))
    }
}

private extension MixerModel {
    func levelBox(for key: LevelKey, initial: Int) -> LevelBox {
        if let box = levelBoxes[key] { return box }
        let box = LevelBox(initial)
        levelBoxes[key] = box
        return box
    }

    func publishChanges(from previous: Profiles, to current: Profiles) {
        if !isDemo, let edit = singleLevelEdit(from: previous, to: current) {
            switch edit {
            case .unchanged:
                break
            case let .send(source, bus, level):
                if let box = levelBoxes[.send(source, bus)], box.value != level { box.value = level }
            case let .output(bus, level):
                if let box = levelBoxes[.output(bus)], box.value != level { box.value = level }
            }
            return
        }
        syncLevelBoxes()
        panelRevision &+= 1
    }

    func singleLevelEdit(from previous: Profiles, to current: Profiles) -> Mix.LevelEdit? {
        guard previous.selected == current.selected, previous.items.count == current.items.count else { return nil }
        for index in previous.items.indices {
            let old = previous.items[index]
            let new = current.items[index]
            if old.id == current.selected {
                guard new.id == old.id, old.name == new.name else { return nil }
                guard let edit = old.mix.singleLevelEdit(to: new.mix) else { return nil }
                for rest in previous.items.indices where rest > index {
                    if previous.items[rest] != current.items[rest] { return nil }
                }
                return edit
            } else if old != new {
                return nil
            }
        }
        return nil
    }

    func syncLevelBoxes() {
        let mix = stored.mix
        for (key, box) in levelBoxes {
            switch key {
            case let .send(source, bus):
                guard mix.channels[source] != nil, mix.outputs[bus] != nil else {
                    levelBoxes[key] = nil
                    continue
                }
                let level = mix.send(source, bus).level
                if box.value != level { box.value = level }
            case let .output(bus):
                guard let output = mix.outputs[bus] else {
                    levelBoxes[key] = nil
                    continue
                }
                if box.value != output.level { box.value = output.level }
            }
        }
    }
}

extension MixerModel {
    func sendLevel(_ source: Source, _ bus: Bus) -> Int {
        levelBox(for: .send(source, bus), initial: stored.mix.send(source, bus).level).value
    }

    func outputLevel(_ bus: Bus) -> Int {
        levelBox(for: .output(bus), initial: stored.mix.busMix(bus).level).value
    }
}
