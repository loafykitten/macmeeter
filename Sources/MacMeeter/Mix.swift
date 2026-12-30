import Foundation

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

/// Raw values are the keys in saved profiles. Input keys follow the device, not its list position.
struct Source: RawRepresentable, Hashable, Identifiable, Codable {
    let rawValue: String

    static let music = Self(rawValue: "Music")
    static let chat = Self(rawValue: "Voice Chat")
    static let browser = Self(rawValue: "Browser")
    static let player = Self(rawValue: "Media Player")
    static let gameApp = Self(rawValue: "Game")
    static let apps: [Self] = [.music, .chat, .browser, .player, .gameApp]

    static func input(_ device: Device) -> Self {
        Self(rawValue: "input:" + device.id)
    }

    var id: Self {
        self
    }

    var isInput: Bool {
        !Self.apps.contains(self)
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
}

struct BusMix: Codable, Equatable, DeviceLabel {
    var name: String
    var exclusions: Set<Source> = []
    var device: Device?
    var icon: DeviceIcon?
    var level: Int
    var muted = false
}

/// The preview owns only the mix. It never opens an audio device or requests capture.
struct Mix: Codable, Equatable {
    private(set) var channels = [Source: Channel]()
    private var inputOrder: [Source] = []
    private var cachedOutputStyles: [String: OutputStyle]?
    private(set) var outputs: [Bus: BusMix] = [
        .personal: BusMix(name: "Output 1", icon: Bus.personal.defaultIcon, level: 85),
        .room: BusMix(name: "Output 2", icon: Bus.room.defaultIcon, level: 60),
        .virtualMic: BusMix(name: "Virtual Mic", level: 90)
    ]
    private(set) var virtualBuses: [Bus] = [.virtualMic]
    var session = Simulation()
    private(set) var hardware = Hardware()

    /// Device availability belongs to this session and is never restored by a profile.
    enum CodingKeys: CodingKey {
        case channels, outputs, virtualBuses, inputOrder, cachedOutputStyles
    }

    init(hardware: Hardware = Hardware()) {
        if hardware.outputs.count < 2 { outputs[.room] = nil }
        updateHardware(hardware)
    }

    var physicalBuses: [Bus] {
        Bus.physicalSlots.filter { outputs[$0] != nil }
    }

    var primary: Bus {
        physicalBuses.first ?? .personal
    }

    var buses: [Bus] {
        physicalBuses + virtualBuses
    }

    mutating func configureVirtual(_ bus: Bus, name: String, excluding exclusions: Set<Source> = []) {
        let title = name.trimmed
        guard bus.isVirtual, !title.isEmpty,
              !outputs.contains(where: { $0.key != bus && $0.value.name.matches(title) }) else { return }
        if outputs[bus] == nil {
            virtualBuses.append(bus)
            outputs[bus] = BusMix(name: title, level: 90)
        }
        outputs[bus]?.name = title
        outputs[bus]?.exclusions = exclusions
        for source in exclusions {
            channels[source]?.sends[bus] = nil
        }
    }

    var suggestedVirtualName: String {
        var number = virtualBuses.count + 1
        while outputs.values.contains(where: { $0.name.matches("Virtual Mic \(number)") }) {
            number += 1
        }
        return "Virtual Mic \(number)"
    }

    mutating func removeOutput(_ bus: Bus) {
        guard bus.isVirtual || physicalBuses.count > 1 else { return }
        rememberStyle(of: bus)
        session.disconnected.remove(bus)
        virtualBuses.removeAll { $0 == bus }
        outputs[bus] = nil
        for source in sources {
            channels[source]?.sends[bus] = nil
        }
    }

    var sources: [Source] {
        Source.apps.filter { channels[$0] != nil } + inputOrder
    }

    var inputCount: Int {
        sources.filter(\.isInput).count
    }

    func name(_ source: Source) -> String {
        if let channel = channels[source] { return channel.name }
        guard source.isInput else { return source.rawValue }
        return hardware.inputs.first { Source.input($0) == source }?.name ?? "Disconnected input"
    }

    var availableInputs: [Device] {
        hardware.inputs.filter { channels[.input($0)] == nil }
    }

    mutating func addInput(_ device: Device) {
        guard availableInputs.contains(device) else { return }
        let source = Source.input(device)
        let icon: DeviceIcon = hardware.inputs.first?.id == device.id ? .microphone : .wave
        channels[source] = Channel(name: device.name, icon: icon, device: device)
        inputOrder.append(source)
    }

    mutating func add(_ source: Source) {
        guard !source.isInput, channels[source] == nil else { return }
        channels[source] = Channel(name: source.rawValue, icon: nil,
                                   sends: [primary: Send(enabled: true, level: 100)])
    }

    mutating func customize(_ source: Source, name: String, icon: DeviceIcon) {
        let title = name.trimmed
        guard source.isInput, !title.isEmpty else { return }
        channels[source]?.name = title
        channels[source]?.icon = icon
    }

    mutating func remove(_ source: Source) {
        channels[source] = nil
        inputOrder.removeAll { $0 == source }
        session.stopped.remove(source)
    }

    func busMix(_ bus: Bus) -> BusMix {
        outputs[bus] ?? BusMix(name: "Unavailable", level: 0, muted: true)
    }

