import MixerRemote
import SwiftUI

struct SheetView: View {
    let sheet: MixerSheet
    @Environment(MixerStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let mix = store.mix {
            switch sheet {
            // What a sheet is about can be removed on the Mac.
            case let .source(id) where mix.source(id) == nil, let .editInput(id) where mix.source(id) == nil,
                 let .editOutput(id) where mix.output(id) == nil,
                 let .editMicrophone(id?) where mix.output(id) == nil:
                Color.clear.onAppear { dismiss() }
            case let .source(id): SourceSheet(mix: mix, id: id)
            case .notices: NoticesSheet(mix: mix)
            case .summaries: SummariesSheet(mix: mix)
            case .addSource: AddSourceSheet(mix: mix)
            case .addOutput: AddOutputSheet()
            case .newProfile, .duplicateProfile, .renameProfile: ProfileSheet(mix: mix, sheet: sheet)
            case let .editInput(id): if let source = mix.source(id) { InputEditor(mix: mix, source: source) }
            case let .editOutput(id): if let output = mix.output(id) { OutputEditor(mix: mix, output: output) }
            case let .editMicrophone(id): MicrophoneEditor(mix: mix, output: id.flatMap(mix.output))
            }
        }
    }
}

/// A sheet with a title and a way out. What it does happens at once, so there is nothing to confirm.
struct SheetFrame<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close", systemImage: "xmark") { dismiss() }.tint(.primary)
                    }
                }
        }
    }
}

// MARK: One source

/// One row of the Mac's mixer: one source in every output.
private struct SourceSheet: View {
    let mix: RemoteMix
    let id: String
    @Environment(\.perform) private var perform
    @Environment(\.dismiss) private var dismiss
    @State private var isRemoving = false
    @State private var isReconnecting = false
    @State private var isEditing = false

    var body: some View {
        if let source = mix.source(id) {
            NavigationStack {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(mix.outputs) { output in
                            VStack(alignment: .leading, spacing: 0) {
                                HStack(spacing: 10) {
                                    OutputIcon(output: output, size: 30)
                                    Text(output.name).font(.subheadline.weight(.medium))
                                    if let status = output.isMuted ? "Muted" : output.status {
                                        Text(status).font(.caption)
                                            .foregroundStyle(output.isMuted ? Palette.muted : Palette.warning)
                                            .waitsForMute(of: [output.id])
                                    }
                                }
                                .padding(.top, 10)
                                SendCell(source: source, output: output).padding(.leading, -7)
                            }
                            .padding(.leading, 14).padding(.trailing, 14).padding(.bottom, 4)
                            if output.id != mix.outputs.last?.id { Rule(inset: 54) }
                        }
                    }
                    .panel()
                    .padding(.horizontal, 16).padding(.top, 4)
                }
                .safeAreaInset(edge: .top, spacing: 8) { header(source) }
                .scrollBounceBehavior(.basedOnSize)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { menu(source) }
                    ToolbarItem(placement: .confirmationAction) {
                        ConfirmButton { dismiss() }
                    }
                }
            }
            .presentationDetents([.medium, .large])
            .confirmationDialog("Remove “\(source.name)” from the mixer?", isPresented: $isRemoving,
                                titleVisibility: .visible) {
                Button("Remove from mixer", role: .destructive) {
                    perform(.removeSource(id))
                    dismiss()
                }
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog("Reconnect “\(source.name)”?", isPresented: $isReconnecting,
                                titleVisibility: .visible) {
                Button("Reconnect") { perform(.reconnect(source: id)) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("For an app that is silent when it shouldn’t be. Until your Mac hears it again, it plays at its "
                    + "own volume, which may be louder.")
            }
            .sheet(isPresented: $isEditing) { InputEditor(mix: mix, source: source) }
        }
    }

    private func header(_ source: RemoteSource) -> some View {
        HStack(spacing: 14) {
            SourceIcon(source: source, size: 52)
            VStack(alignment: .leading, spacing: 5) {
                Text(source.name).font(.title3.weight(.semibold)).lineLimit(2)
                if let status = source.isMuted ? "Muted" : source.status ?? source.detail {
                    Text(status).font(.subheadline).foregroundStyle(source.isMuted ? Palette.muted : Palette.subdued)
                        .waitsForMute(of: [source.id])
                }
                if !source.isMuted, source.status == nil {
                    Meter(id: source.id, color: Palette.subdued).frame(maxWidth: 160)
                }
            }
            Spacer()
            MuteButton(source: source, perform: perform)
        }
        .padding(.horizontal, 24)
    }

    private func menu(_ source: RemoteSource) -> some View {
        Menu("More", systemImage: "ellipsis") {
            if source.kind == .input {
                Button("Edit input…", systemImage: "pencil") { isEditing = true }
            } else if source.canReconnect {
                Button("Reconnect…", systemImage: "arrow.clockwise") { isReconnecting = true }
            }
            Button("Remove from mixer…", systemImage: "minus.circle", role: .destructive) { isRemoving = true }
        }
        .tint(.primary)
    }
}

// MARK: Lists

private struct NoticesSheet: View {
    let mix: RemoteMix

