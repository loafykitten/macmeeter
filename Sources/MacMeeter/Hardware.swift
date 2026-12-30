import CoreAudio
import Foundation

/// A profile keeps the stable Core Audio UID and the last name seen, even while offline.
struct Device: Identifiable, Codable, Equatable {
    let id: String
    let name: String
    var outputIcon: DeviceIcon?
}

struct Hardware: Equatable {
    var inputs: [Device] = []
    var outputs: [Device] = []

    static func read() throws -> Self {
        let system = AudioHardwareSystem.shared
        let defaultInput = try? system.defaultInputDevice?.id
        let defaultOutput = try? system.defaultOutputDevice?.id
        var inputs: [(priority: Int, device: Device)] = []
        var outputs: [(priority: Int, device: Device)] = []
        for device in try system.devices {
            guard let transport = try? device.transportType,
                  transport != kAudioDeviceTransportTypeVirtual,
                  transport != kAudioDeviceTransportTypeAggregate,
                  (try? device.isAlive) == true,
                  let uid = try? device.uid, !uid.isEmpty,
                  let name = try? device.name, !name.isEmpty else { continue }

            let item = Device(id: uid, name: name)
            if (try? device.inputStreamConfiguration.contains { $0.mNumberChannels > 0 }) == true {
                let wireless = transport == kAudioDeviceTransportTypeContinuityCaptureWireless
                inputs.append((device.id == defaultInput ? 0 : wireless ? 2 : 1, item))
            }
            if (try? device.outputStreamConfiguration.contains { $0.mNumberChannels > 0 }) == true {
                let builtIn = transport == kAudioDeviceTransportTypeBuiltIn
                var output = item
                output.outputIcon = switch transport {
                case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: .display
                case kAudioDeviceTransportTypeUSB: .mixer
                default: .speaker
                }
                outputs.append((device.id == defaultOutput ? 0 : builtIn ? 1 : 2, output))
            }
        }
        return Hardware(inputs: inputs.sorted { $0.priority < $1.priority }.map(\.device),
                        outputs: outputs.sorted { $0.priority < $1.priority }.map(\.device))
    }

    /// Watch device arrivals and removals without opening any audio streams.
    static func changes() -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let system = AudioObjectID(kAudioObjectSystemObject)
            var address = PropertyAddress(kAudioHardwarePropertyDevices)
            // Removal matches by block identity. A plain Swift closure becomes a new block on every call.
            let listener: @convention(block) @Sendable (UInt32, UnsafePointer<AudioObjectPropertyAddress>) -> Void =
                { _, _ in continuation.yield(()) }
            let status = AudioObjectAddPropertyListenerBlock(system, &address, .main, listener)
            guard status == noErr else {
                continuation.finish()
                return
            }
            continuation.onTermination = { _ in
                var address = PropertyAddress(kAudioHardwarePropertyDevices)
                AudioObjectRemovePropertyListenerBlock(system, &address, .main, listener)
            }
        }
    }
}

enum DeviceIcon: String, Identifiable, Codable, CaseIterable {
    case microphone = "mic.fill"
    case headphones
    case speaker = "hifispeaker.fill"
    case cable = "cable.connector"
    case guitar = "guitars.fill"
    case piano = "pianokeys"
    case music = "music.note"
    case wave = "waveform"
    case controller = "gamecontroller.fill"
    case camera = "video.fill"
    case radio = "radio.fill"
    case record = "opticaldisc"
    case phone = "phone.fill"
    case laptop = "laptopcomputer"
    case display
    case mixer = "slider.horizontal.3"

    var id: Self {
        self
    }
}

protocol DeviceLabel {
    var name: String { get }
    var device: Device? { get }
}

extension DeviceLabel {
    var subtitle: String? {
        guard let device, device.name != name else { return nil }
        return device.name
    }
}
