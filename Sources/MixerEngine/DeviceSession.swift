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

/// One running callback on one device, and a watch for changes that would need it reopened.
final class DeviceSession {
    private typealias Listener = @convention(block) (UInt32, UnsafePointer<AudioObjectPropertyAddress>) -> Void

    private let device: AudioHardwareDevice
    private var procedure: AudioDeviceIOProcID?
    private let queue: DispatchQueue
    private struct Watch {
        let object: AudioObjectID
        let address: AudioObjectPropertyAddress
        let listener: Listener
    }

    private var watches: [Watch] = []
    private(set) var isHealthy = true

    /// `inputs` and `outputs` say which streams to use, in order. Nil uses them all.
    init(device: AudioHardwareDevice, callback: @escaping AudioDeviceIOProc, client: UnsafeMutableRawPointer,
         inputs: [Bool]?, outputs: [Bool]?, alsoWatching other: AudioHardwareDevice? = nil, queue: DispatchQueue,
         onChange: @escaping () -> Void) throws {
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
                watches.append(Watch(object: device.id, address: address, listener: listener))
            }
        }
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
