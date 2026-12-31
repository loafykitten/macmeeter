import MixerEngine

/// What an open sheet has collected, and how to save it. The mix can change underneath: a device can take a name or
/// move its channels, and the menu bar can switch profiles.
struct Draft {
    enum Outcome: Equatable {
        /// Shows this output, if it is new.
        case saved(new: Bus?)
        /// Something changed, so the user has to look again.
        case refused
        /// Another profile is showing, so there is nothing left to edit.
        case outdated
    }

    let editor: Editor
    /// The profiles as they were when the sheet opened, so saving doesn't relabel or invalidate it as it closes.
    private(set) var original: Profiles
    var name = ""
    var exclusions = Set<Source>()
    var icon = DeviceIcon.microphone
    /// Nil if the user has to choose. Saving other changes must not choose for them.
    var inputChannels: InputChannels?
    /// Whether the device's channels changed after the sheet opened.
    private(set) var channelsMoved = false
    /// The other profile's microphone to use, or nil for a new one.
    var reused: Endpoint? {
        didSet {
            // Follow the choice unless the user has typed their own name.
            if name == oldValue?.name ?? mix.suggestedVirtualName { name = reused?.name ?? mix.suggestedVirtualName }
        }
    }

    init(_ editor: Editor, of profiles: Profiles) {
        self.editor = editor
        original = profiles
        switch editor {
        case .rename: name = profiles.current.name
        case .duplicate: name = profiles.current.name + " copy"
        case .newProfile: break
        case let .input(source):
            name = mix.name(source)
            icon = mix.channels[source]?.icon ?? .microphone
            inputChannels = mix.usableChannels(source)
        case let .output(bus):
            let output = mix.busMix(bus)
            name = output.name
            icon = output.icon ?? bus.defaultIcon
        case let .virtual(bus):
            // With no room for a new one, start with one that can be shared.
            if mix.outputs[bus] == nil, !profiles.canAddEndpoint { reused = profiles.reusableEndpoints.first }
            name = mix.outputs[bus]?.name ?? reused?.name ?? mix.suggestedVirtualName
            exclusions = mix.outputs[bus]?.exclusions ?? []
        }
    }

    var mix: Mix {
        original.mix
    }

    var device: Device? {
        switch editor {
        case let .input(source): mix.channels[source]?.device
        case let .output(bus): mix.busMix(bus).device
        default: nil
        }
    }

    var isValid: Bool {
        accepts(in: original) && hasRoom(in: original)
    }

    /// Why it can't be saved, once there is a name.
    var problem: String? {
        if name.trimmed.isEmpty { return nil }
        if !accepts(in: original) { return "That name is already in use." }
        return hasRoom(in: original) ? nil : "Your profiles already use every virtual output available."
    }

    private func accepts(in profiles: Profiles) -> Bool {
        let mix = profiles.mix
        let title = name.trimmed
        if title.isEmpty { return false }
        if title == device?.name { return true }
        switch editor {
        case let .virtual(bus), let .output(bus):
            return !mix.outputs.contains { $0.key != bus && $0.value.name.matches(title) }
        case let .input(source):
            return !mix.sources.contains { $0 != source && mix.name($0).matches(title) }
        case .newProfile, .duplicate, .rename:
            return profiles.accepts(title, renaming: editor == .rename)
        }
    }

    // MARK: Channels

    /// What the input's channels are called, or nothing if it is unplugged.
    var channelNames: [String] {
        channelNames(in: original)
    }

    private func channelNames(in profiles: Profiles) -> [String] {
        guard case .input = editor else { return [] }
        return device.flatMap { profiles.mix.hardware.channelNames[$0.id] } ?? []
    }

    /// Whether there is anything to choose between, or the choice made before no longer holds.
    var asksForChannels: Bool {
        guard case let .input(source) = editor, !channelNames.isEmpty else { return false }
        return channelNames.count > 1 || mix.usableChannels(source) == nil
    }

    /// Start the choice again if the channels aren't the ones it was made from. The same numbers now mean others.
    mutating func followChannels(of profiles: Profiles) {
        guard case let .input(source) = editor, profiles.selected == original.selected,
              channelNames(in: profiles) != channelNames else { return }
        original = profiles
        inputChannels = mix.usableChannels(source)
        channelsMoved = true
    }

    // MARK: Saving

    /// Whether a remote has removed what is being edited.
    private func isStillThere(in profiles: Profiles) -> Bool {
        switch editor {
        case let .input(source): profiles.mix.channels[source] != nil
        case let .output(bus): profiles.mix.outputs[bus] != nil && profiles.mix.busMix(bus).device?.id == device?.id
        case let .virtual(bus): mix.outputs[bus] == nil || profiles.mix.outputs[bus] != nil
        case .newProfile, .duplicate, .rename: true
        }
    }

    /// Whether a new microphone still fits, or the one to share can still be shared.
    private func hasRoom(in profiles: Profiles) -> Bool {
        guard case let .virtual(bus) = editor, mix.outputs[bus] == nil else { return true }
        return reused.map(profiles.reusableEndpoints.contains) ?? profiles.canAddEndpoint
    }

    /// Only what changed here. A remote may have excluded something else since, and that has to stay.
    private func exclusions(in current: Mix, for bus: Bus) -> Set<Source> {
        let before = mix.outputs[bus]?.exclusions ?? []
        let now = current.outputs[bus]?.exclusions ?? []
        return now.union(exclusions.subtracting(before)).subtracting(before.subtracting(exclusions))
    }

    mutating func save(to profiles: inout Profiles) -> Outcome {
        guard profiles.selected == original.selected else { return .outdated }
        let couldChoose = channelNames(in: profiles) == channelNames
        followChannels(of: profiles)
        guard isStillThere(in: profiles) else { return .outdated }
        guard couldChoose, accepts(in: profiles), hasRoom(in: profiles) else {
            original = profiles
            if reused == nil, !profiles.canAddEndpoint { reused = profiles.reusableEndpoints.first }
            return .refused
        }
        apply(to: &profiles)
        guard case let .virtual(bus) = editor, mix.outputs[bus] == nil else { return .saved(new: nil) }
        return .saved(new: endpoint(for: bus))
    }

    private func endpoint(for bus: Bus) -> Bus {
        reused.map { .virtual($0.id) } ?? bus
    }

    private func apply(to profiles: inout Profiles) {
        switch editor {
        case .newProfile: profiles.create(name, copyCurrent: false)
        case .duplicate: profiles.create(name, copyCurrent: true)
        case .rename: profiles.rename(name)
        case let .virtual(bus):
            let excluded = exclusions(in: profiles.mix, for: bus)
            profiles.mix.configureVirtual(endpoint(for: bus), name: name, excluding: excluded)
        case let .input(source):
            var new = profiles.mix
            new.customize(source, name: name, icon: icon)
            // Only a choice made here counts as one.
            if let inputChannels, inputChannels != mix.usableChannels(source) {
                new.setInputChannels(inputChannels, of: source)
            }
            profiles.mix = new
        case let .output(bus): profiles.mix.customize(bus, name: name, icon: icon)
        }
    }
}