    mutating func customize(_ bus: Bus, name: String, icon: DeviceIcon) {
        let title = name.trimmed
        guard !bus.isVirtual, !title.isEmpty else { return }
        outputs[bus]?.name = title
        outputs[bus]?.icon = icon
    }

    /// Only unassigned slots may pick a default. Missing devices keep their original routes.
    mutating func updateHardware(_ devices: Hardware) {
        hardware = devices
        for (index, bus) in physicalBuses.enumerated() {
            if let previous = outputs[bus]?.device {
                guard let current = devices.outputs.first(where: { $0.id == previous.id }) else { continue }
                if outputs[bus]?.name == previous.name { outputs[bus]?.name = current.name }
                outputs[bus]?.device = current
            } else if let device = devices.outputs.first(where: { canAssign($0, to: bus) }) {
                assign(device, to: bus)
            } else {
                outputs[bus]?.name = "Output \(index + 1)"
            }
        }
        for source in inputOrder {
            guard let previous = channels[source]?.device,
                  let current = hardware.inputs.first(where: { $0.id == previous.id }) else { continue }
            if name(source) == previous.name { channels[source]?.name = current.name }
            channels[source]?.device = current
        }
    }

    var availableOutputs: [Device] {
        hardware.outputs.filter { device in
            device.id != session.missingOutput?.id && !outputs.values.contains { $0.device?.id == device.id }
        }
    }

    mutating func addPhysical(_ device: Device) {
        guard let bus = Bus.physicalSlots.first(where: { outputs[$0] == nil }),
              availableOutputs.contains(device) else { return }
        outputs[bus] = BusMix(name: device.name, level: 75)
        assign(device, to: bus)
    }

    private struct OutputStyle: Codable, Equatable {
        let nickname: String?
        let icon: DeviceIcon?
    }

    private mutating func rememberStyle(of bus: Bus) {
        guard let output = outputs[bus], let device = output.device else { return }
        if cachedOutputStyles == nil { cachedOutputStyles = [:] }
        cachedOutputStyles?[device.id] = OutputStyle(nickname: output.subtitle == nil ? nil : output.name,
                                                     icon: output.icon)
    }

    func canAssign(_ device: Device, to bus: Bus) -> Bool {
        !bus.isVirtual && outputs[bus] != nil && hardware.outputs.contains(device) &&
            device.id != session.missingOutput?.id &&
            !outputs.contains { $0.key != bus && $0.value.device?.id == device.id }
    }

    mutating func assign(_ device: Device, to bus: Bus) {
        guard canAssign(device, to: bus), outputs[bus]?.device?.id != device.id else { return }
        rememberStyle(of: bus)
        let style = cachedOutputStyles?.removeValue(forKey: device.id)
        outputs[bus]?.device = device
        outputs[bus]?.name = style?.nickname ?? device.name
        outputs[bus]?.icon = style?.icon ?? device.outputIcon ?? .speaker
    }

    func connected(_ bus: Bus) -> Bool {
        guard let output = outputs[bus] else { return false }
        if bus.isVirtual { return !session.disconnected.contains(bus) }
        guard let device = output.device else { return false }
        return device.id != session.missingOutput?.id && hardware.outputs.contains { $0.id == device.id }
    }

    func unavailableReason(_ source: Source) -> String? {
        if source.isInput {
            guard let device = channels[source]?.device, device.id != session.missingOutput?.id,
                  hardware.inputs.contains(where: { $0.id == device.id }) else { return "Disconnected" }
        } else if !session.captureAllowed { return "Access denied" }
        if session.stopped.contains(source) { return "Not running" }
        return nil
    }

    func isProtected(_ source: Source, _ bus: Bus) -> Bool {
        outputs[bus]?.exclusions.contains(source) == true
    }

    func send(_ source: Source, _ bus: Bus) -> Send {
        channels[source]?.sends[bus] ?? Send()
    }

    mutating func setEnabled(_ enabled: Bool, _ source: Source, _ bus: Bus) {
        guard outputs[bus] != nil, !isProtected(source, bus) else { return }
        channels[source]?.sends[bus, default: Send()].enabled = enabled
    }

    mutating func setLevel(_ level: Int, _ source: Source, _ bus: Bus) {
        guard outputs[bus] != nil, !isProtected(source, bus) else { return }
        channels[source]?.sends[bus, default: Send()].level = level.clampedToPercent
    }

    mutating func toggleMute(_ source: Source) {
        channels[source]?.muted.toggle()
    }

    mutating func toggleMute(_ bus: Bus) {
        outputs[bus]?.muted.toggle()
    }

    mutating func setOutputLevel(_ level: Int, _ bus: Bus) {
        outputs[bus]?.level = level.clampedToPercent
    }

    func gain(_ source: Source, _ bus: Bus) -> Double {
        let route = send(source, bus)
        let output = busMix(bus)
        guard route.enabled, !isProtected(source, bus), channels[source]?.muted == false,
              !output.muted, connected(bus), unavailableReason(source) == nil else { return 0 }
        return Double(route.level * output.level) / 10000
    }

    func summary(_ bus: Bus) -> String {
        guard connected(bus) else { return "Not connected" }
        if busMix(bus).muted { return "Muted" }
        let names = sources.filter { gain($0, bus) > 0 }.map { name($0) }
        return names.isEmpty ? "Silence" : names.joined(separator: " + ")
    }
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
