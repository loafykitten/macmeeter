import MixerRemote
import SwiftUI

/// A form with a name, that saves or changes nothing.
private struct Editor<Content: View>: View {
    let title: String
    let action: String
    let isValid: Bool
    let save: () -> Void
    @ViewBuilder let content: Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form { content }
                .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        ConfirmButton(title: action) {
                            save()
                            dismiss()
                        }
                        .disabled(!isValid)
                    }
                }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct NameField: View {
    @Binding var name: String
    /// Names that belong to something else.
    let taken: [String]

    var body: some View {
        TextField("Name", text: $name).submitLabel(.done).autocorrectionDisabled()
        if name.isTaken(in: taken) {
            Text("That name is already in use.").font(.footnote).foregroundStyle(Palette.warning)
        }
    }
}

private extension String {
    /// Nil if the user has left it as it was, because someone else may have changed it since.
    func unless(_ before: String) -> String? {
        self == before ? nil : trimmed
    }

    var trimmed: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func isTaken(in names: [String]) -> Bool {
        names.contains { $0.localizedCaseInsensitiveCompare(trimmed) == .orderedSame }
    }

    func isFree(in names: [String]) -> Bool {
        !trimmed.isEmpty && !isTaken(in: names)
    }
}

struct ProfileSheet: View {
    let mix: RemoteMix
    let sheet: MixerSheet
    @Environment(MixerStore.self) private var store
    @Environment(\.perform) private var perform
    /// What the profile was called at first.
    @State private var before: String
    @State private var name: String

    init(mix: RemoteMix, sheet: MixerSheet) {
        self.mix = mix
        self.sheet = sheet
        let current = mix.profiles.first { $0.id == mix.profile }?.name ?? ""
        _before = State(initialValue: current)
        _name = State(initialValue: sheet == .newProfile ? "" : sheet == .renameProfile ? current : current + " copy")
    }

    private var taken: [String] {
        mix.profiles.filter { sheet != .renameProfile || $0.id != mix.profile }.map(\.name)
    }

    private var title: String {
        switch sheet {
        case .newProfile: "New profile"
        case .duplicateProfile: "Duplicate profile"
        default: "Rename profile"
        }
    }

    var body: some View {
        Editor(title: title, action: sheet == .renameProfile ? "Rename" : "Create profile",
               isValid: name.isFree(in: taken), save: save) {
            Section {
                NameField(name: $name, taken: taken)
            } footer: {
                switch sheet {
                case .newProfile: Text("Start with no sources. To keep this mix, use Duplicate profile instead.")
                case .duplicateProfile: Text("Copy all sources, outputs, mutes and levels.")
                default: EmptyView()
                }
            }
        }
    }

    private func save() {
        switch sheet {
        case .newProfile: perform(.createProfile(name: name.trimmed))
        case .duplicateProfile: perform(.duplicateProfile(name: name.trimmed))
        default: if let name = name.unless(before) { perform(.renameProfile(name: name)) }
        }
    }
}

private struct Original {
    let name, symbol: String
}

struct InputEditor: View {
    let mix: RemoteMix
    let source: RemoteSource
    @Environment(MixerStore.self) private var store
    @Environment(\.perform) private var perform
    /// What the sheet showed at first.
    @State private var before: Original
    @State private var name: String
    @State private var symbol: String
    /// Where it was heard then.
    @State private var outputs: Set<String>
    /// Nil until the user picks some here. Saving other changes must not choose for them.
    @State private var picked: [Int]?

    init(mix: RemoteMix, source: RemoteSource) {
        self.mix = mix
        self.source = source
        _before = State(initialValue: Original(name: source.name, symbol: source.symbol))
        _outputs = State(initialValue: mix.outputs(hearing: source))
        _name = State(initialValue: source.name)
        _symbol = State(initialValue: source.symbol)
    }

    var body: some View {
        let taken = mix.sources.filter { $0.id != source.id }.map(\.name)
        let channels = store.options.channels[source.id]
        Editor(title: "Edit input", action: "Save", isValid: name.isFree(in: taken)) {
            perform(.editInput(source: source.id, name: name.unless(before.name), symbol: symbol.unless(before.symbol),
                               channels: picked.map { .init(channels: $0, names: channels?.names ?? []) },
                               heardIn: outputs))
        } content: {
            Section {
                NameField(name: $name, taken: taken)
                if let device = source.detail { UseDeviceName(name: $name, device: device) }
            }
            if let channels { ChannelPicker(channels: channels, picked: $picked) }
            SymbolPicker(symbols: store.options.symbols, selection: $symbol)
        }
        // The same numbers now mean other channels, so the choice starts again.
        .onChange(of: channels?.names) { picked = nil }
    }
}

struct OutputEditor: View {
    let mix: RemoteMix
    let output: RemoteOutput
    @Environment(MixerStore.self) private var store
    @Environment(\.perform) private var perform
    /// What the sheet showed at first.
    @State private var before: Original
    @State private var name: String
    @State private var symbol: String

    init(mix: RemoteMix, output: RemoteOutput) {
        self.mix = mix
        self.output = output
        _before = State(initialValue: Original(name: output.name, symbol: output.symbol))
        _name = State(initialValue: output.name)
        _symbol = State(initialValue: output.symbol)
    }

