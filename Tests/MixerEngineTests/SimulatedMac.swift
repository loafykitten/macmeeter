import AudioSimulation
import CoreAudio
import Foundation
@testable import MixerEngine
import MixerKernel

/// A Mac whose apps, microphones and outputs all run on simulated clocks. It keeps track of what each app would
/// be heard playing by itself, so tests can check that nothing is heard twice or left silent.
final class SimulatedMac: AudioBackend {
    struct OutputDevice {
        var rate = 48000.0
        var drift = 0.0
        var block = 512
    }

    struct InputDevice {
        var rate = 48000.0
        var drift = 0.0
        var channels = 1
        var names: [String]?
        var signal: (Double, Int) -> Float
    }

    final class App {
        let identity: AppIdentity
        var signal: (Double, Int) -> Float
        var isPlaying = true
        /// The endpoint it records from.
        var listensTo: String?

        init(_ bundleID: String, copy: String = "", isApp: Bool = true, signal: @escaping (Double, Int) -> Float) {
            identity = AppIdentity(
                bundleID: bundleID,
                name: bundleID,
                url: URL(filePath: "/Applications\(copy)/\(bundleID).app"),
                isApp: isApp
            )
            self.signal = signal
        }
    }

    var onChange: () -> Void = {}
    var onProcessChange: () -> Void = {}
    var onProcessChangeAtOnce: @Sendable (AudioObjectID) -> Void = { _ in }
    var watchesProcesses = false
    /// Whether macOS will say who is recording.
    var saysWhoListens = true
    var bufferFrames = 512
    var canUseEndpoints = true
    let simulation = Simulation()
    var outputDevices: [RoutePlan.Destination: OutputDevice] = [:]
    var inputDevices: [String: InputDevice] = [:]
    var apps: [AudioObjectID: App] = [:]
    /// Processes that are recording and can't be identified.
    var strangers: Set<AudioObjectID> = []
    var microphoneAllowed = true
    /// A denied permission delivers silence and no error. Whether a muting tap still mutes then isn't known, so take
    /// the
    /// worst case.
    var captureWorks = true
    var captureAllowed: Bool?
    /// Mimics the macOS fault that leaves taps silent. New ones work once it clears.
    var tapsAreStuck = false
    /// New taps open, but never call back.
    var newTapsAreFrozen = false
    /// Runs while a tap is opening, which can take a while on a real Mac.
    var whileOpeningTap: () -> Void = {}
    var failing: Set<String> = []
    /// If set, what a microphone or an app sounds like at a moment on this Mac's clock, by name.
    var soundAt: ((_ name: String, _ time: Double) -> Float)?

    private(set) var players: [RoutePlan.Destination: SimulatedOutput] = [:]
    /// The loudest thing on outputs that have closed since.
    private(set) var closedPeaks: [RoutePlan.Destination: Float] = [:]
    private(set) var openInputs: Set<String> = []
    private(set) var log: [String] = []
    private var generation = 0
    private var inputSources: [SimulatedSource] = []
    private struct WeakUnit<Unit: AnyObject> {
        weak var unit: Unit?
    }

    private var inputUnits: [WeakUnit<SimulatedCaptureUnit>] = []
    private var outputUnits: [RoutePlan.Destination: WeakUnit<SimulatedOutputUnit>] = [:]
    fileprivate var taps: [ObjectIdentifier: Tap] = [:]
    fileprivate struct Tap {
        let unit: SimulatedCaptureUnit
        let processes: Set<AudioObjectID>
        let muting: Bool
    }

    var processes: [AudioProcess] {
        apps.map { AudioProcess(id: $0.key, app: $0.value.identity, isPlaying: $0.value.isPlaying) }
    }

    func forgetProcesses() {
        log.append("forget processes")
    }

    /// A process starts or stops recording from an endpoint, and macOS says that it changed.
    func record(_ process: AudioObjectID, from endpoint: String?) {
        apps[process]?.listensTo = endpoint
        if watchesProcesses { onProcessChangeAtOnce(process) }
    }

    func listeners(to endpoint: String) -> Set<AudioObjectID>? {
        guard saysWhoListens else { return nil }
        return Set(apps.filter { $0.value.listensTo == endpoint }.keys).union(strangers)
    }

    var now: Double {
        simulation.now
    }

    func wait(_ seconds: Double) {
        simulation.run(seconds)
    }

    func isConnected(_ destination: RoutePlan.Destination) -> Bool {
        outputDevices[destination] != nil
    }

    func isConnected(input uid: String) -> Bool {
        inputDevices[uid] != nil
    }

    /// Whether this app can be heard outside the mixer.
    func playsDirectly(_ process: AudioObjectID) -> Bool {
        guard let app = apps[process], app.isPlaying else { return false }
        return !taps.values.contains { $0.muting && $0.processes.contains(process) }
    }

    func openOutput(_ destination: RoutePlan.Destination) throws -> OutputUnit {
        guard let device = outputDevices[destination] else { throw AudioFailure("gone") }
        guard !failing.contains("\(destination)") else { throw AudioFailure("The output would not open.") }
        log.append("open \(destination)")
        let unit = SimulatedOutputUnit(
            mac: self,
            destination: destination,
            mixer: SimulatedOutput.makeMixer(rate: device.rate)
        )
        let player = SimulatedOutput(playing: unit.mixer, drift: device.drift, block: device.block)
        players[destination] = player
        simulation.add(player)
        outputUnits[destination] = WeakUnit(unit: unit)
        return unit
    }

