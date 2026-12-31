import CoreAudio
import Foundation
import MixerEngine

/// A profile keeps the stable Core Audio UID and the last name seen, even while offline.
struct Device: Identifiable, Codable, Equatable {
    let id: String
    let name: String
    var outputIcon: DeviceIcon?
}

struct Hardware: Equatable {
    var inputs: [Device] = []
    var outputs: [Device] = []
    /// What each input device calls its channels, by device UID. An empty name means it doesn't say.
    var channelNames: [String: [String]] = [:]

    /// A sensible first choice of channels, or nil if the user has to choose. Interfaces with separate inputs start on
    /// the first one, because stereo would put a microphone in one ear. Loopback channels carry the computer's own
    /// sound, so those are never chosen for the user.
    func usualChannels(of device: Device) -> InputChannels? {
        guard let names = channelNames[device.id],
              let first = names.indices.first(where: { !names.loopbackChannels.contains($0) }) else { return nil }
        guard names.count == 2, names.loopbackChannels.isEmpty else { return .mono(first) }
        let isPair = names.allSatisfy { $0.isEmpty || Int($0) != nil } ||
            (names[0].localizedCaseInsensitiveContains("left") && names[1].localizedCaseInsensitiveContains("right"))
        return isPair ? .stereo(0, 1) : .mono(0)
    }

    static func read() throws -> Self {
        let system = AudioHardwareSystem.shared
        let defaultInput = try? system.defaultInputDevice?.id
        let defaultOutput = try? system.defaultOutputDevice?.id
        var inputs: [(priority: Int, device: Device)] = []
        var outputs: [(priority: Int, device: Device)] = []
        var channelNames: [String: [String]] = [:]
        for device in try system.devices {
            guard let transport = try? device.transportType,
                  transport != kAudioDeviceTransportTypeVirtual,
                  transport != kAudioDeviceTransportTypeAggregate,
                  (try? device.isAlive) == true,
                  let uid = try? device.uid, !uid.isEmpty,
                  let name = try? device.name, !name.isEmpty else { continue }

            let item = Device(id: uid, name: name)
            let names = device.inputChannelNames
            if !names.isEmpty {
                channelNames[uid] = names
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
                        outputs: outputs.sorted { $0.priority < $1.priority }.map(\.device),
                        channelNames: channelNames)
    }

    /// Watch device arrivals and removals without opening any audio streams.
    static func changes() -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            var known = CoreAudioBackend.otherDevices()
            nonisolated(unsafe) let watch = PropertyWatch(
                AudioObjectID(kAudioObjectSystemObject), PropertyAddress(kAudioHardwarePropertyDevices), queue: .main
            ) {
                // Capturing an app comes with a private device, and that is no news.
                let devices = CoreAudioBackend.otherDevices()
                guard devices != known else { return }
                known = devices
                continuation.yield(())
            }
            guard watch != nil else {
                continuation.finish()
                return
            }
            continuation.onTermination = { _ in watch?.cancel() }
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