    var body: some View {
        let taken = mix.outputs.filter { $0.id != output.id }.map(\.name)
        Editor(title: "Edit physical output", action: "Save", isValid: name.isFree(in: taken)) {
            perform(.editPhysicalOutput(output.id, name: name.unless(before.name),
                                        symbol: symbol.unless(before.symbol)))
        } content: {
            Section {
                NameField(name: $name, taken: taken)
                if let device = store.options.devices[output.id] { UseDeviceName(name: $name, device: device.name) }
            }
            SymbolPicker(symbols: store.options.symbols, selection: $symbol)
        }
    }
}

struct MicrophoneEditor: View {
    let mix: RemoteMix
    /// Nil for a new one.
    let output: RemoteOutput?
    @Environment(MixerStore.self) private var store
    @Environment(\.perform) private var perform
    @State private var name = ""
    @State private var excluded: Set<String> = []
    @State private var before: Set<String> = []
    @State private var oldName = ""
    /// Another profile's microphone to use, or nil for a new one.
    @State private var shared: String?

    var body: some View {
        let options = store.options
        let taken = mix.outputs.filter { $0.id != output?.id }.map(\.name)
        let hasRoom = output != nil || shared != nil || options.canAddMicrophone
        Editor(title: output == nil ? "Add virtual output" : "Edit virtual output",
               action: output == nil ? "Add output" : "Save", isValid: name.isFree(in: taken) && hasRoom) {
            if let output {
                // Compared with what this sheet showed at first, not with what the Mac may have now.
                perform(.editVirtualOutput(output.id, name: name.unless(oldName), exclude: excluded.subtracting(before),
                                           include: before.subtracting(excluded)))
            } else {
                perform(.addVirtualOutput(name: name.trimmed, shared: shared, excluded: excluded))
            }
        } content: {
            Section { NameField(name: $name, taken: taken) }
            if output == nil, !options.sharedMicrophones.isEmpty {
                Section {
                    Picker("Microphone", selection: $shared) {
                        if options.canAddMicrophone {
                            Text("New microphone").tag(String?.none)
                        } else if shared == nil {
                            Text("Choose…").tag(String?.none)
                        }
                        ForEach(options.sharedMicrophones) { Text($0.name).tag(Optional($0.id)) }
                    }
                } footer: {
                    Text("Share one with another profile, and apps that use it won’t need setting up again.")
                }
            }
            if !mix.sources.isEmpty {
                Section {
                    ForEach(mix.sources) { source in
                        Toggle(source.name, isOn: Binding(
                            get: { excluded.contains(source.id) },
                            set: { if $0 { excluded.insert(source.id) } else { excluded.remove(source.id) } }
                        ))
                    }
                } header: {
                    Text("Excluded sources")
                } footer: {
                    Text("Exclude a source to keep it out of this mix, even if you turn other sends on.")
                }
            }
        }
        .onAppear {
            oldName = output?.name ?? ""
            name = output?.name ?? options.suggestedMicrophoneName
            // Including any whose source has left the mixer.
            before = output?.excluded ?? []
            excluded = before
            if output == nil, !options.canAddMicrophone { shared = options.sharedMicrophones.first?.id }
        }
        .onChange(of: shared) { old, new in
            /// Follow the choice unless the user has typed their own name.
            func title(_ id: String?) -> String {
                options.sharedMicrophones.first { $0.id == id }?.name ?? options.suggestedMicrophoneName
            }
            if name == title(old) || name.isEmpty { name = title(new) }
        }
    }
}

// MARK: Parts

private struct UseDeviceName: View {
    @Binding var name: String
    let device: String

    var body: some View {
        LabeledContent(device) {
            Button("Use device name") { name = device }.disabled(name.trimmed == device)
        }
        .font(.subheadline)
    }
}

/// Any single channel, or any neighbouring pair.
private struct ChannelPicker: View {
    let channels: RemoteOptions.Channels
    @Binding var picked: [Int]?

    var body: some View {
        let current = picked ?? channels.picked
        Section {
            Picker("Channels", selection: Binding(get: { current }, set: { picked = $0 })) {
                if current == nil { Text("Choose…").tag([Int]?.none) }
                Section("Mono") {
                    ForEach(channels.names.indices, id: \.self) { Text(label($0)).tag(Optional([$0])) }
                }
                Section("Stereo") {
                    ForEach(channels.names.indices.dropLast(), id: \.self) { channel in
                        Text("\(label(channel)) + \(label(channel + 1))").tag(Optional([channel, channel + 1]))
                    }
                }
            }
        } footer: {
            if (current ?? Array(channels.names.indices)).contains(where: channels.loopback.contains) {
                Label("Loopback carries your Mac’s own sound. Sending it back out can echo.",
                      systemImage: "exclamationmark.triangle").foregroundStyle(Palette.warning)
            }
        }
    }

    private func label(_ channel: Int) -> String {
        let name = channels.names[channel]
        return name.isEmpty || Int(name) != nil ? "Channel \(channel + 1)" : name
    }
}

private struct SymbolPicker: View {
    let symbols: [String]
    @Binding var selection: String

    var body: some View {
        Section("Icon") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 46), spacing: 8)], spacing: 8) {
                ForEach(symbols, id: \.self) { symbol in
                    let isSelected = symbol == selection
                    Button { selection = symbol } label: {
                        Image(systemName: symbol).font(.system(size: 19, weight: .medium))
                            .foregroundStyle(isSelected ? Palette.teal : Color.primary)
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .background(isSelected ? Palette.teal.opacity(0.15) : Color.primary.opacity(0.05),
                                        in: RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12)
                                .stroke(isSelected ? Palette.teal : .clear, lineWidth: 1.5))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(symbol.split(separator: ".").first.map(String.init) ?? symbol)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(.vertical, 4)
        }
    }
}
