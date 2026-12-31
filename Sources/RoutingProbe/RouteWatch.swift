import CoreAudio
import MixerEngine
import MixerKernel

/// Follows one output's route for a whole run, looking at it a few times a second.
struct RouteWatch {
    /// Anything a listener could have noticed.
    private(set) var interruptions = 0
    private(set) var worstDrift = 0.0
    /// Frames the source delivered, and how often and how long the output mixed. Counted across replacements.
    private(set) var frames: UInt64 = 0
    private(set) var callbacks: UInt64 = 0
    private(set) var busyTicks: UInt64 = 0
    private(set) var slowestTicks: UInt64 = 0
    private var last: OutputStatistics?

    /// Clocks in ordinary devices are within about a hundred parts per million of each other. Far more than that means
    /// the route isn't following its source.
    static let driftLimit = 500.0

    mutating func observe(_ new: OutputStatistics?) {
        defer { last = new }
        guard let new, let route = new.routes.first, new.routes.count == 1, route.send.running else {
            interruptions += 1
            return
        }
        worstDrift = max(worstDrift, abs(route.send.drift_ppm))
        slowestTicks = max(slowestTicks, new.mixer.slowest_ticks)
        guard let last, let old = last.routes.first else { return }
        // Something that was replaced counts from nothing again, so its counts alone would hide that.
        guard new.id == last.id, route.id == old.id else {
            interruptions += 1
            return
        }
        let isStill = new.mixer.callbacks == last.mixer.callbacks || route.capture.frames == old.capture.frames
        if isStill || route.send.starts != old.send.starts || route.send.dropouts != old.send.dropouts
            || route.capture.gaps != old.capture.gaps || new.mixer.gaps != last.mixer.gaps { interruptions += 1 }
        frames += route.capture.frames - old.capture.frames
        callbacks += new.mixer.callbacks - last.mixer.callbacks
        busyTicks += new.mixer.busy_ticks - last.mixer.busy_ticks
    }
}

/// Describes devices by what they are. Reports are shared, and names and identifiers can hold serial numbers.
struct DeviceLabels {
    private let labels: [String: String]

    init(_ uids: [String]) {
        var labels: [String: String] = [:]
        var used: [String: Int] = [:]
        for uid in uids where labels[uid] == nil {
            let device = try? AudioHardwareSystem.shared.device(forUID: uid)
            let kind = switch try? device?.transportType {
            case kAudioDeviceTransportTypeBuiltIn: "Built-in device"
            case kAudioDeviceTransportTypeUSB: "USB device"
            case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: "Display"
            case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: "Bluetooth device"
            case kAudioDeviceTransportTypeAirPlay: "AirPlay device"
            case kAudioDeviceTransportTypeThunderbolt, kAudioDeviceTransportTypePCI: "Thunderbolt or PCI device"
            default: "Other device"
            }
            used[kind, default: 0] += 1
            labels[uid] = used[kind] == 1 ? kind : "\(kind) \(used[kind] ?? 0)"
        }
        self.labels = labels
    }

    subscript(uid: String) -> String {
        labels[uid] ?? "Unknown device"
    }
}
