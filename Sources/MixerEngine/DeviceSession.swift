import CoreAudio
import Foundation
import MixerKernel

/// Runs steps in reverse when it goes away.
final class Teardown {
    private var steps: [() -> Void] = []

    func add(_ step: @escaping () -> Void) {
        steps.append(step)
    }

    deinit {
        steps.reversed().forEach { $0() }
    }
}

final class LiveOutput: OutputUnit {
    var session: DeviceSession?
    var graveyard: DispatchQueue?

    override var isHealthy: Bool {
        session?.isHealthy ?? false
    }

    override func setBufferFrames(_ frames: Int) {
        session?.setBufferFrames(frames)
    }

    override func close() {
        session?.stop()
        // The mixer is freed with this unit. Keep it a little longer in case a last callback is still leaving.
        nonisolated(unsafe) let unit = self
        graveyard?.asyncAfter(deadline: .now() + 1) { _ = unit }
    }
}

final class LiveCapture: CaptureUnit {
    var session: DeviceSession?
    var teardown: Teardown?
    var graveyard: DispatchQueue?

    override var isHealthy: Bool {
        session?.isHealthy ?? false
    }

    override func setBufferFrames(_ frames: Int) {
        session?.setBufferFrames(frames)
    }

    override func close() {
        session?.stop()
        teardown = nil
        nonisolated(unsafe) let unit = self
        graveyard?.asyncAfter(deadline: .now() + 1) { _ = unit }
    }
}

/// What a device was like when it was opened. If any of it changes, the device has to be opened again.
struct DeviceShape: Equatable {
    static let changed = AudioFailure("This device changed while it was being opened.")

    let rate: Double
    let isAlive: Bool
    /// Channels in each stream.
    let inputs: [Int]
    let outputs: [Int]
    /// What its input channels are called. Nil if nothing depends on it.
    private let inputNames: [String]?

    var names: [String] {
        inputNames ?? []
    }

    init(_ device: AudioHardwareDevice, named: Bool = false) throws {
        rate = try device.nominalSampleRate
        isAlive = (try? device.isAlive) == true
        inputs = try device.inputStreamConfiguration.map { Int($0.mNumberChannels) }
        outputs = try device.outputStreamConfiguration.map { Int($0.mNumberChannels) }
        inputNames = named ? device.inputChannelNames : nil
    }

    func matches(_ device: AudioHardwareDevice) -> Bool {
        (try? DeviceShape(device, named: inputNames != nil)) == self
    }
}

/// Stops a capture from listening the moment its device's inputs may have changed. The engine then has all the time it
/// needs to look at what they are now.
struct CaptureGate: @unchecked Sendable {
    /// Weak, because the last news can arrive while it is going away.
    weak let unit: LiveCapture?

    func close() {
        if let unit { mm_capture_hold(unit.capture) }
    }

    func open() {
        if let unit { mm_capture_release(unit.capture) }
    }
}

/// One running callback on one device, and a watch for changes that would need it reopened.
final class DeviceSession {
    private let device: AudioHardwareDevice
    private var procedure: AudioDeviceIOProcID?
    private let queue: DispatchQueue
    private let gate: CaptureGate?
    private var watches: [PropertyWatch] = []
    private(set) var isHealthy = true

    /// `shape` is what the caller based its choices on. `inputs` and `outputs` say which streams to use, in order. Nil
    /// uses them all. A capture needs a `gate`.
    init(device: AudioHardwareDevice, shape: DeviceShape, callback: @escaping AudioDeviceIOProc,
         client: UnsafeMutableRawPointer, inputs: [Bool]?, outputs: [Bool]?,
         alsoWatching other: (device: AudioHardwareDevice, shape: DeviceShape)? = nil, gate: CaptureGate? = nil,
         queue: DispatchQueue, onChange: @escaping () -> Void) throws {
        self.device = device
        self.queue = queue
        self.gate = gate
        try check(AudioDeviceCreateIOProcID(device.id, callback, client, &procedure))
        do {
            try use(inputs, scope: kAudioObjectPropertyScopeInput)
            try use(outputs, scope: kAudioObjectPropertyScopeOutput)
            watch(device, shape, onChange)
            if let other { watch(other.device, other.shape, onChange) }
            // It may have changed before anything was watching.
            guard shape.matches(device), other.map({ $0.shape.matches($0.device) }) != false
            else { throw DeviceShape.changed }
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
        watches = []
        guard let procedure else { return }
        AudioDeviceStop(device.id, procedure)
        AudioDeviceDestroyIOProcID(device.id, procedure)
        self.procedure = nil
    }

    func setBufferFrames(_ frames: Int) {
        device.requestBufferFrames(frames)
    }

    private func use(_ streams: [Bool]?, scope: AudioObjectPropertyScope) throws {
        guard let streams, !streams.isEmpty, !streams.allSatisfy(\.self), let procedure else { return }
        // A C struct that ends in one flag per stream.
        let header = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!
        let size = header + streams.count * MemoryLayout<UInt32>.stride
        let memory = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
        defer { memory.deallocate() }
        memory.storeBytes(
            of: unsafeBitCast(procedure, to: UnsafeMutableRawPointer.self),
            as: UnsafeMutableRawPointer.self
        )
        memory.storeBytes(of: UInt32(streams.count),
                          toByteOffset: MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mNumberStreams)!,
                          as: UInt32.self)
        for (index, isOn) in streams.enumerated() {
            memory.storeBytes(of: isOn ? 1 : 0, toByteOffset: header + index * 4, as: UInt32.self)
        }
        var address = PropertyAddress(kAudioDevicePropertyIOProcStreamUsage, scope: scope)
        try check(AudioObjectSetPropertyData(device.id, &address, 0, nil, UInt32(size), memory))
    }

    private func watch(_ device: AudioHardwareDevice, _ shape: DeviceShape, _ onChange: @escaping () -> Void) {
        let changes = [
            PropertyAddress(kAudioDevicePropertyDeviceIsAlive),
            PropertyAddress(kAudioDevicePropertyNominalSampleRate),
            PropertyAddress(kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeInput),
            PropertyAddress(kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeOutput),
            PropertyAddress(kAudioObjectPropertyElementName, scope: kAudioObjectPropertyScopeInput,
                            element: kAudioObjectPropertyElementWildcard)
        ].compactMap { address in
            let gate = address.mScope == kAudioObjectPropertyScopeInput ? gate : nil
            return PropertyWatch(device.id, address, queue: queue, atOnce: { gate?.close() }, onChange: { [weak self] in
                guard let self, isHealthy else { return }
                // Once it has changed, the gate stays closed until this is replaced.
                if shape.matches(device) { gate?.open() } else { markChanged(onChange) }
            })
        }
        let stopped = PropertyWatch(device.id, PropertyAddress(kAudioDevicePropertyIOStoppedAbnormally),
                                    queue: queue) { [weak self] in self?.markChanged(onChange) }
        watches += changes + [stopped].compactMap(\.self)
    }

    private func markChanged(_ onChange: () -> Void) {
        // News can arrive just after this was stopped on purpose.
        guard isHealthy, procedure != nil else { return }
        isHealthy = false
        onChange()
    }

    private func check(_ status: OSStatus) throws {
        if status != noErr { throw AudioHardwareError(status) }
    }
}

extension AudioHardwareDevice {
    /// Best effort. The mixer adapts to whatever size the device ends up using.
    func requestBufferFrames(_ frames: Int) {
        guard let range = try? bufferFrameSizeRange else { return }
        try? setBufferFrameSize(Int(min(max(Double(frames), range.mMinimum), range.mMaximum)))
    }
}
