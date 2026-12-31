import Foundation
import MixerEngine
import MixerRemote

// What a remote sees of the mixer, and what it may do to it. Its edits go the same way as the window's, through the
// same checks.

extension RemoteMix {
    @MainActor
    init(_ model: MixerModel) {
        let profiles = model.profiles
        let mix = profiles.mix
        self.init(
            isMixing: model.isMixing,
            profiles: profiles.items.map { RemoteProfile(id: $0.id, name: $0.name) },
            profile: profiles.selected,
            sources: mix.sources.map { RemoteSource($0, in: mix) },
            outputs: mix.buses.map { RemoteOutput($0, in: mix) },
            notices: model.notices.map { notice in
                RemoteNotice(id: notice.id, text: notice.text, isWarning: notice.isWarning,
                             actions: notice.actions.filter { !$0.isLocal }.map(\.title))
            },
            footnote: model.footnote
        )
    }
}

private extension RemoteSource {
    init(_ source: Source, in mix: Mix) {
        let state = SourceState(source: source, mix: mix, animate: false)
        let sends = mix.channels[source]?.sends ?? [:]
        self.init(
            id: source.rawValue,
            kind: source.bundleID.map { .app(bundleID: $0) } ?? (source.isInput ? .input : .desktop),
            name: state.name,
            detail: state.subtitle,
            symbol: source.tile(inputIcon: state.inputIcon).symbol,
            channels: mix.pickedChannels(of: source),
            isMuted: state.muted,
            status: state.unavailableReason ?? state.note?.label,
            isAvailable: state.unavailableReason == nil,
            canReconnect: mix.canReconnect(source),
            sends: Dictionary(uniqueKeysWithValues: sends.map { bus, send in
                (bus.key, RemoteSend(isOn: send.enabled, level: send.level))
            })
        )
    }
}

private extension RemoteOutput {
    init(_ bus: Bus, in mix: Mix) {
        let output = mix.busMix(bus)
        let isConnected = mix.connected(bus)
        self.init(
            id: bus.key,
            device: output.device?.id,
            name: output.name,
            detail: output.subtitle,
            symbol: (output.icon ?? bus.defaultIcon).rawValue,
            tint: bus.tint,
            isVirtual: bus.isVirtual,
            level: output.level,
            isMuted: output.muted,
            isConnected: isConnected,
            status: isConnected ? nil : Self.problem(bus, output, mix.session),
            excluded: Set(output.exclusions.map(\.rawValue))
        )
    }

    private static func problem(_ bus: Bus, _ output: BusMix, _ session: Session) -> String {
        if session.outputProblems[bus] != nil { return "Couldn’t open" }
        guard bus.isVirtual else { return output.device == nil ? "No device assigned" : "Disconnected" }
        return switch session.driver {
        case .missing: "Set up on your Mac"
        case .outdated: "Update on your Mac"
        case .ready: "Not connected"
        }
    }
}

private extension Bus {
    var tint: RemoteOutput.Tint {
        switch self {
        case .personal: .teal
        case .room: .indigo
        case .third: .blue
        case .virtualMic: .amber
        case .virtual: .pink
        }
    }
}

private extension Mix {
    /// What an input hears. Nil if that is nothing, or if it isn't an input.
    func pickedChannels(of source: Source) -> RemoteChannelChoice? {
        guard let channels = usableChannels(source), let names = self.channels[source]?.pickedFrom else { return nil }
        return RemoteChannelChoice(channels: channels.indices, names: names)
    }
}

extension RemoteOptions {
    @MainActor
    init(_ model: MixerModel) {
        self.init()
        let profiles = model.profiles
        let mix = profiles.mix
        canAddDesktop = !mix.hasDesktop
        apps = model.addableApps.map { Choice(id: $0.bundleID, name: $0.name) }
        inputs = mix.availableInputs.map { Choice(id: $0.id, name: $0.name) }
        outputs = mix.availableOutputs.map { Choice(id: $0.id, name: $0.name) }
        canAddPhysicalOutput = mix.physicalBuses.count < Bus.physicalSlots.count
        canAddVirtualOutput = profiles.canAddVirtual
        canAddMicrophone = profiles.canAddEndpoint
        sharedMicrophones = profiles.reusableEndpoints.map { Choice(id: $0.id, name: $0.name) }
        suggestedMicrophoneName = mix.suggestedVirtualName
        for bus in mix.physicalBuses {
            if let device = mix.busMix(bus).device { devices[bus.key] = Choice(id: device.id, name: device.name) }
        }
        for source in mix.sources where source.isInput {
            guard let device = mix.channels[source]?.device, let names = mix.hardware.channelNames[device.id],
                  names.count > 1 || mix.usableChannels(source) == nil else { continue }
            channels[source.rawValue] = Channels(names: names, picked: mix.usableChannels(source)?.indices,
                                                 loopback: names.loopbackChannels)
        }
        symbols = DeviceIcon.allCases.map(\.rawValue)
    }
}

