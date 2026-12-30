import AVFoundation
import CoreAudio
import Foundation
import MixerKernel
import VirtualAudioDriver

/// Opens real devices and taps. Used only from the queue it is given.
package final class CoreAudioBackend: AudioBackend {
    /// Called on `queue` when an open device has changed and needs another look.
    var onChange: () -> Void = {}
    /// Frames per callback. Smaller is quicker to be heard and costs more CPU. Other apps keep their own size.
    package var bufferFrames = 256

    private let queue: DispatchQueue
    private let system = AudioHardwareSystem.shared
    private let directory = ProcessDirectory()

    package init(queue: DispatchQueue) {
        self.queue = queue
    }

    package var processes: [AudioProcess] {
        directory.read()
    }

    package var microphoneAllowed: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    package var now: Double {
        Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9
    }

    package func wait(_ seconds: Double) {
        Thread.sleep(forTimeInterval: seconds)
    }

    package func isConnected(_ destination: RoutePlan.Destination) -> Bool {
        isConnected(destination.uid)
    }

    package func isConnected(input uid: String) -> Bool {
        isConnected(uid)
    }

    private func isConnected(_ uid: String) -> Bool {
        (try? system.device(forUID: uid)?.isAlive) == true
    }

    private func device(_ uid: String) throws -> AudioHardwareDevice {
        guard let device = try system.device(forUID: uid) else { throw AudioFailure("The device is not connected.") }
        let owner = (try? device.hogModePID) ?? -1
        if owner != -1, owner != getpid() { throw AudioFailure("Another app has exclusive use of this device.") }
        return device
    }

    // MARK: Outputs

    package func openOutput(_ destination: RoutePlan.Destination) throws -> OutputUnit {
        let device = try device(destination.uid)
        let layout = try device.outputStreamConfiguration.map { Int($0.mNumberChannels) }
        let total = layout.reduce(0, +)
        guard total > 0 else { throw AudioFailure("This device has no output channels.") }
        try checkFormats(of: device, .output)
        // Channel numbers count from 1 here.
        let preferred = ((try? device.preferredOutputChannelsForStereo) ?? []).map { Int($0) - 1 }
        let pair = preferred.count == 2 && preferred.allSatisfy { (0 ..< total).contains($0) } ? preferred : [0, min(1, total - 1)]
        guard let left = Self.locate(pair[0], in: layout), let right = Self.locate(pair[1], in: layout) else {
            throw AudioFailure("This device’s channel layout is not supported.")
        }
        useBufferSize(on: device)
        guard let mixer = try mm_output_create(device.nominalSampleRate, left, right, pair[0] == pair[1]) else {
            throw AudioFailure("This device’s sample rate is not supported.")
        }
        let unit = LiveOutput(mixer: mixer)
        let inputs = ((try? device.inputStreamConfiguration) ?? []).count
        unit.session = try DeviceSession(device: device, callback: mm_output_ioproc, client: UnsafeMutableRawPointer(mixer),
                                         // Reading a device's inputs as well would need microphone access.
                                         inputs: Array(repeating: false, count: inputs), outputs: nil,
                                         queue: queue) { [weak self] in self?.onChange() }
        unit.graveyard = queue
        return unit
    }

    // MARK: Inputs

    package func openInput(uid: String, channels: InputChannels) throws -> CaptureUnit {
        let device = try device(uid)
        let layout = try device.inputStreamConfiguration.map { Int($0.mNumberChannels) }
        guard let left = Self.locate(channels.left, in: layout), let right = Self.locate(channels.right, in: layout) else {
            throw AudioFailure("The chosen channel is not on this device any more.")
        }
        try checkFormats(of: device, .input)
        useBufferSize(on: device)
        guard let capture = try mm_capture_create(device.nominalSampleRate, left, right) else {
            throw AudioFailure("This device’s sample rate is not supported.")
        }
        let unit = LiveCapture(capture: capture)
        let outputs = ((try? device.outputStreamConfiguration) ?? []).count
        unit.session = try DeviceSession(device: device, callback: mm_capture_ioproc, client: UnsafeMutableRawPointer(capture),
                                         inputs: layout.indices.map { $0 == Int(left.buffer) || $0 == Int(right.buffer) },
                                         outputs: Array(repeating: false, count: outputs),
                                         queue: queue) { [weak self] in self?.onChange() }
        unit.graveyard = queue
        return unit
    }

    // MARK: Taps

    package func openTap(on processes: Set<AudioObjectID>, muting: Bool) throws -> CaptureUnit {
        let description = CATapDescription(stereoMixdownOfProcesses: processes.sorted())
        // Muted only while MacMeeter reads it, so a crash or a hang gives the app its sound back.
        description.muteBehavior = muting ? .mutedWhenTapped : .unmuted
        return try open(description)
    }

    /// What these processes, and no others, actually play on one device. The live test measures with this.
    package func openTap(on processes: Set<AudioObjectID>, playingOn uid: String) throws -> CaptureUnit {
        try open(CATapDescription(processes: processes.sorted(), deviceUID: uid, stream: 0))
    }

    private func open(_ description: CATapDescription) throws -> CaptureUnit {
        let clock = try clockDevice()
        let clockInputs = ((try? clock.inputStreamConfiguration) ?? []).count
        description.name = "MacMeeter"
        description.uuid = UUID()
        description.isPrivate = true
        guard let tap = try system.makeProcessTap(description: description) else {
            throw AudioFailure("macOS would not capture this app.")
        }
        let teardown = Teardown()
        teardown.add { [system] in try? system.destroyProcessTap(tap) }

        // The tap has to be here from the start. One added later is silently ignored.
        let composition: [String: Any] = try [
            kAudioAggregateDeviceNameKey: "MacMeeter capture",
            kAudioAggregateDeviceUIDKey: "MacMeeter.capture." + UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceMainSubDeviceKey: clock.uid,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: clock.uid]],
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]
            ]
        ]
        guard let aggregate = try system.makeAggregateDevice(description: composition) else {
            throw AudioFailure("macOS would not capture this app.")
        }
        teardown.add { [system] in try? system.destroyAggregateDevice(aggregate) }

        // The clock's own inputs come first, then the tap. Refuse anything else instead of guessing: playing the
        // wrong stream could put a microphone into the speakers.
        var layout: [Int] = []
        for _ in 0 ..< 100 {
            layout = ((try? aggregate.inputStreamConfiguration) ?? []).map { Int($0.mNumberChannels) }
            if layout.count == clockInputs + 1 { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        guard layout.count == clockInputs + 1, let channels = layout.last, channels > 0 else {
            throw AudioFailure("macOS offered this app’s audio in an unexpected layout.")
        }
        useBufferSize(on: aggregate)
        let stride = UInt32(channels)
        let buffer = UInt32(clockInputs)
        guard let capture = try mm_capture_create(
            aggregate.nominalSampleRate, mm_channel(buffer: buffer, offset: 0, stride: stride),
            mm_channel(buffer: buffer, offset: min(1, stride - 1), stride: stride)
        ) else {
            throw AudioFailure("This app’s sample rate is not supported.")
        }
        let unit = LiveCapture(capture: capture)
        let outputs = ((try? aggregate.outputStreamConfiguration) ?? []).count
        unit.session = try DeviceSession(device: aggregate, callback: mm_capture_ioproc,
                                         client: UnsafeMutableRawPointer(capture),
                                         inputs: layout.indices.map { $0 == clockInputs },
                                         outputs: Array(repeating: false, count: outputs), alsoWatching: clock,
                                         queue: queue) { [weak self] in self?.onChange() }
        unit.teardown = teardown
        unit.graveyard = queue
        return unit
    }

    /// The device that times app capture. Built-in speakers can't be unplugged, so losing any other device leaves
    /// every app's capture running. Macs without them fall back to whatever output they have.
    private func clockDevice() throws -> AudioHardwareDevice {
        func isUsable(_ device: AudioHardwareDevice) -> Bool {
            guard let transport = try? device.transportType, transport != kAudioDeviceTransportTypeAggregate,
                  transport != kAudioDeviceTransportTypeVirtual, (try? device.isAlive) == true else { return false }
            return ((try? device.outputStreamConfiguration) ?? []).contains { $0.mNumberChannels > 0 }
        }
        let devices = try system.devices.filter(isUsable)
        if let builtIn = devices.first(where: { (try? $0.transportType) == kAudioDeviceTransportTypeBuiltIn }) {
            return builtIn
        }
        if let standard = try? system.defaultOutputDevice, isUsable(standard) { return standard }
        guard let any = devices.first else { throw AudioFailure("Connect an output device to capture apps.") }
        return any
    }

    // MARK: Helpers

    /// Find a channel, counted across all of a device's streams, in its buffer list.
    static func locate(_ channel: Int, in layout: [Int]) -> mm_channel? {
        guard channel >= 0 else { return nil }
        var first = 0
        for (buffer, channels) in layout.enumerated() {
            if channel < first + channels {
                return mm_channel(buffer: UInt32(buffer), offset: UInt32(channel - first), stride: UInt32(channels))
            }
            first += channels
        }
        return nil
    }

    private func checkFormats(of device: AudioHardwareDevice, _ direction: AudioHardwareDirection) throws {
        for stream in try device.streams where (try? stream.direction) == direction {
            let format = try stream.virtualFormat
            guard format.mFormatID == kAudioFormatLinearPCM, format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  format.mBitsPerChannel == 32
            else {
                throw AudioFailure("This device is set to a format MacMeeter can’t mix.")
            }
        }
    }

    /// Best effort. The mixer adapts to whatever size the device ends up using.
    private func useBufferSize(on device: AudioHardwareDevice) {
        guard let range = try? device.bufferFrameSizeRange else { return }
        try? device.setBufferFrameSize(Int(min(max(Double(bufferFrames), range.mMinimum), range.mMaximum)))
    }
}

