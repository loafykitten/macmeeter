import MixerEngine
import MixerRemote

/// What an open sheet has collected, and how to save it. The mix can change underneath: a device can take a name or
/// move its channels, the menu bar can switch profiles, and a remote can do nearly anything.
struct Draft {
    enum Outcome: Equatable {
        /// Shows this output, if it is new.
        case saved(new: Bus?)
        /// Something changed, so the user has to look again.
        case refused
        /// Another profile is showing, so there is nothing left to edit.
        case outdated
    }

    /// What the sheet showed at first. Saving changes only what the user has changed since, however often it is
    /// refused, because anything else may have been changed by someone else.
    private struct Start {
        /// Whether this makes a new output.
        var isNew = false
        var name = ""
        var icon = DeviceIcon.microphone
        var exclusions = Set<Source>()
        var inputChannels: InputChannels?
        var device: Device?
    }

    /// Where an input comes out.
    private struct Listener: Hashable {
        let bus: Bus
        let device: String?
    }

    let editor: Editor
    private var start = Start()
    /// The mixer, and where the input came out, when the sheet opened or last said that this has changed.
    private var place: RemotePlace
    private var listeners: Set<Listener> = []
    /// The profiles as they were when the sheet opened or was last refused, so saving doesn't relabel or invalidate it
    /// as it closes.
    private(set) var original: Profiles
    var name = ""
    var exclusions = Set<Source>()
    var icon = DeviceIcon.microphone
    /// Nil if the user has to choose. Saving other changes must not choose for them.
    var inputChannels: InputChannels?
    /// Whether the device's channels changed after the sheet opened.
    private(set) var channelsMoved = false
    /// Whether an input was given another device just as it was being excluded.
    private var inputsMoved = false
    /// Whether what the user is about to let through would now be heard somewhere else.
    private var placeMoved = false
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
        place = profiles.place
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
            start.isNew = mix.outputs[bus] == nil
            // With no room for a new one, start with one that can be shared.
            if start.isNew, !profiles.canAddEndpoint { reused = profiles.reusableEndpoints.first }
            name = mix.outputs[bus]?.name ?? reused?.name ?? mix.suggestedVirtualName
            exclusions = mix.outputs[bus]?.exclusions ?? []
        }
        start.name = name
        start.icon = icon
        start.exclusions = exclusions
        start.inputChannels = inputChannels
        start.device = device
        listeners = listeners(in: profiles)
    }

    /// Whether this makes a new output.
    var isNew: Bool {
        start.isNew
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

    /// What the user has to look at before it can be saved, once there is a name.
    var problem: String? {
        if name.trimmed.isEmpty { return nil }
        if !accepts(in: original) { return "That name is already in use." }
        if !hasRoom(in: original) {
            return "Your profiles already use every virtual output available."
                + (original.reusableEndpoints.isEmpty ? "" : " Choose one to share.")
        }
        if inputsMoved { return "An input has just changed. Check which sources are excluded." }
        return placeMoved ? "The mixer has just changed. Check your choice, then save again." : nil
    }

    private func accepts(in profiles: Profiles) -> Bool {
        let mix = profiles.mix
        let title = title(in: profiles).trimmed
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

    /// What to call it: what the user typed, or whatever it is called by now.
    private func title(in profiles: Profiles) -> String {
        guard name == start.name else { return name }
        return switch editor {
        case let .input(source): profiles.mix.name(source)
        case let .output(bus), let .virtual(bus): profiles.mix.outputs[bus]?.name ?? name
        case .rename: profiles.current.name
        case .newProfile, .duplicate: name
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
        start.inputChannels = inputChannels
        channelsMoved = true
    }

    // MARK: Saving

    /// Whether what is being edited hasn't been removed or replaced.
    private func isStillThere(in profiles: Profiles) -> Bool {
        switch editor {
        case let .input(source): profiles.mix.channels[source] != nil
        case let .output(bus):
            profiles.mix.outputs[bus] != nil && profiles.mix.busMix(bus).device?.id == start.device?.id
        case let .virtual(bus): isNew || profiles.mix.outputs[bus] != nil
        case .newProfile, .duplicate, .rename: true
        }
    }

    /// Whether a new microphone still fits, or the one to share can still be shared.
    private func hasRoom(in profiles: Profiles) -> Bool {
        !isNew || reused.map(profiles.reusableEndpoints.contains) ?? profiles.canAddEndpoint
    }

    private func listeners(in profiles: Profiles) -> Set<Listener> {
        guard case let .input(source) = editor else { return [] }
        let mix = profiles.mix
        return Set(mix.outputs(hearing: source).map { Listener(bus: $0, device: mix.busMix($0).device?.id) })
    }

    /// Whether what this lets through would be something else by now, or be heard somewhere else.
    private func hasMoved(in profiles: Profiles) -> Bool {
        switch editor {
        case .input: inputChannels != start.inputChannels && !listeners(in: profiles).isSubset(of: listeners)
        case .virtual: !start.exclusions.isSubset(of: exclusions) && profiles.place != place
        default: false
        }
    }

    /// Inputs to exclude that aren't there any more. One that was given another device goes on under another name, and
    /// excluding the old one would only look as if it had worked.
    private func goneInputs(from mix: Mix) -> Set<Source> {
        exclusions.subtracting(start.exclusions).filter { $0.isInput && mix.channels[$0] == nil }
    }

    /// Those there are now, with what the user changed here.
    private func exclusions(in mix: Mix, for bus: Bus) -> Set<Source> {
        (mix.outputs[bus]?.exclusions ?? []).union(exclusions.subtracting(start.exclusions))
            .subtracting(start.exclusions.subtracting(exclusions))
    }

    mutating func save(to profiles: inout Profiles) -> Outcome {
        guard profiles.selected == original.selected else { return .outdated }
        let couldChoose = channelNames(in: profiles) == channelNames
        followChannels(of: profiles)
        guard isStillThere(in: profiles) else { return .outdated }
        let gone = goneInputs(from: profiles.mix)
        inputsMoved = !gone.isEmpty
        let isFine = couldChoose && accepts(in: profiles) && hasRoom(in: profiles) && gone.isEmpty
        placeMoved = isFine && hasMoved(in: profiles)
        guard isFine, !placeMoved else {
            original = profiles
            exclusions.subtract(gone)
            // Now that it says so, another yes counts.
            if placeMoved { (place, listeners) = (profiles.place, listeners(in: profiles)) }
            return .refused
        }
        apply(to: &profiles)
        guard isNew, case let .virtual(bus) = editor else { return .saved(new: nil) }
        return .saved(new: endpoint(for: bus))
    }

    private func endpoint(for bus: Bus) -> Bus {
        guard isNew, let reused else { return bus }
        return .virtual(reused.id)
    }

    private func apply(to profiles: inout Profiles) {
        let name = title(in: profiles)
        // Nil leaves the one it has by now.
        let newIcon = icon == start.icon ? nil : icon
        switch editor {
        case .newProfile: profiles.create(name, copyCurrent: false)
        case .duplicate: profiles.create(name, copyCurrent: true)
        case .rename: profiles.rename(name)
        case let .virtual(bus):
            let excluded = exclusions(in: profiles.mix, for: bus)
            profiles.mix.configureVirtual(endpoint(for: bus), name: name, excluding: excluded)
        case let .input(source):
            var new = profiles.mix
            new.customize(source, name: name, icon: newIcon ?? new.channels[source]?.icon ?? icon)
            // Only a choice made here counts as one.
            if let inputChannels, inputChannels != start.inputChannels {
                new.setInputChannels(inputChannels, of: source)
            }
            profiles.mix = new
        case let .output(bus):
            profiles.mix.customize(bus, name: name, icon: newIcon ?? profiles.mix.outputs[bus]?.icon ?? icon)
        }
    }
}
