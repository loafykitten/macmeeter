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
    @State private var deleting: Profile?

    private var deletionPrompt: String {
        "Delete “\((deleting ?? profiles.current).name)” and its saved mix?"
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
            Button("Delete profile…", systemImage: "trash", role: .destructive) { deleting = profiles.current }
                .disabled(profiles.items.count < 2)
            Divider()
            Text("Mix changes save automatically.")
        } label: {
            Label(profiles.current.name, systemImage: "rectangle.stack")
                .lineLimit(1).truncationMode(.tail)
        }
        .labelStyle(.titleAndIcon)
        .help("Profiles · " + profiles.current.name)
        .confirmationDialog(
            deletionPrompt,
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible,
            presenting: deleting
        ) { profile in
            Button("Delete profile", role: .destructive) { profiles.delete(profile.id) }
            Button("Cancel", role: .cancel) {}
        }
    }
}

struct EditSheet: View {
    @Binding var profiles: Profiles
    let reveal: (Bus) -> Void
    @State private var draft: Draft
    @Environment(\.dismiss) private var dismiss

    init(editor: Editor, profiles: Binding<Profiles>, reveal: @escaping (Bus) -> Void) {
        _profiles = profiles
        self.reveal = reveal
        _draft = State(initialValue: Draft(editor, of: profiles.wrappedValue))
    }

    private var isNew: Bool {
        if case let .virtual(bus) = draft.editor { draft.mix.outputs[bus] == nil } else { false }
    }

    private var title: String {
        switch draft.editor {
        case .newProfile: "New profile"
        case .duplicate: "Duplicate profile"
        case .rename: "Rename profile"
        case .input: "Edit input"
        case .output: "Edit physical output"
        case .virtual: isNew ? "Add virtual output" : "Edit virtual output"
        }
    }

    private var actionTitle: String {
        switch draft.editor {
        case .newProfile, .duplicate: "Create profile"
        case .rename: "Rename"
        case .input, .output: "Save"
        case .virtual: isNew ? "Add output" : "Save"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.title2.weight(.semibold))
            TextField("Name", text: $draft.name).textFieldStyle(.roundedBorder)
            if !draft.name.trimmed.isEmpty, !draft.isValid {
                Text("That name is already in use.").foregroundStyle(.orange)
            }
            details
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(actionTitle, action: save).disabled(!draft.isValid).keyboardShortcut(.defaultAction)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24).frame(width: 400)
        .onChange(of: profiles.mix.hardware) { draft.followChannels(of: profiles) }
    }

    @ViewBuilder
    private var details: some View {
        switch draft.editor {
        case .virtual:
            if isNew, !draft.original.reusableEndpoints.isEmpty { endpointPicker }
            exclusionMenu
            Text("Exclude a source to keep it out of this mix, even if you turn other sends on.")
                .foregroundStyle(.secondary)
            if draft.mix.hasDesktop, !draft.exclusions.contains(.desktop) {
                Text("Desktop audio always leaves out an app while it records from this microphone, "
                    + "so nobody on a call hears themselves.")
                    .foregroundStyle(.secondary)
            }
        case .input, .output:
            if let device = draft.device {
                HStack {
                    Text(device.name).foregroundStyle(.secondary).textSelection(.enabled)
                    Spacer()
                    Button("Use device name") { draft.name = device.name }
                        .disabled(draft.name.trimmed == device.name)
                }
            }
            if draft.asksForChannels {
                ChannelPicker(names: draft.channelNames, selection: $draft.inputChannels)
                if draft.channelsMoved {
                    Text("This device’s channels have just changed. Check your choice.").foregroundStyle(.orange)
                }
            }
            IconPicker(selection: $draft.icon)
        case .newProfile:
            Text("Start with no sources. To keep this mix, use Duplicate profile instead.")
        case .duplicate:
            Text("Copy all sources, outputs, mutes and levels. The two profiles will save independently.")
        case .rename:
            EmptyView()
        }
    }

    private var endpointPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Microphone", selection: $draft.reused) {
                if draft.original.canAddEndpoint { Text("New microphone").tag(Endpoint?.none) }
                ForEach(draft.original.reusableEndpoints, id: \.self) { Text($0.name).tag(Optional($0)) }
            }
            Text("Share one with another profile, and apps that use it won’t need setting up again.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    /// Exclusions outlive their source, so list them even after it leaves the mixer.
    private var exclusionOptions: [Source] {
        draft.mix.sources + draft.exclusions.filter { draft.mix.channels[$0] == nil }
    }

    private var exclusionMenu: some View {
        HStack {
            Text("Excluded sources")
            Spacer()
            Menu(draft.exclusions.isEmpty ? "None" : "\(draft.exclusions.count) selected") {
                ForEach(exclusionOptions) { source in
                    Toggle(draft.mix.name(source), isOn: Binding(
                        get: { draft.exclusions.contains(source) },
                        set: { exclude in
                            if exclude { draft.exclusions.insert(source) } else { draft.exclusions.remove(source) }
                        }
                    ))
                }
            }
            .disabled(exclusionOptions.isEmpty)
            .frame(width: 155)
        }
    }

    private func save() {
        switch draft.save(to: &profiles) {
        case let .saved(new):
            if let new { reveal(new) }
            dismiss()
        case .refused: break
        case .outdated: dismiss()
        }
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