package extension RoutePlan.Destination {
    var uid: String {
        switch self {
        case let .device(uid): uid
        case let .endpoint(id): MM_FEED_UID_PREFIX + id
        }
    }
}

// MARK: Open devices

/// Runs steps in reverse when it goes away.
private final class Teardown {
    private var steps: [() -> Void] = []

    func add(_ step: @escaping () -> Void) {
        steps.append(step)
    }

    deinit {
        steps.reversed().forEach { $0() }
    }
}

private final class LiveOutput: OutputUnit {
    var session: DeviceSession?
    var graveyard: DispatchQueue?

    override var isHealthy: Bool {
        session?.isHealthy ?? false
    }

    override func close() {
        session?.stop()
        // The mixer is freed with this unit. Keep it a little longer in case a last callback is still leaving.
        nonisolated(unsafe) let unit = self
        graveyard?.asyncAfter(deadline: .now() + 1) { _ = unit }
    }
}

private final class LiveCapture: CaptureUnit {
    var session: DeviceSession?
    var teardown: Teardown?
    var graveyard: DispatchQueue?

    override var isHealthy: Bool {
        session?.isHealthy ?? false
    }

    override func close() {
        session?.stop()
        teardown = nil
        nonisolated(unsafe) let unit = self
        graveyard?.asyncAfter(deadline: .now() + 1) { _ = unit }
    }
}