private extension InputChannels {
    var indices: [Int] {
        left == right ? [left] : [left, right]
    }

    /// One channel, or a neighbouring pair, as the window offers.
    init?(_ indices: [Int]) {
        switch indices.count {
        case 1: self = .mono(indices[0])
        case 2 where indices[1] == indices[0] + 1: self = .stereo(indices[0], indices[1])
        default: return nil
        }
    }
}

extension RemoteLevel {
    init(_ key: LevelKey) {
        self = switch key {
        case let .send(source, bus): .send(source: source.rawValue, output: bus.key)
        case let .output(bus): .output(bus.key)
        }
    }
}

// MARK: Commands

private enum Refusal {
    static let place = "The mixer has just changed on your Mac. Look again before you change it."
    static let gone = "That isn’t in the mixer any more."
    static let unavailable = "That isn’t available any more."
    static let channels = "This device’s channels have just changed. Check your choice."
    static let disconnected = "That output isn’t connected."
}

/// Why something wasn't done, in words for the user.
private struct Refused: Error {
    let reason: String

    init(_ reason: String) {
        self.reason = reason
    }
}

extension Profiles {
    /// What a command has to be meant for.
    var place: RemotePlace {
        let devices = mix.buses.map { ($0.key, mix.busMix($0).device?.id) }
        let inputs = mix.sources.map { ($0.rawValue, mix.pickedChannels(of: $0)) }
        return RemotePlace(profile: selected, devices: Dictionary(uniqueKeysWithValues: devices),
                           inputs: Dictionary(uniqueKeysWithValues: inputs))
    }
}

extension MixerModel {
    var place: RemotePlace {
        profiles.place
    }

    /// Do what a remote asks. Returns why not, in words for the user, if it can't be done.
    func perform(_ command: RemoteCommand, in place: RemotePlace) -> String? {
        // An interface may have moved its channels, which nothing else announces.
        if case .editInput = command { refreshDevices() }
        do {
            guard place.allows(command, in: self.place) else { throw Refused(Refusal.place) }
            if try performOnProfiles(command) { return nil }
            if try performOnMix(command) { return nil }
            if try performOnParts(command) { return nil }
            try performInSheet(command)
            return nil
        } catch {
            return (error as? Refused)?.reason
        }
    }

    private func performOnProfiles(_ command: RemoteCommand) throws -> Bool {
        switch command {
        case let .selectProfile(id):
            guard profiles.items.contains(where: { $0.id == id }) else { throw Refused(Refusal.unavailable) }
            if id != profiles.selected { profiles.select(id) }
        case let .deleteProfile(id):
            guard profiles.items.count > 1 else { throw Refused("The last profile can’t be deleted.") }
            profiles.delete(id)
        default: return false
        }
        return true
    }

    /// Levels and switches.
    private func performOnMix(_ command: RemoteCommand) throws -> Bool {
        switch command {
        case let .setMixing(isMixing): if isMixing != self.isMixing { setMixing(isMixing) }
        case let .setLevel(level, value): try setLevel(value, for: key(level))
        case let .startSend(source, output):
            let (source, bus) = try (existing(source: source), existing(output: output))
            // Whichever device came next would play it, and nobody has agreed to that. The window doesn't offer it
            // either.
            guard profiles.mix.connected(bus) else { throw Refused(Refusal.disconnected) }
            profiles.mix.setEnabled(true, source, bus)
        case let .stopSend(source, output):
            let (source, bus) = try (existing(source: source), existing(output: output))
            profiles.mix.setEnabled(false, source, bus)
        case .setSourceMuted, .setOutputMuted: try mute(command)
        case let .answer(notice, action):
            let actions = notices.first { $0.id == notice }?.actions ?? []
            guard let action = actions.first(where: { $0.title == action && !$0.isLocal })
            else { throw Refused(Refusal.unavailable) }
            action.perform()
        default: return false
        }
        return true
    }

    private func mute(_ command: RemoteCommand) throws {
        if case let .setSourceMuted(source, isMuted) = command {
            let source = try existing(source: source)
            if profiles.mix.channels[source]?.muted != isMuted { profiles.mix.toggleMute(source) }
        } else if case let .setOutputMuted(output, isMuted) = command {
            let bus = try existing(output: output)
            if profiles.mix.busMix(bus).muted != isMuted { profiles.mix.toggleMute(bus) }
        }
    }

