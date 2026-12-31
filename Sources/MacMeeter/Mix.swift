import Foundation
import MixerEngine

/// What the user wants, plus what this session knows about the devices and apps it names. Only the first is saved.
/// It never opens anything itself: `routePlan` describes it to the engine.
struct Mix: Codable, Equatable {
    private(set) var channels = [Source: Channel]()
    private var order: [Source] = []
    private var cachedOutputStyles: [String: OutputStyle]?
    /// For an interface whose halves have come apart: which device the half that moved is on, by where the other one
    /// is.
    private var movedTo: [String: String]?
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
        case channels, outputs, virtualBuses, order, cachedOutputStyles, movedTo
    }

    /// Put together from saved parts, with nothing known yet about what is connected.
    init(channels: [Source: Channel], order: [Source], outputs: [Bus: BusMix], virtualBuses: [Bus],
         styles: [String: OutputStyle]?) {
        self.channels = channels
        self.order = order
        self.outputs = outputs
        self.virtualBuses = virtualBuses
        cachedOutputStyles = styles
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

    /// Apps in the order they were added, then the desktop, which is all the others, then inputs.
    var sources: [Source] {
        let apps = order.filter { !$0.isInput && $0 != .desktop }
        return apps + order.filter { $0 == .desktop } + order.filter(\.isInput)
    }

    var hasDesktop: Bool {
        channels[.desktop] != nil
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
        channels[source] = Channel(name: device.name, icon: icon, device: device)
        pick(hardware.usualChannels(of: device), for: source)
        order.append(source)
    }

    mutating func add(_ app: AppInfo) {
        add(.app(app.bundleID), name: app.name)
    }

    mutating func addDesktop() {
        add(.desktop, name: "Desktop audio")
    }

    private mutating func add(_ source: Source, name: String) {
        guard channels[source] == nil else { return }
        // Without a device it stays off, or whichever came next would play it.
        let send = Send(enabled: busMix(primary).device != nil, level: 100)
        channels[source] = Channel(name: name, icon: nil, sends: [primary: send])
        order.append(source)
    }

    mutating func setInputChannels(_ selection: InputChannels, of source: Source) {
        guard source.isInput else { return }
        pick(selection, for: source)
    }

    private mutating func pick(_ selection: InputChannels?, for source: Source) {
        guard let device = channels[source]?.device else { return }
        channels[source]?.inputChannels = selection
        channels[source]?.pickedFrom = selection == nil ? nil : hardware.channelNames[device.id]
    }

    /// The channels to take from an input, or nil until the user picks some. The wrong ones could send out another
    /// microphone, or the Mac's own sound, so this is nil too when the device has put others in their place.
    func usableChannels(_ source: Source) -> InputChannels? {
        guard let channel = channels[source], let device = channel.device, let selection = channel.inputChannels,
              let before = channel.pickedFrom else { return nil }
        // An unplugged device can't say. The engine looks again before it opens one.
        guard let names = hardware.channelNames[device.id] else { return selection }
        return names.stillHave(selection, pickedFrom: before) ? selection : nil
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
        updateInputs()
    }

    private mutating func updateInputs() {
        for source in order {
            guard let previous = channels[source]?.device,
                  let current = hardware.inputs.first(where: { $0.id == previous.id }) else { continue }
            if name(source) == previous.name { channels[source]?.name = current.name }
            channels[source]?.device = current
            // While nobody can hear it, the usual ones are a safe start. Otherwise the user has to say.
            let isPicked = channels[source]?.inputChannels != nil && channels[source]?.pickedFrom != nil
            if !isPicked, !buses.contains(where: { send(source, $0).enabled }) {
                pick(hardware.usualChannels(of: current), for: source)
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

    struct OutputStyle: Codable, Equatable {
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
        if let old = outputs[bus]?.device, old.name == device.name, !hardware.outputs.contains(old) {
            remember(old, movedTo: device, isInput: false)
        }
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
            if usableChannels(source) == nil { return "Choose a channel" }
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
}

extension Mix {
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

// Some devices get a new identity when they are plugged into another port. Matching them by name is a guess, and
// guessing wrong could open the wrong microphone, so these only offer a match for the user to accept.

extension Mix {
    func possibleReplacement(for bus: Bus) -> Device? {
        guard !bus.isVirtual, let missing = outputs[bus]?.device,
              !hardware.outputs.contains(where: { $0.id == missing.id }) else { return nil }
        return replacement(for: missing, isInput: false, available: availableOutputs)
    }

    func possibleReplacement(for source: Source) -> Device? {
        guard source.isInput, let missing = channels[source]?.device,
              !hardware.inputs.contains(where: { $0.id == missing.id }) else { return nil }
        return replacement(for: missing, isInput: true, available: availableInputs)
    }

    /// The one connected device of the same model. With several, nobody could tell which one a question is about, and
    /// that is so even if the others are in use already.
    private func replacement(for missing: Device, isInput: Bool, available: [Device]) -> Device? {
        let same = (isInput ? hardware.inputs : hardware.outputs).filter { $0.name == missing.name }
        guard same.count == 1, let device = same.first, available.contains(device) else { return nil }
        guard let other = otherHalf(of: missing.id, isInput: isInput) else { return device }
        // One device was both, so one device has to be both again. Stay with the other half if that is here.
        let everyone = (hardware.inputs + hardware.outputs).filter { $0.name == missing.name }
        if everyone.contains(where: { $0.id == other }) { return device.id == other ? device : nil }
        // Otherwise it has to be complete, with nothing else on its other half already.
        let otherAvailable = isInput ? availableOutputs : availableInputs
        return everyone.count == 2 && otherAvailable.contains { $0.id == device.id } ? device : nil
    }

    /// The device that goes with this one the other way: itself if it is used both ways, or wherever the other half of
    /// the same interface is now, if only one of the two has moved.
    private func otherHalf(of id: String, isInput: Bool) -> String? {
        func isUsed(_ id: String) -> Bool {
            isInput ? outputs.values.contains { $0.device?.id == id } : channels.values.contains { $0.device?.id == id }
        }
        if isUsed(id) { return id }
        if let other = movedTo?[id], isUsed(other) { return other }
        return movedTo?.first { $0.value == id && isUsed($0.key) }?.key
    }

    /// Keep the two halves of an interface together while they move one at a time.
    private mutating func remember(_ old: Device, movedTo new: Device, isInput: Bool) {
        let other = otherHalf(of: old.id, isInput: isInput)
        var moved = (movedTo ?? [:]).filter { $0.key != old.id && $0.value != old.id && $0.key != other }
        if let other, other != new.id { moved[other] = new.id }
        movedTo = moved.isEmpty ? nil : moved
    }

    /// Keep the label, icon, level and sends, and use `device` from now on.
    mutating func replaceDevice(of bus: Bus, with device: Device) {
        guard possibleReplacement(for: bus) == device, let old = outputs[bus]?.device else { return }
        remember(old, movedTo: device, isInput: false)
        outputs[bus]?.device = device
    }

    mutating func replaceDevice(of source: Source, with device: Device) {
        guard possibleReplacement(for: source) == device,
              var channel = channels[source], let old = channel.device else { return }
        remember(old, movedTo: device, isInput: true)
        channels[source] = nil
        let new = Source.input(device)
        channel.device = device
        channels[new] = channel
        order = order.map { $0 == source ? new : $0 }
        for bus in outputs.keys where outputs[bus]?.exclusions.remove(source) != nil {
            outputs[bus]?.exclusions.insert(new)
        }
        session.problems[source] = nil
    }
}
