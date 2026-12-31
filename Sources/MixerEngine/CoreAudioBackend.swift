import AVFoundation
import CoreAudio
import Foundation
import MixerKernel
import VirtualAudioDriver

/// Opens real devices and taps. Used only from the queue it is given.
package final class CoreAudioBackend: AudioBackend {
    package var onChange: () -> Void = {}
    package var onProcessChange: () -> Void = {}
    package var onProcessChangeAtOnce: @Sendable (AudioObjectID) -> Void = { _ in }
    package var watchesProcesses = false {
        didSet {
            processWatch = watchesProcesses ? ProcessWatch(queue, atOnce: onProcessChangeAtOnce) { [weak self] in
                self?.onProcessChange()
            } : nil
        }
    }

    package var bufferFrames = 256
    /// Which apps exist as far as the engine knows. The live test hides everyone else's from it, because the desktop
    /// would take them all.
    package var includes: (AppIdentity) -> Bool = { _ in true }
    package var canUseEndpoints = true

    private let queue: DispatchQueue
    private let system = AudioHardwareSystem.shared
    private let directory = ProcessDirectory()
    private var processWatch: ProcessWatch?
    private var permission: Bool?
    private var permissionReadAt = -Double.infinity

    package init(queue: DispatchQueue) {
        self.queue = queue
    }

    private static let captureUID = "MacMeeter.capture."

    /// Every device but the private ones that come with taps.
    package static func otherDevices() -> Set<AudioObjectID> {
        let devices = (try? AudioHardwareSystem.shared.devices) ?? []
        return Set(devices.filter { (try? $0.uid)?.hasPrefix(captureUID) != true }.map(\.id))
    }

    package var processes: [AudioProcess] {
        let processes = directory.read().filter { includes($0.app) }
        processWatch?.follow(processes)
        return processes
    }

    package func forgetProcesses() {
        directory.forget()
        processWatch?.follow([])
    }

    package func listeners(to endpoint: String) -> Set<AudioObjectID>? {
        guard let microphone = try? system.device(forUID: VirtualAudio.microphoneUID(endpoint)) else { return nil }
        if (try? microphone.isRunningInAProcess) == false { return [] }
        return ProcessDirectory.recorders(of: microphone)
    }

    package var microphoneAllowed: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    /// There is no public way to ask. Without this, a denied permission looks the same as a quiet app.
    package var captureAllowed: Bool? {
        // Asking involves another process, and this is read every second or more often.
        if now - permissionReadAt > 2 {
            permission = Self.readCapturePermission()
            permissionReadAt = now
        }
        return permission
    }

    private static func readCapturePermission() -> Bool? {
        typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
        guard let library = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_LAZY),
              let symbol = dlsym(library, "TCCAccessPreflight") else { return nil }
        return switch unsafeBitCast(symbol, to: Preflight.self)("kTCCServiceAudioCapture" as CFString, nil) {
        case 0: true
        case 1: false
        default: nil
        }
    }

    package var now: Double {
        Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9
    }

    package func wait(_ seconds: Double) {
        Thread.sleep(forTimeInterval: seconds)
    }

    package func isConnected(_ destination: RoutePlan.Destination) -> Bool {
        if case .endpoint = destination, !canUseEndpoints { return false }
        return isConnected(destination.uid)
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
        // If its inputs can't be read, opening could switch on a microphone, so let it fail.
        let shape = try DeviceShape(device)
        let layout = shape.outputs
        let total = layout.reduce(0, +)
        guard total > 0 else { throw AudioFailure("This device has no output channels.") }
        try checkFormats(of: device, .output)
        // Channel numbers count from 1 here.
        let preferred = ((try? device.preferredOutputChannelsForStereo) ?? []).map { Int($0) - 1 }
        let pair = preferred.count == 2 && preferred.allSatisfy { (0 ..< total).contains($0) } ? preferred : [
            0,
            min(1, total - 1)
        ]
        guard let left = Self.locate(pair[0], in: layout), let right = Self.locate(pair[1], in: layout) else {
            throw AudioFailure("This device’s channel layout is not supported.")
        }
        device.requestBufferFrames(bufferFrames)
        guard let mixer = mm_output_create(shape.rate, left, right, pair[0] == pair[1]) else {
            throw AudioFailure("This device’s sample rate is not supported.")
        }
        let unit = LiveOutput(mixer: mixer)
        unit.session = try DeviceSession(
            device: device,
            shape: shape,
            callback: mm_output_ioproc,
            client: UnsafeMutableRawPointer(mixer),
            // Reading a device's inputs as well would need microphone access.
            inputs: shape.inputs.map { _ in false },
            outputs: nil,
            queue: queue
        ) { [weak self] in self?.onChange() }
        unit.graveyard = queue
        return unit
    }

    // MARK: Inputs

    package func openInput(uid: String, channels: InputChannels, layout: [String]) throws -> CaptureUnit {
        let device = try device(uid)
        let shape = try DeviceShape(device, named: true)
        guard let left = Self.locate(channels.left, in: shape.inputs),
              let right = Self.locate(channels.right, in: shape.inputs), shape.names.stillHave(
                  channels,
                  pickedFrom: layout
              )
        else { throw AudioFailure("This device’s channels have changed. Choose which to use.") }
        try checkFormats(of: device, .input)
        device.requestBufferFrames(bufferFrames)
        guard let capture = mm_capture_create(shape.rate, left, right) else {
            throw AudioFailure("This device’s sample rate is not supported.")
        }
        let unit = LiveCapture(capture: capture)
        unit.session = try DeviceSession(
            device: device,
            shape: shape,
            callback: mm_capture_ioproc,
            client: UnsafeMutableRawPointer(capture),
            inputs: shape.inputs.indices.map { $0 == Int(left.buffer) || $0 == Int(right.buffer) },
            outputs: shape.outputs.map { _ in false },
            gate: CaptureGate(unit: unit),
            queue: queue
        ) { [weak self] in self?.onChange() }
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
        var failure: Error = AudioFailure("Connect an output device to capture apps.")
        for clock in try clockDevices() {
            do {
                return try open(description, clock: clock)
            } catch {
                // Another app may have exclusive use of this one.
                failure = error
            }
        }
        throw failure
    }

    private func open(_ description: CATapDescription, clock: AudioHardwareDevice) throws -> CaptureUnit {
        // Guessing at its inputs could take a microphone for the app, so let it fail.
        let clockShape = try DeviceShape(clock)
        let clockInputs = clockShape.inputs.count
        description.name = "MacMeeter"
        description.uuid = UUID()
        description.isPrivate = true
        guard let tap = try system.makeProcessTap(description: description) else {
            throw AudioFailure("macOS would not capture this app.")
        }
        let teardown = Teardown()
        teardown.add { [system] in try? system.destroyProcessTap(tap) }

        let aggregate = try aggregate(of: description, clock: clock)
        teardown.add { [system] in try? system.destroyAggregateDevice(aggregate) }

        let channels = try waitForTap(tap, in: aggregate, after: clockInputs)
        let shape = try DeviceShape(aggregate)
        guard shape.inputs.count == clockInputs + 1, shape.inputs.last == channels else { throw DeviceShape.changed }
        aggregate.requestBufferFrames(bufferFrames)
        let stride = UInt32(channels)
        let buffer = UInt32(clockInputs)
        guard let capture = mm_capture_create(
            shape.rate, mm_channel(buffer: buffer, offset: 0, stride: stride),
            mm_channel(buffer: buffer, offset: min(1, stride - 1), stride: stride)
        ) else {
            throw AudioFailure("This app’s sample rate is not supported.")
        }
        let unit = LiveCapture(capture: capture)
        unit.session = try DeviceSession(device: aggregate, shape: shape, callback: mm_capture_ioproc,
                                         client: UnsafeMutableRawPointer(capture),
                                         inputs: shape.inputs.indices.map { $0 == clockInputs },
                                         outputs: shape.outputs.map { _ in false },
                                         alsoWatching: (clock, clockShape), gate: CaptureGate(unit: unit),
                                         queue: queue) { [weak self] in self?.onChange() }
        unit.teardown = teardown
        unit.graveyard = queue
        return unit
    }

    /// Wait for the new device to list its streams, and return the tap's channel count. The clock's own inputs come
    /// first, then the tap. Refuse anything else instead of guessing: playing the wrong stream could put a microphone
    /// into the speakers.
    private func waitForTap(_ tap: AudioHardwareTap, in aggregate: AudioHardwareAggregateDevice,
                            after clockInputs: Int) throws -> Int {
        let expected = try Int(tap.format.mChannelsPerFrame)
        for _ in 0 ..< 100 {
            let layout = ((try? aggregate.inputStreamConfiguration) ?? []).map { Int($0.mNumberChannels) }
            // This device was made with one tap, so an active one is it. That matters only if the clock has inputs that
            // could be mistaken for it.
            let isActive = clockInputs == 0 || (try? aggregate.activeSubtaps.count) == 1
            if isActive, layout.count == clockInputs + 1, layout.last == expected, expected > 0 { return expected }
            Thread.sleep(forTimeInterval: 0.01)
        }
        throw AudioFailure("macOS offered this app’s audio in an unexpected layout.")
    }

    /// A private device made of one tap and the device that times it.
    private func aggregate(of tap: CATapDescription,
                           clock: AudioHardwareDevice) throws -> AudioHardwareAggregateDevice {
        // The tap has to be here from the start. One added later is silently ignored.
        let composition: [String: Any] = try [
            kAudioAggregateDeviceNameKey: "MacMeeter capture",
            kAudioAggregateDeviceUIDKey: Self.captureUID + UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceMainSubDeviceKey: clock.uid,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: clock.uid]],
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: tap.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]
            ]
        ]
        guard let aggregate = try system.makeAggregateDevice(description: composition) else {
            throw AudioFailure("macOS would not capture this app.")
        }
        return aggregate
    }

    /// Devices that could time app capture, best first. Built-in speakers can't be unplugged, so with them, losing any
    /// other device leaves every app's capture running. Next best is the output apps are already using.
    private func clockDevices() throws -> [AudioHardwareDevice] {
        let standard = try? system.defaultOutputDevice?.id
        return try system.devices.compactMap { device -> (rank: Int, device: AudioHardwareDevice)? in
            guard let transport = try? device.transportType, transport != kAudioDeviceTransportTypeAggregate,
                  transport != kAudioDeviceTransportTypeVirtual, (try? device.isAlive) == true,
                  ((try? device.outputStreamConfiguration) ?? []).contains(where: { $0.mNumberChannels > 0 }) else {
                return nil
            }
            let rank = transport == kAudioDeviceTransportTypeBuiltIn ? 0 : device.id == standard ? 1 : 2
            return (rank, device)
        }.sorted { $0.rank < $1.rank }.map(\.device)
    }
}

extension CoreAudioBackend {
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
}

package extension RoutePlan.Destination {
    var uid: String {
        switch self {
        case let .device(uid): uid
        case let .endpoint(id): VirtualAudio.feedUID(id)
        }
    }
}
