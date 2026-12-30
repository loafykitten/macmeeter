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

    private static let appPrefix = "app:"
    private static let inputPrefix = "input:"

    static func app(_ bundleID: String) -> Self {
        Self(rawValue: appPrefix + bundleID)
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

/// What the user wants, plus what this session knows about the devices and apps it names. Only the first is saved.
/// It never opens anything itself: `routePlan` describes it to the engine.
struct Mix: Codable, Equatable {
    private(set) var channels = [Source: Channel]()
    private var order: [Source] = []
    private var cachedOutputStyles: [String: OutputStyle]?
    private(set) var outputs: [Bus: BusMix] = [
        .personal: BusMix(name: "Output 1", icon: Bus.personal.defaultIcon, level: 85),
        .room: BusMix(name: "Output 2", icon: Bus.room.defaultIcon, level: 60),
        .virtualMic: BusMix(name: "Virtual Mic", level: 90)
    ]
    private(set) var virtualBuses: [Bus] = [.virtualMic]
    var session = Session()
    private(set) var hardware = Hardware()

    /// Device availability belongs to this session and is never restored by a profile.
    enum CodingKeys: CodingKey {
        case channels, outputs, virtualBuses, order, cachedOutputStyles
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

    /// Apps, then inputs, each in the order they were added.
    var sources: [Source] {
        order.filter { !$0.isInput } + order.filter(\.isInput)
    }

    var inputCount: Int {
        sources.filter(\.isInput).count
    }

    func name(_ source: Source) -> String {
        if let channel = channels[source] { return channel.name }
        guard source.isInput else { return source.bundleID ?? source.rawValue }
        return hardware.inputs.first { Source.input($0) == source }?.name ?? "Disconnected input"
    }

    var availableInputs: [Device] {
        hardware.inputs.filter { channels[.input($0)] == nil }
    }

    mutating func addInput(_ device: Device) {
        guard availableInputs.contains(device) else { return }
        let source = Source.input(device)
        let icon: DeviceIcon = hardware.inputs.first?.id == device.id ? .microphone : .wave
        channels[source] = Channel(name: device.name, icon: icon, device: device,
                                   inputChannels: hardware.usualChannels(of: device))
        order.append(source)
    }

    mutating func add(_ app: AppInfo) {
        let source = Source.app(app.bundleID)
        guard channels[source] == nil else { return }
        channels[source] = Channel(name: app.name, icon: nil, sends: [primary: Send(enabled: true, level: 100)])
        order.append(source)
    }

    mutating func setInputChannels(_ selection: InputChannels, of source: Source) {
        guard source.isInput else { return }
        channels[source]?.inputChannels = selection
    }

    mutating func allowEveryCopy(of source: Source) {
        channels[source]?.everyCopy = true
    }

    mutating func customize(_ source: Source, name: String, icon: DeviceIcon) {
        let title = name.trimmed
        guard source.isInput, !title.isEmpty else { return }
        channels[source]?.name = title
        channels[source]?.icon = icon
    }

    mutating func remove(_ source: Source) {
        channels[source] = nil
        order.removeAll { $0 == source }
        session.stopped.remove(source)
        session.problems[source] = nil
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
        for source in order {
            guard let previous = channels[source]?.device,
                  let current = hardware.inputs.first(where: { $0.id == previous.id }) else { continue }
            if name(source) == previous.name { channels[source]?.name = current.name }
            channels[source]?.device = current
            if channels[source]?.inputChannels == nil {
                channels[source]?.inputChannels = devices.usualChannels(of: current)
            }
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

    // MARK: Devices that may have moved

    // Some devices get a new identity when they are plugged into another port. Matching them by name is a guess, and
    // guessing wrong could open the wrong microphone, so these only offer a match for the user to accept.

    func possibleReplacement(for bus: Bus) -> Device? {
        guard !bus.isVirtual, let missing = outputs[bus]?.device,
              !hardware.outputs.contains(where: { $0.id == missing.id }) else { return nil }
        return availableOutputs.first { $0.name == missing.name }
    }

    func possibleReplacement(for source: Source) -> Device? {
        guard source.isInput, let missing = channels[source]?.device,
              !hardware.inputs.contains(where: { $0.id == missing.id }) else { return nil }
        return availableInputs.first { $0.name == missing.name }
    }

    /// Keep the label, icon, level and sends, and use `device` from now on.
    mutating func replaceDevice(of bus: Bus, with device: Device) {
        guard possibleReplacement(for: bus) == device else { return }
        outputs[bus]?.device = device
    }

    mutating func replaceDevice(of source: Source, with device: Device) {
        guard possibleReplacement(for: source) == device, var channel = channels.removeValue(forKey: source) else { return }
        let new = Source.input(device)
        channel.device = device
        let names = hardware.channelNames[device.id] ?? []
        if let selection = channel.inputChannels, max(selection.left, selection.right) >= names.count {
            channel.inputChannels = hardware.usualChannels(of: device)
        }
        channels[new] = channel
        order = order.map { $0 == source ? new : $0 }
        for bus in outputs.keys where outputs[bus]?.exclusions.remove(source) != nil {
            outputs[bus]?.exclusions.insert(new)
        }
        session.problems[source] = nil
    }

    fileprivate struct OutputStyle: Codable, Equatable {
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
        guard let output = outputs[bus], !session.disconnected.contains(bus) else { return false }
        if bus.isVirtual { return true }
        guard let device = output.device else { return false }
        return device.id != session.missingOutput?.id && hardware.outputs.contains { $0.id == device.id }
    }

    func unavailableReason(_ source: Source) -> String? {
        if source.isInput {
            guard let device = channels[source]?.device, device.id != session.missingOutput?.id,
                  hardware.inputs.contains(where: { $0.id == device.id }) else { return "Disconnected" }
            if !session.microphoneAllowed { return "No microphone access" }
        } else {
            if session.stopped.contains(source) { return "Not running" }
            if !session.captureAllowed { return "Not captured" }
        }
        return session.problems[source]?.label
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

extension Mix {
    /// A mix saved by the preview app.
    struct Preview: Decodable {
        fileprivate let channels: [Source: Channel]
        fileprivate let outputs: [Bus: BusMix]
        fileprivate let virtualBuses: [Bus]
        fileprivate let inputOrder: [Source]
        fileprivate let cachedOutputStyles: [String: OutputStyle]?
    }

    /// Keep outputs, inputs, labels, icons, levels and exclusions. The preview's apps weren't real, and its routes were
    /// only an example, so every send starts off. Nothing it saved may open a microphone.
    init(preview: Preview) {
        self.init()
        order = preview.inputOrder.filter { $0.isInput && preview.channels[$0] != nil }
        for source in order {
            var channel = preview.channels[source]
            for bus in channel?.sends.keys.map(\.self) ?? [] {
                channel?.sends[bus]?.enabled = false
            }
            channels[source] = channel
        }
        outputs = preview.outputs
        for bus in outputs.keys {
            outputs[bus]?.exclusions = preview.outputs[bus]?.exclusions.filter(\.isInput) ?? []
        }
        virtualBuses = preview.virtualBuses.filter { outputs[$0] != nil }
        cachedOutputStyles = preview.cachedOutputStyles
    }

    /// This mix as the engine needs it. It says nothing about what is connected, so an unplugged device or closed app
    /// keeps its place and comes back as it was.
    var routePlan: RoutePlan {
        RoutePlan(
            sources: sources.compactMap { source in
                if let bundleID = source.bundleID {
                    return RoutePlan.Source(id: source.rawValue, kind: .app(
                        bundleID: bundleID, everyCopy: channels[source]?.everyCopy == true
                    ))
                }
                guard let device = channels[source]?.device else { return nil }
                return RoutePlan.Source(id: source.rawValue, kind: .input(
                    uid: device.id, channels: channels[source]?.inputChannels ?? .mono(0)
                ))
            },
            outputs: buses.compactMap { bus in
                let output = busMix(bus)
                guard let destination = destination(of: bus) else { return nil }
                return RoutePlan.Output(
                    id: bus.key,
                    destination: destination,
                    gain: output.muted ? 0 : Float(output.level) / 100,
                    excluded: Set(output.exclusions.map(\.rawValue)),
                    // Off means no route at all. Muted and 0% keep the route, silent.
                    sends: sources.compactMap { source in
                        let route = send(source, bus)
                        guard route.enabled, !isProtected(source, bus) else { return nil }
                        let muted = channels[source]?.muted == true
                        return RoutePlan.Send(source: source.rawValue, gain: muted ? 0 : Float(route.level) / 100)
                    }
                )
            }
        )
    }

    private func destination(of bus: Bus) -> RoutePlan.Destination? {
        if case let .virtual(id) = bus { return .endpoint(id: id) }
        return outputs[bus]?.device.map { .device(uid: $0.id) }
    }

    /// Whether any input is being sent somewhere, which needs microphone access.
    var usesMicrophone: Bool {
        sources.contains { source in source.isInput && buses.contains { send(source, $0).enabled } }
    }
}

extension Bus {
    var key: String {
        switch self {
        case .personal: "personal"
        case .room: "room"
        case .third: "third"
        case let .virtual(id): "virtual:" + id
        }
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
