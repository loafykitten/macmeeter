import CoreAudio
import Foundation
import VirtualAudioDriver

/// A virtual microphone other apps can pick. The identifier never changes, so renaming keeps apps connected.
package struct Endpoint: Hashable {
    package let id: String
    package let name: String

    package init(id: String, name: String) {
        self.id = id
        self.name = name.shortened()
    }
}

package enum DriverState: Equatable {
    case missing
    case outdated(installed: String)
    case ready

    package static let currentVersion = MM_DRIVER_VERSION
}

/// Talks to the installed virtual audio driver. The mixer works without it.
package enum VirtualAudio {
    package static let limit = Int(MM_ENDPOINT_LIMIT)

    package static var state: DriverState {
        guard let plugIn else { return .missing }
        guard let version: CFString = read(plugIn, kMacMeeterPropertyVersion)
        else { return .outdated(installed: "unknown") }
        return version as String == MM_DRIVER_VERSION ? .ready : .outdated(installed: version as String)
    }

    /// This user's endpoints as they are now, or nil if the driver won't say.
    package static var published: [Endpoint]? {
        let current: CFArray? = plugIn.flatMap { read($0, kMacMeeterPropertyEndpoints) }
        return (current as? [[String: String]])?.compactMap { entry in
            guard let id = entry[MM_ENDPOINT_ID_KEY], let name = entry[MM_ENDPOINT_NAME_KEY] else { return nil }
            return Endpoint(id: id, name: name)
        }
    }

    /// Publish exactly these endpoints for this user. Does nothing if they are already there.
    package static func publish(_ endpoints: [Endpoint]) throws {
        guard let plugIn else { return }
        let endpoints = Array(endpoints.prefix(limit))
        if published == endpoints { return }
        let wanted = endpoints.map { [MM_ENDPOINT_ID_KEY: $0.id, MM_ENDPOINT_NAME_KEY: $0.name] }
        var address = PropertyAddress(kMacMeeterPropertyEndpoints)
        var value = wanted as CFArray
        let status = withUnsafePointer(to: &value) {
            AudioObjectSetPropertyData(plugIn, &address, 0, nil, UInt32(MemoryLayout<CFArray>.size), $0)
        }
        if status != noErr { throw AudioHardwareError(status) }
    }

    /// The hidden device that feeds an endpoint. Each user has their own.
    package static func feedUID(_ id: String) -> String {
        "\(MM_FEED_UID_PREFIX)\(getuid()).\(id)"
    }

    /// The device other apps can choose.
    package static func microphoneUID(_ id: String) -> String {
        "\(MM_MICROPHONE_UID_PREFIX)\(getuid()).\(id)"
    }

    /// Whether any app is recording from this endpoint.
    package static func isInUse(_ id: String) -> Bool {
        guard let device = try? AudioHardwareSystem.shared.device(forUID: microphoneUID(id)) else { return false }
        return (try? device.isRunning) == true || (try? device.isRunningInAProcess) == true
    }

    private static var plugIn: AudioObjectID? {
        guard let plugIn = try? AudioHardwareSystem.shared.plugin(forBundleID: MM_DRIVER_BUNDLE_ID),
              plugIn.id != kAudioObjectUnknown else { return nil }
        return plugIn.id
    }

    private static func read<Value: AnyObject>(_ object: AudioObjectID,
                                               _ selector: AudioObjectPropertySelector) -> Value? {
        var address = PropertyAddress(selector)
        var value: Unmanaged<Value>?
        var size = UInt32(MemoryLayout<Unmanaged<Value>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue()
    }
}

package extension String {
    /// Shortened to at most `limit` UTF-16 units, which is how the driver counts, without splitting a character.
    /// `suffix` is always kept whole.
    func shortened(to limit: Int = Int(MM_ENDPOINT_NAME_LIMIT), adding suffix: String = "") -> String {
        let room = limit - suffix.utf16.count
        guard utf16.count > room else { return self + suffix }
        var result = ""
        var length = 1
        for character in self {
            length += character.utf16.count
            if length > room { break }
            result.append(character)
        }
        return result + "…" + suffix
    }
}
