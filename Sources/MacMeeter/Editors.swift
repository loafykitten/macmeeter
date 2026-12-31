import MixerEngine
import SwiftUI

enum Editor: Identifiable, Hashable {
    case newProfile, duplicate, rename
    case virtual(Bus)
    case input(Source)
    case output(Bus)

    var id: Self {
        self
    }
}

struct ProfileMenu: View {
    @Binding var profiles: Profiles
    @Binding var editor: Editor?
    @State private var deleting = false

    private var deletionPrompt: String {
        "Delete “\(profiles.current.name)” and its saved mix?"
    }

    var body: some View {
        Menu {
            Picker("Profiles", selection: Binding(get: { profiles.selected }, set: { profiles.select($0) })) {
                ForEach(profiles.items) { item in Text(item.name).tag(item.id) }
            }
            .pickerStyle(.inline)
            Divider()
            Button("New profile…", systemImage: "plus") { editor = .newProfile }
            Button("Duplicate profile…", systemImage: "square.on.square") { editor = .duplicate }
            Button("Rename profile…", systemImage: "pencil") { editor = .rename }
            Button("Delete profile…", systemImage: "trash", role: .destructive) { deleting = true }
                .disabled(profiles.items.count < 2)
            Divider()
            Text("Mix changes save automatically.")
        } label: {
            Label(profiles.current.name, systemImage: "rectangle.stack")
                .lineLimit(1).truncationMode(.tail)
        }
        .labelStyle(.titleAndIcon)
        .help("Profiles · " + profiles.current.name)
        .confirmationDialog(deletionPrompt, isPresented: $deleting, titleVisibility: .visible) {
            Button("Delete profile", role: .destructive) { profiles.deleteCurrent() }
            Button("Cancel", role: .cancel) {}
        }
    }
}

struct EditSheet: View {
    let editor: Editor
    @Binding var profiles: Profiles
    let reveal: (Bus) -> Void
    /// The profiles as they were when the sheet opened, so saving doesn't relabel or invalidate it as it closes.
    @State private var original: Profiles
    @State private var name: String
    @State private var exclusions: Set<Source>
    @State private var icon: DeviceIcon
    /// Nil if the user hasn't chosen, and the choice wasn't obvious. Saving other changes must not choose for them.
    @State private var inputChannels: InputChannels?
    /// The other profile's microphone to use, or nil for a new one.
    @State private var reused: Endpoint?
    @Environment(\.dismiss) private var dismiss

    init(editor: Editor, profiles: Binding<Profiles>, reveal: @escaping (Bus) -> Void) {
        self.editor = editor
        _profiles = profiles
        self.reveal = reveal
        let original = profiles.wrappedValue
        let mix = original.mix
        var name = ""
        var exclusions = Set<Source>()
        var icon = DeviceIcon.microphone
        var inputChannels: InputChannels?
        var reused: Endpoint?
        switch editor {
        case .rename: name = original.current.name
        case .duplicate: name = original.current.name + " copy"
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
            if mix.outputs[bus] == nil, !original.canAddEndpoint { reused = original.reusableEndpoints.first }
            name = mix.outputs[bus]?.name ?? reused?.name ?? mix.suggestedVirtualName
            exclusions = mix.outputs[bus]?.exclusions ?? []
        }
        _original = State(initialValue: original)
        _name = State(initialValue: name)
        _exclusions = State(initialValue: exclusions)
        _icon = State(initialValue: icon)
        _inputChannels = State(initialValue: inputChannels)
        _reused = State(initialValue: reused)
    }

    private var mix: Mix {
        original.mix
    }

    private var title: String {
        switch editor {
        case .newProfile: "New profile"
        case .duplicate: "Duplicate profile"
        case .rename: "Rename profile"
        case .input: "Edit input"
        case .output: "Edit physical output"
        case let .virtual(bus): mix.outputs[bus] == nil ? "Add virtual output" : "Edit virtual output"
        }
    }

    private var actionTitle: String {
        switch editor {
        case .newProfile, .duplicate: "Create profile"
        case .rename: "Rename"
        case .input, .output: "Save"
        case let .virtual(bus): mix.outputs[bus] == nil ? "Add output" : "Save"
        }
    }

    private var device: Device? {
        switch editor {
        case let .input(source): mix.channels[source]?.device
        case let .output(bus): mix.busMix(bus).device
        default: nil
        }
    }