/// One running callback on one device, and a watch for changes that would need it reopened.
private final class DeviceSession {
    private typealias Listener = @convention(block) (UInt32, UnsafePointer<AudioObjectPropertyAddress>) -> Void

    private let device: AudioHardwareDevice
    private var procedure: AudioDeviceIOProcID?
    private let queue: DispatchQueue
    private var watches: [(object: AudioObjectID, address: AudioObjectPropertyAddress, listener: Listener)] = []
    private(set) var isHealthy = true

    /// `inputs` and `outputs` say which streams to use, in order. Nil uses them all.
    init(device: AudioHardwareDevice, callback: @escaping AudioDeviceIOProc, client: UnsafeMutableRawPointer,
         inputs: [Bool]?, outputs: [Bool]?, alsoWatching other: AudioHardwareDevice? = nil, queue: DispatchQueue,
         onChange: @escaping () -> Void) throws
    {
        self.device = device
        self.queue = queue
        try check(AudioDeviceCreateIOProcID(device.id, callback, client, &procedure))
        do {
            try use(inputs, scope: kAudioObjectPropertyScopeInput)
            try use(outputs, scope: kAudioObjectPropertyScopeOutput)
            watch(device, onChange)
            if let other { watch(other, onChange) }
            try check(AudioDeviceStart(device.id, procedure))
        } catch {
            stop()
            throw error
        }
    }

