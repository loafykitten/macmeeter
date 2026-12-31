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
            isMuted: state.muted,
            status: state.unavailableReason ?? state.note?.label,
            isAvailable: state.unavailableReason == nil,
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

extension LevelKey {
    init?(_ level: RemoteLevel) {
        switch level {
        case let .send(source, output):
            guard let bus = Bus(key: output) else { return nil }
            self = .send(Source(rawValue: source), bus)
        case let .output(output):
            guard let bus = Bus(key: output) else { return nil }
            self = .output(bus)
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

extension MixerModel {
    private enum Refusal {
        static let profile = "Your Mac has switched to another profile."
        static let gone = "That isn’t in the mixer any more."
        static let name = "That name is already in use."
        static let unavailable = "That isn’t available any more."
        static let channels = "This device’s channels have just changed. Check your choice."
    }

    /// Do what a remote asks. Returns why not, in words for the user, if it can't be done.
    func perform(_ command: RemoteCommand, profile: UUID) -> String? {
        switch command {
        case let .setMixing(isMixing):
            if isMixing != self.isMixing { setMixing(isMixing) }
            return nil
        case let .selectProfile(id):
            guard profiles.items.contains(where: { $0.id == id }) else { return Refusal.unavailable }
            if id != profiles.selected { profiles.select(id) }
            return nil
        case let .deleteProfile(id):
            guard profiles.items.count > 1 else { return "The last profile can’t be deleted." }
            profiles.delete(id)
            return nil
        default:
            // Someone may have switched profiles on the Mac since. What was meant for one mustn't land in another.
            guard profile == profiles.selected else { return Refusal.profile }
            return performInProfile(command)
        }
    }

    private func performInProfile(_ command: RemoteCommand) -> String? {
        switch command {
        case let .setLevel(level, value):
            guard let key = LevelKey(level), has(key) else { return Refusal.gone }
            setLevel(value, for: key)
        case let .setSend(source, output, isOn):
            return change(source, output) { $0.setEnabled(isOn, $1, $2) }
        case let .setSourceMuted(source, isMuted):
            return change(source) { if $0.channels[$1]?.muted != isMuted { $0.toggleMute($1) } }
        case let .setOutputMuted(output, isMuted):
            return change(output: output) { if $0.busMix($1).muted != isMuted { $0.toggleMute($1) } }
        case let .removeSource(source): return change(source) { $0.remove($1) }
        case let .removeOutput(output): return change(output: output) { $0.removeOutput($1) }
        case let .reconnect(source): reconnect(Source(rawValue: source))
        case let .answer(notice, action):
            guard let action = notices.first(where: { $0.id == notice })?.actions
                .first(where: { $0.title == action && !$0.isLocal }) else { return Refusal.unavailable }
            action.perform()
        case .addDesktop: profiles.mix.addDesktop()
        case let .addApp(bundleID):
            guard let app = addableApps.first(where: { $0.bundleID == bundleID }) else { return Refusal.unavailable }
            profiles.mix.add(app)
        case let .addInput(id):
            guard let device = profiles.mix.availableInputs.first(where: { $0.id == id })
            else { return Refusal.unavailable }
            profiles.mix.addInput(device)
        case let .addPhysicalOutput(id):
            guard let device = profiles.mix.availableOutputs.first(where: { $0.id == id })
            else { return Refusal.unavailable }
            profiles.mix.addPhysical(device)
        case let .setDevice(output, id):
            guard let device = profiles.mix.hardware.outputs.first(where: { $0.id == id }), let bus = existing(output),
                  profiles.mix.canAssign(device, to: bus) else { return Refusal.unavailable }
            profiles.mix.assign(device, to: bus)
        default: return edit(command)
        }
        return nil
    }

    /// Everything the window does in a sheet.
    private func edit(_ command: RemoteCommand) -> String? {
        switch command {
        case let .createProfile(name): return save(.newProfile) { $0.name = name }
        case let .duplicateProfile(name): return save(.duplicate) { $0.name = name }
        case let .renameProfile(name): return save(.rename) { $0.name = name }
        case let .editInput(id, name, symbol, choice):
            let source = Source(rawValue: id)
            guard source.isInput, profiles.mix.channels[source] != nil else { return Refusal.gone }
            // It may have moved its channels, which nothing else announces.
            refreshDevices()
            let draft = Draft(.input(source), of: profiles)
            if let choice, choice.names != draft.channelNames { return Refusal.channels }
            return save(.input(source)) { draft in
                draft.name = name
                if let icon = DeviceIcon(rawValue: symbol) { draft.icon = icon }
                if let channels = choice.flatMap({ InputChannels($0.channels) }),
                   draft.channelNames.names(of: channels) != nil { draft.inputChannels = channels }
            }
        case let .editPhysicalOutput(output, name, symbol):
            guard let bus = existing(output), !bus.isVirtual else { return Refusal.gone }
            return save(.output(bus)) { draft in
                draft.name = name
                if let icon = DeviceIcon(rawValue: symbol) { draft.icon = icon }
            }
        case let .editVirtualOutput(output, name, excluded):
            guard let bus = existing(output), bus.isVirtual else { return Refusal.gone }
            return save(.virtual(bus)) { draft in
                draft.name = name
                draft.exclusions = Set(excluded.map(Source.init))
            }
        case let .addVirtualOutput(name, shared, excluded):
            let endpoint = profiles.reusableEndpoints.first { $0.id == shared }
            guard shared == nil ? profiles.canAddEndpoint : endpoint != nil else { return Refusal.unavailable }
            return save(.virtual(.virtual(UUID().uuidString))) { draft in
                draft.reused = endpoint
                draft.name = name
                draft.exclusions = Set(excluded.map(Source.init))
            }
        default: return nil
        }
    }

    private func save(_ editor: Editor, _ fill: (inout Draft) -> Void) -> String? {
        var draft = Draft(editor, of: profiles)
        fill(&draft)
        guard !draft.name.trimmed.isEmpty else { return "Enter a name." }
        var new = profiles
        guard case .saved = draft.save(to: &new) else { return Refusal.name }
        profiles = new
        return nil
    }

    private func has(_ key: LevelKey) -> Bool {
        let mix = profiles.mix
        return switch key {
        case let .send(source, bus): mix.channels[source] != nil && mix.outputs[bus] != nil
        case let .output(bus): mix.outputs[bus] != nil
        }
    }

    private func existing(_ output: String) -> Bus? {
        Bus(key: output).flatMap { profiles.mix.outputs[$0] == nil ? nil : $0 }
    }

    private func change(_ id: String, _ edit: (inout Mix, Source) -> Void) -> String? {
        let source = Source(rawValue: id)
        guard profiles.mix.channels[source] != nil else { return Refusal.gone }
        edit(&profiles.mix, source)
        return nil
    }

    private func change(_ id: String, _ output: String, _ edit: (inout Mix, Source, Bus) -> Void) -> String? {
        guard let bus = existing(output) else { return Refusal.gone }
        return change(id) { edit(&$0, $1, bus) }
    }

    private func change(output: String, _ edit: (inout Mix, Bus) -> Void) -> String? {
        guard let bus = existing(output) else { return Refusal.gone }
        edit(&profiles.mix, bus)
        return nil
    }
}
