import Foundation
import MixerEngine

enum Bus: Hashable, Codable, Identifiable {
    case personal
    case room
    case third
    case virtual(String)

    static let virtualMic = Self.virtual("primary")
    static let physicalSlots: [Self] = [.personal, .room, .third]

    var id: Self {
        self
    }

    var isVirtual: Bool {
        if case .virtual = self { return true }
        return false
    }

    var defaultIcon: DeviceIcon {
        switch self {
        case .personal: .headphones
        case .room, .third: .speaker
        case .virtual: .microphone
        }
    }
}

/// Raw values are the keys in saved profiles. They follow the app or device itself, not its place in a list.
struct Source: RawRepresentable, Hashable, Identifiable, Codable {
    let rawValue: String

    private static let appPrefix = RoutePlan.appID("")
    private static let inputPrefix = "input:"

    /// Every app that isn't a source itself, and the system's sounds.
    static let desktop = Self(rawValue: "desktop")

    static func app(_ bundleID: String) -> Self {
        Self(rawValue: RoutePlan.appID(bundleID))
    }

    static func input(_ device: Device) -> Self {
        Self(rawValue: inputPrefix + device.id)
    }

    var id: Self {
        self
    }

    var isInput: Bool {
        rawValue.hasPrefix(Self.inputPrefix)
    }

    var bundleID: String? {
        rawValue.hasPrefix(Self.appPrefix) ? String(rawValue.dropFirst(Self.appPrefix.count)) : nil
    }
}

struct AppInfo: Identifiable, Hashable {
    let bundleID: String
    let name: String

    var id: String {
        bundleID
    }
}

struct Send: Codable, Equatable {
    var enabled = false
    var level = 75
}

struct Channel: Codable, Equatable, DeviceLabel {
    var name: String
    var icon: DeviceIcon?
    var device: Device?
    var muted = false
    var sends: [Bus: Send] = [:]
    /// Which of an input device's channels to use. Nil until the device has been seen.
    var inputChannels: InputChannels?
    /// What all of the device's channels were called when those were picked, so they can be told apart from others that
    /// take their place. Without it the choice doesn't count.
    var pickedFrom: [String]?
    /// Set once the user has said to include every open copy of this app.
    var everyCopy: Bool?
}

struct BusMix: Codable, Equatable, DeviceLabel {
    var name: String
    var exclusions: Set<Source> = []
    var device: Device?
    var icon: DeviceIcon?
    var level: Int
    var muted = false
}

extension Int {
    var clampedToPercent: Int {
        Swift.min(100, Swift.max(0, self))
    }
}

extension String {
    var trimmed: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func matches(_ other: String) -> Bool {
        localizedCaseInsensitiveCompare(other) == .orderedSame
    }
}