    deinit {
        stop()
    }

    func stop() {
        for watch in watches {
            var address = watch.address
            AudioObjectRemovePropertyListenerBlock(watch.object, &address, queue, watch.listener)
        }
        watches = []
        guard let procedure else { return }
        AudioDeviceStop(device.id, procedure)
        AudioDeviceDestroyIOProcID(device.id, procedure)
        self.procedure = nil
    }

    private func use(_ streams: [Bool]?, scope: AudioObjectPropertyScope) throws {
        guard let streams, !streams.isEmpty, !streams.allSatisfy(\.self), let procedure else { return }
        // A C struct that ends in one flag per stream.
        let header = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!
        let size = header + streams.count * MemoryLayout<UInt32>.stride
        let memory = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
        defer { memory.deallocate() }
        memory.storeBytes(of: unsafeBitCast(procedure, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
        memory.storeBytes(of: UInt32(streams.count),
                          toByteOffset: MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mNumberStreams)!,
                          as: UInt32.self)
        for (index, isOn) in streams.enumerated() {
            memory.storeBytes(of: isOn ? 1 : 0, toByteOffset: header + index * 4, as: UInt32.self)
        }
        var address = PropertyAddress(kAudioDevicePropertyIOProcStreamUsage, scope: scope)
        try check(AudioObjectSetPropertyData(device.id, &address, 0, nil, UInt32(size), memory))
    }

    private func watch(_ device: AudioHardwareDevice, _ onChange: @escaping () -> Void) {
        func shape() -> [Double] {
            let rate = (try? device.nominalSampleRate) ?? 0
            let inputs = ((try? device.inputStreamConfiguration) ?? []).map { Double($0.mNumberChannels) }
            let outputs = ((try? device.outputStreamConfiguration) ?? []).map { Double($0.mNumberChannels) }
            return [rate, (try? device.isAlive) == true ? 1 : 0] + inputs + [-1] + outputs
        }
        let opened = shape()
        // Removal matches by block identity, so make each block once and keep it.
        let changed: Listener = { [weak self] _, _ in
            guard let self, isHealthy, shape() != opened else { return }
            isHealthy = false
            onChange()
        }
        let stopped: Listener = { [weak self] _, _ in
            guard let self, isHealthy else { return }
            isHealthy = false
            onChange()
        }
        let addresses: [(AudioObjectPropertyAddress, Listener)] = [
            (PropertyAddress(kAudioDevicePropertyDeviceIsAlive), changed),
            (PropertyAddress(kAudioDevicePropertyNominalSampleRate), changed),
            (PropertyAddress(kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeInput), changed),
            (PropertyAddress(kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeOutput), changed),
            (PropertyAddress(kAudioDevicePropertyIOStoppedAbnormally), stopped)
        ]
        for (address, listener) in addresses {
            var address = address
            if AudioObjectAddPropertyListenerBlock(device.id, &address, queue, listener) == noErr {
                watches.append((device.id, address, listener))
            }
        }
    }

    private func check(_ status: OSStatus) throws {
        if status != noErr { throw AudioHardwareError(status) }
    }
}