    private var valid: Bool {
        accepts(in: original)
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

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.title2.weight(.semibold))
            TextField("Name", text: $name).textFieldStyle(.roundedBorder)
            if !name.trimmed.isEmpty, !valid {
                Text("That name is already in use.").foregroundStyle(.orange)
            }
            details
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(actionTitle, action: save).disabled(!valid).keyboardShortcut(.defaultAction)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24).frame(width: 400)
    }

    @ViewBuilder
    private var details: some View {
        switch editor {
        case let .virtual(bus):
            if mix.outputs[bus] == nil, !original.reusableEndpoints.isEmpty { endpointPicker }
            exclusionMenu
            Text("Exclude a source to keep it out of this mix, even if you turn other sends on.")
                .foregroundStyle(.secondary)
        case .input, .output:
            if let device {
                HStack {
                    Text(device.name).foregroundStyle(.secondary).textSelection(.enabled)
                    Spacer()
                    Button("Use device name") { name = device.name }
                        .disabled(name.trimmed == device.name)
                }
            }
            if case .input = editor, channelNames.count > 1 || !channelNames.loopbackChannels.isEmpty {
                ChannelPicker(names: channelNames, selection: $inputChannels)
            }
            IconPicker(selection: $icon)
        case .newProfile:
            Text("Start with no sources. To keep this mix, use Duplicate profile instead.")
        case .duplicate:
            Text("Copy all sources, outputs, mutes and levels. The two profiles will save independently.")
        case .rename:
            EmptyView()
        }
    }

    private var channelNames: [String] {
        device.flatMap { mix.hardware.channelNames[$0.id] } ?? []
    }

    private var endpointPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Microphone", selection: $reused) {
                if original.canAddEndpoint { Text("New microphone").tag(Endpoint?.none) }
                ForEach(original.reusableEndpoints, id: \.self) { Text($0.name).tag(Optional($0)) }
            }
            Text("Share one with another profile, and apps that use it won’t need setting up again.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .onChange(of: reused) { old, new in
            // Follow the choice unless the user has typed their own name.
            if name == old?.name ?? mix.suggestedVirtualName { name = new?.name ?? mix.suggestedVirtualName }
        }
    }

    /// Exclusions outlive their source, so list them even after it leaves the mixer.
    private var exclusionOptions: [Source] {
        mix.sources + exclusions.filter { mix.channels[$0] == nil }
    }

    private var exclusionMenu: some View {
        HStack {
            Text("Excluded sources")
            Spacer()
            Menu(exclusions.isEmpty ? "None" : "\(exclusions.count) selected") {
                ForEach(exclusionOptions) { source in
                    Toggle(mix.name(source), isOn: Binding(
                        get: { exclusions.contains(source) },
                        set: { exclude in
                            if exclude { exclusions.insert(source) } else { exclusions.remove(source) }
                        }
                    ))
                }
            }
            .disabled(exclusionOptions.isEmpty)
            .frame(width: 155)
        }
    }

    private func save() {
        // A device change can take the name while the sheet is open. Stay open and say so.
        guard accepts(in: profiles) else {
            original = profiles
            return
        }
        switch editor {
        case .newProfile: profiles.create(name, copyCurrent: false)
        case .duplicate: profiles.create(name, copyCurrent: true)
        case .rename: profiles.rename(name)
        case let .virtual(bus):
            let chosen = reused.map { Bus.virtual($0.id) } ?? bus
            profiles.mix.configureVirtual(chosen, name: name, excluding: exclusions)
            if mix.outputs[bus] == nil { reveal(chosen) }
        case let .input(source):
            var mix = profiles.mix
            mix.customize(source, name: name, icon: icon)
            if let inputChannels { mix.setInputChannels(inputChannels, of: source) }
            profiles.mix = mix
        case let .output(bus): profiles.mix.customize(bus, name: name, icon: icon)
        }
        dismiss()
    }
}

/// Any single channel, or any neighbouring pair.
private struct ChannelPicker: View {
    let names: [String]
    @Binding var selection: InputChannels?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Channels", selection: $selection) {
                if selection == nil { Text("Choose…").tag(InputChannels?.none) }
                Section("Mono") {
                    ForEach(names.indices, id: \.self) { Text(label($0)).tag(Optional(InputChannels.mono($0))) }
                }
                Section("Stereo") {
                    ForEach(names.indices.dropLast(), id: \.self) { channel in
                        Text("\(label(channel)) + \(label(channel + 1))").tag(InputChannels.stereo(
                            channel,
                            channel + 1
                        ))
                    }
                }
            }
            if usesLoopback {
                Label(
                    "Loopback carries this Mac’s own sound. Sending it back out can echo.",
                    systemImage: "exclamationmark.triangle"
                )
                .font(.callout).foregroundStyle(.orange)
            }
        }
    }

    /// Before anything is chosen, warn if every channel is one.
    private var usesLoopback: Bool {
        guard let selection else { return names.loopbackChannels.count == names.count }
        return names.carryLoopback(selection)
    }

    private func label(_ channel: Int) -> String {
        let name = names[channel]
        return name.isEmpty || Int(name) != nil ? "Channel \(channel + 1)" : name
    }
}

private struct IconPicker: View {
    @Binding var selection: DeviceIcon

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 8), spacing: 8) {
            ForEach(DeviceIcon.allCases) { icon in
                let selected = icon == selection
                Button { selection = icon } label: {
                    Image(systemName: icon.rawValue)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(selected ? Palette.teal : Color.primary)
                        .frame(width: 36, height: 36)
                        .background(selected ? Palette.teal.opacity(0.15) : Color.primary.opacity(0.05),
                                    in: RoundedRectangle(cornerRadius: 9))
                        .overlay(RoundedRectangle(cornerRadius: 9)
                            .stroke(selected ? Palette.teal : .clear, lineWidth: 1.5))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(describing: icon).capitalized)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }
}
