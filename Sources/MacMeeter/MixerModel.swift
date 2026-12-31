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
    @ObservationIgnored private var sliders: [LevelKey: [WeakSlider]] = [:]
    /// Called when a slider moves, which nothing else announces. For remotes.
    @ObservationIgnored var onLevel: ((LevelKey, Int) -> Void)?
    /// Goes up when the window has to redraw.
    private var revision = 0
    /// Nil until the engine has looked at this Mac.
    private(set) var report: LiveEngine.Report?
    private(set) var isMixing: Bool
    private(set) var latency: Latency
    private(set) var runningApps: [AppInfo] = []
    var notice: ProfileStore.Notice?

    private static let mixingKey = "isMixing"
    private static let latencyKey = "latency"

    var profiles: Profiles {
        get {
            _ = revision
            return stored
        }
        set {
            stored = newValue
            revision &+= 1
            showAllLevels()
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
            guard !source.isInput else { return false }
            // In all of these the app itself is muted.
            return switch report?.status.sources[source.rawValue] {
            case .running, .quiet, .partial: true
            default: false
            }
        }
    }

    /// Whether some added app may be heard outside the mix: not captured yet, not all of it, or not at all.
    var appsMayPlayOutside: Bool {
        let session = profiles.mix.session
        return profiles.mix.sources.contains { source in
            !source.isInput && (report?.status.isMixing != true || session.waiting.contains(source) ||
                session.problems[source] != nil || session.partial[source.rawValue] != nil)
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
        let deviceChanged = new.deviceChanges != (report?.deviceChanges ?? 0)
        let failures = inputFailures(new)
        let inputFailed = !failures.isEmpty && failures != report.map(inputFailures)
        report = new
        showReport()
        if serverRestarted {
            // Listeners don't survive the audio server restarting, and devices may have changed meanwhile.
            if hardwareTask != nil { watchHardware() }
        }
        // It may have moved its channels, which nothing else announces.
        if serverRestarted || deviceChanged || inputFailed { refreshDevices() }
    }

    /// Why each input that couldn't be opened wasn't.
    private func inputFailures(_ report: LiveEngine.Report) -> [Source: String] {
        var failures: [Source: String] = [:]
        for source in stored.mix.sources where source.isInput {
            if case let .failed(message) = report.status.sources[source.rawValue] { failures[source] = message }
        }
        return failures
    }

    private func showReport() {
        guard let report else { return }
        let session = Session(report: report, mix: stored.mix)
        if session != stored.mix.session {
            stored.mix.session = session
            revision &+= 1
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
                ProcessDirectory().read().filter(\.app.isApp)
                    .map { AppInfo(bundleID: $0.app.bundleID, name: $0.app.name) }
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

// MARK: Levels

/// A slider moves many times a second, so its level goes straight to the sliders that show it. Everything else redraws
/// the
/// window.
extension MixerModel {
    func level(_ key: LevelKey) -> Int {
        switch key {
        case let .send(source, bus): stored.mix.send(source, bus).level
        case let .output(bus): stored.mix.busMix(bus).level
        }
    }

    func setLevel(_ level: Int, for key: LevelKey) {
        let wasZero = self.level(key) == 0
        switch key {
        case let .send(source, bus): stored.mix.setLevel(level, source, bus)
        case let .output(bus): stored.mix.setOutputLevel(level, bus)
        }
        showLevels(for: key)
        onLevel?(key, self.level(key))
        // What an output carries leaves out sources at 0%, and the demo's meters follow every level.
        if isDemo || wasZero != (self.level(key) == 0) { revision &+= 1 }
        saver.schedule(stored)
        applyToEngine()
    }

    func add(_ slider: LevelSliderView, for key: LevelKey) {
        sliders[key, default: []].append(WeakSlider(view: slider))
    }

    func remove(_ slider: LevelSliderView, for key: LevelKey) {
        sliders[key]?.removeAll { $0.view == nil || $0.view === slider }
    }

    private func showLevels(for key: LevelKey) {
        for slider in sliders[key] ?? [] {
            slider.view?.show(level(key))
        }
    }

    private func showAllLevels() {
        sliders.keys.forEach(showLevels)
    }
}

struct WeakSlider {
    weak var view: LevelSliderView?
}