    fileprivate func close(_ destination: RoutePlan.Destination) {
        log.append("close \(destination)")
        guard let player = players.removeValue(forKey: destination) else { return }
        simulation.remove(player)
        closedPeaks[destination] = max(closedPeaks[destination] ?? 0, peak(player.left))
    }

    func openInput(uid: String, channels: InputChannels, layout: [String]) throws -> CaptureUnit {
        guard let device = inputDevices[uid] else { throw AudioFailure("gone") }
        let current = device.names ?? Array(repeating: "", count: device.channels)
        guard current.stillHave(channels, pickedFrom: layout) else { throw AudioFailure("The channels changed.") }
        guard !failing.contains(uid) else { throw AudioFailure("The input would not open.") }
        log.append("open input \(uid)")
        openInputs.insert(uid)
        let capture = Self.capture(
            rate: device.rate,
            channels: device.channels,
            left: channels.left,
            right: channels.right
        )
        weak var feeding: SimulatedSource?
        let source = SimulatedSource(feeding: capture, drift: device.drift,
                                     channels: device.channels) { [weak self] time, channel in
            if let self, let sound = soundAt, let feeding { return sound(uid, capturedAt(time, by: feeding)) }
            return self?.inputDevices[uid]?.signal(time, channel) ?? 0
        }
        feeding = source
        simulation.add(source)
        inputSources.append(source)
        let unit = SimulatedCaptureUnit(mac: self, source: source, input: uid)
        inputUnits.append(WeakUnit(unit: unit))
        return unit
    }

    func openTap(on processes: Set<AudioObjectID>, muting: Bool) throws -> CaptureUnit {
        guard !failing.contains("tap") else { throw AudioFailure("The tap would not open.") }
        log.append("tap \(processes.sorted()) muting: \(muting)")
        whileOpeningTap()
        let capture = Self.capture(rate: 48000, channels: 2, left: 0, right: 1)
        let generation = generation
        weak var feeding: SimulatedSource?
        let source = SimulatedSource(feeding: capture) { [weak self] time, channel in
            guard let self, captureWorks, !tapsAreStuck, generation == self.generation else { return 0 }
            return processes.reduce(0) { total, process in
                guard let app = self.apps[process], app.isPlaying else { return total }
                if let sound = self.soundAt, let feeding {
                    return total + sound(app.identity.bundleID, self.capturedAt(time, by: feeding))
                }
                return total + app.signal(time, channel)
            }
        }
        feeding = source
        if !newTapsAreFrozen { simulation.add(source) }
        let unit = SimulatedCaptureUnit(mac: self, source: source, input: nil)
        taps[ObjectIdentifier(unit)] = Tap(unit: unit, processes: processes, muting: muting)
        return unit
    }

    /// When a frame of the block being delivered now was captured. `time` counts from the source's first frame.
    private func capturedAt(_ time: Double, by source: SimulatedSource) -> Double {
        now - (Double(source.frame + source.block) / source.nominalRate - time) * source.nominalRate / source.actualRate
    }

    private static func capture(rate: Double, channels: Int, left: Int, right: Int) -> OpaquePointer {
        let stride = UInt32(channels)
        return mm_capture_create(rate, mm_channel(buffer: 0, offset: UInt32(left), stride: stride),
                                 mm_channel(buffer: 0, offset: UInt32(right), stride: stride))!
    }

    fileprivate func close(_ unit: SimulatedCaptureUnit) {
        simulation.remove(unit.source)
        taps[ObjectIdentifier(unit)] = nil
        if let input = unit.input {
            openInputs.remove(input)
            log.append("close input \(input)")
        }
    }

    /// Silence the taps that are open now, for good. Ones opened later work.
    func stopHearing() {
        generation += 1
    }

    /// The device that times the taps changed, so each stops listening. It goes on muting its app until it is closed.
    func breakTaps() {
        for tap in taps.values {
            mm_capture_hold(tap.unit.capture)
            tap.unit.isBroken = true
        }
        onChange()
    }

    func breakInputs() {
        inputUnits.compactMap(\.unit).forEach { $0.isBroken = true }
    }

    func breakOutput(_ destination: RoutePlan.Destination) {
        outputUnits[destination]?.unit?.isBroken = true
    }

    /// The taps stop calling back without a word.
    func freezeTaps() {
        taps.values.forEach { simulation.remove($0.unit.source) }
    }

    /// Stop every input calling back, as a wedged device does.
    func freezeInputs() {
        inputSources.forEach(simulation.remove)
    }

    func forget() {
        players.values.forEach { $0.forget() }
        closedPeaks = [:]
        log = []
    }
}

private final class SimulatedOutputUnit: OutputUnit {
    private let mac: SimulatedMac
    private let destination: RoutePlan.Destination
    var isBroken = false

    init(mac: SimulatedMac, destination: RoutePlan.Destination, mixer: OpaquePointer) {
        self.mac = mac
        self.destination = destination
        super.init(mixer: mixer)
    }

    override var isHealthy: Bool {
        !isBroken
    }

    override func setBufferFrames(_ frames: Int) {
        mac.players[destination]?.block = frames
    }

    override func close() {
        mac.close(destination)
    }
}

private final class SimulatedCaptureUnit: CaptureUnit {
    let source: SimulatedSource
    let input: String?
    var isBroken = false
    private let mac: SimulatedMac

    init(mac: SimulatedMac, source: SimulatedSource, input: String?) {
        self.mac = mac
        self.source = source
        self.input = input
        super.init(capture: source.capture)
    }

    override var isHealthy: Bool {
        !isBroken
    }

    override func setBufferFrames(_ frames: Int) {
        source.block = frames
    }

    override func close() {
        mac.close(self)
    }
}