    var body: some View {
        SheetFrame(title: "Notices") {
            List(mix.notices) { notice in
                VStack(alignment: .leading, spacing: 10) {
                    NoticeText(notice: notice)
                    HStack { NoticeActions(notice: notice) }
                }
                .padding(.vertical, 4)
            }
            .overlay { if mix.notices.isEmpty { ContentUnavailableView("All clear", systemImage: "checkmark") } }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct SummariesSheet: View {
    let mix: RemoteMix

    var body: some View {
        SheetFrame(title: "Virtual outputs") {
            List {
                Section {
                    ForEach(mix.outputs.filter(\.isVirtual)) { output in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(output.name).font(.headline).foregroundStyle(output.color)
                            Text(mix.summary(of: output)).waitsForMute(of: mix.mutes(for: output))
                        }
                    }
                } footer: {
                    Text("Muting here changes only these mixes. An app that uses a microphone directly still hears it.")
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct AddSourceSheet: View {
    let mix: RemoteMix
    @Environment(MixerStore.self) private var store
    @Environment(\.perform) private var perform
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    var body: some View {
        let options = store.options
        SheetFrame(title: "Add source") {
            List {
                if options.canAddDesktop, search.isEmpty {
                    Button { add(.addDesktop) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Desktop audio")
                            Text("Every app you don’t add by itself").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                section("Apps", options.apps) { .addApp(bundleID: $0) } footer: {
                    let output = mix.outputs.first
                    Text(output?.device == nil ? "New apps start with all sends off."
                        : "New apps go to \(output?.name ?? "your first output") only.")
                }
                section("Inputs", options.inputs) { .addInput(device: $0) } footer: {
                    Text(options.inputs.isEmpty ? "No other inputs available." : "New inputs start with all sends off.")
                }
            }
            .tint(.primary)
            .searchable(text: $search, prompt: "Apps and inputs")
        }
    }

    private func section(_ title: String, _ choices: [RemoteOptions.Choice],
                         _ command: @escaping (String) -> RemoteCommand,
                         @ViewBuilder footer: () -> some View) -> some View {
        Section {
            ForEach(choices.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }) { choice in
                Button(choice.name) { add(command(choice.id)) }
            }
        } header: {
            Text(title)
        } footer: {
            footer()
        }
    }

    private func add(_ command: RemoteCommand) {
        perform(command)
        dismiss()
    }
}

private struct AddOutputSheet: View {
    @Environment(MixerStore.self) private var store
    @Environment(\.perform) private var perform
    @Environment(\.dismiss) private var dismiss
    @Environment(\.showSheet) private var showSheet
    @State private var isAddingMicrophone = false

    var body: some View {
        let options = store.options
        SheetFrame(title: "Add output") {
            List {
                Section {
                    ForEach(options.canAddPhysicalOutput ? options.outputs : []) { device in
                        Button(device.name) {
                            perform(.addPhysicalOutput(device: device.id))
                            dismiss()
                        }
                    }
                } header: {
                    Text("Physical outputs")
                } footer: {
                    Text(options.canAddPhysicalOutput
                        ? options.outputs.isEmpty ? "No other outputs available." : "Each device can carry one mix."
                        : "Up to three physical outputs per profile.")
                }
                Section {
                    Button("Virtual output…") { isAddingMicrophone = true }.disabled(!options.canAddVirtualOutput)
                } header: {
                    Text("Virtual outputs")
                } footer: {
                    Text(options.canAddVirtualOutput ? "Other apps on your Mac can use its mix as a microphone."
                        : "Your profiles already use every virtual output available.")
                }
            }
            .tint(.primary)
        }
        .presentationDetents([.medium, .large])
        .sheet(isPresented: $isAddingMicrophone) {
            if let mix = store.mix { MicrophoneEditor(mix: mix, output: nil).onDisappear { dismiss() } }
        }
    }
}

/// An output's settings: its name, its device, and removing it.
struct OutputMenu<Label: View>: View {
    let output: RemoteOutput
    @ViewBuilder let label: Label
    @Environment(MixerStore.self) private var store
    @Environment(\.perform) private var perform
    @Environment(\.showSheet) private var showSheet
    @State private var isRemoving = false

    var body: some View {
        Menu {
            Button(output.isVirtual ? "Edit virtual output…" : "Edit physical output…", systemImage: "pencil") {
                showSheet(output.isVirtual ? .editMicrophone(output.id) : .editOutput(output.id))
            }
            if !output.isVirtual { devices }
            if output.isVirtual || (store.mix?.outputs.count { !$0.isVirtual } ?? 0) > 1 {
                Divider()
                Button("Remove output…", systemImage: "trash", role: .destructive) { isRemoving = true }
            }
        } label: {
            label.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(output.name + " settings")
        .accessibilityValue(output.status ?? output.detail ?? "")
        .confirmationDialog("Remove “\(output.name)” and its sends?", isPresented: $isRemoving,
                            titleVisibility: .visible) {
            Button("Remove output", role: .destructive) {
                perform(.removeOutput(output.id))
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if output.isVirtual { Text("An app that uses it as its microphone may lose it.") }
        }
        // Another window can show another output here while this is open.
        .onChange(of: output.id) { isRemoving = false }
    }

    private var devices: some View {
        let inputs = store.mix?.inputs(heardIn: output.id) ?? []
        return Section("Device") {
            if let current = store.options.devices[output.id] {
                Button(current.name, systemImage: "checkmark") {}
            }
            ForEach(store.options.outputs) { device in
                Button(device.name) {
                    perform(.setDevice(output: output.id, device: device.id, hearing: inputs))
                }
            }
        }
    }
}