    /// Adding, removing and choosing.
    private func performOnParts(_ command: RemoteCommand) throws -> Bool {
        let mix = profiles.mix
        switch command {
        case .addDesktop: profiles.mix.addDesktop()
        case let .addApp(bundleID): try profiles.mix.add(available(addableApps.first { $0.bundleID == bundleID }))
        case let .addInput(id): try profiles.mix.addInput(available(mix.availableInputs.first { $0.id == id }))
        case let .addPhysicalOutput(id):
            try profiles.mix.addPhysical(available(mix.availableOutputs.first { $0.id == id }))
        case let .setDevice(output, id, inputs): try setDevice(existing(output: output), to: id, hearing: inputs)
        case let .removeSource(source): try profiles.mix.remove(existing(source: source))
        case let .removeOutput(output): try profiles.mix.removeOutput(existing(output: output))
        case let .reconnect(source):
            let source = try existing(source: source)
            guard mix.canReconnect(source) else { throw Refused(Refusal.unavailable) }
            reconnect(source)
        default: return false
        }
        return true
    }

    private func setDevice(_ bus: Bus, to id: String, hearing inputs: Set<String>) throws {
        let mix = profiles.mix
        let device = try available(mix.hardware.outputs.first { $0.id == id })
        guard mix.canAssign(device, to: bus) else { throw Refused(Refusal.unavailable) }
        guard inputs.isSuperset(of: mix.inputs(heardIn: bus).map(\.source.rawValue))
        else { throw Refused(Refusal.place) }
        profiles.mix.assign(device, to: bus)
    }

    /// Everything the window does in a sheet.
    private func performInSheet(_ command: RemoteCommand) throws {
        switch command {
        case let .createProfile(name): try save(.newProfile) { $0.name = name }
        case let .duplicateProfile(name): try save(.duplicate) { $0.name = name }
        case let .renameProfile(name): try save(.rename) { $0.name = name }
        case let .editInput(id, name, symbol, choice, outputs):
            let source = try existing(source: id)
            let isHeardElsewhere = !profiles.mix.outputs(hearing: source).allSatisfy { outputs.contains($0.key) }
            guard choice == nil || !isHeardElsewhere else { throw Refused(Refusal.place) }
            try editInput(source, name, symbol, choice)
        case .editPhysicalOutput, .editVirtualOutput: try editOutput(command)
        case let .addVirtualOutput(name, shared, excluded):
            let endpoint = profiles.reusableEndpoints.first { $0.id == shared }
            guard shared == nil || endpoint != nil else { throw Refused(Refusal.unavailable) }
            try save(.virtual(.virtual(UUID().uuidString))) { draft in
                draft.reused = endpoint
                draft.name = name
                draft.exclusions = Set(excluded.map(Source.init))
            }
        default: break
        }
    }

    private func editOutput(_ command: RemoteCommand) throws {
        if case let .editPhysicalOutput(output, name, symbol) = command {
            try save(.output(existing(output: output))) { draft in
                if let name { draft.name = name }
                if let icon = symbol.flatMap(DeviceIcon.init) { draft.icon = icon }
            }
        } else if case let .editVirtualOutput(output, name, exclude, include) = command {
            try save(.virtual(existing(output: output))) { draft in
                if let name { draft.name = name }
                draft.exclusions.formUnion(exclude.map(Source.init))
                draft.exclusions.subtract(include.map(Source.init))
            }
        }
    }

    private func editInput(_ source: Source, _ name: String?, _ symbol: String?,
                           _ choice: RemoteChannelChoice?) throws {
        let names = Draft(.input(source), of: profiles).channelNames
        if let choice, choice.names != names { throw Refused(Refusal.channels) }
        try save(.input(source)) { draft in
            if let name { draft.name = name }
            if let icon = symbol.flatMap(DeviceIcon.init) { draft.icon = icon }
            if let channels = choice.flatMap({ InputChannels($0.channels) }), names.names(of: channels) != nil {
                draft.inputChannels = channels
            }
        }
    }

    private func save(_ editor: Editor, _ fill: (inout Draft) -> Void) throws {
        var draft = Draft(editor, of: profiles)
        fill(&draft)
        guard !draft.name.trimmed.isEmpty else { throw Refused("Enter a name.") }
        if let problem = draft.problem { throw Refused(problem) }
        var new = profiles
        guard case .saved = draft.save(to: &new) else { throw Refused(draft.problem ?? Refusal.unavailable) }
        profiles = new
    }

    // MARK: What a command names

    private func available<Value>(_ value: Value?) throws -> Value {
        guard let value else { throw Refused(Refusal.unavailable) }
        return value
    }

    private func existing(source id: String) throws -> Source {
        let source = Source(rawValue: id)
        guard profiles.mix.channels[source] != nil else { throw Refused(Refusal.gone) }
        return source
    }

    private func existing(output key: String) throws -> Bus {
        guard let bus = Bus(key: key), profiles.mix.outputs[bus] != nil else { throw Refused(Refusal.gone) }
        return bus
    }

    private func key(_ level: RemoteLevel) throws -> LevelKey {
        switch level {
        case let .send(source, output): try .send(existing(source: source), existing(output: output))
        case let .output(output): try .output(existing(output: output))
        }
    }
}
