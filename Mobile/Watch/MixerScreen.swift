import MixerRemote
import SwiftUI

/// Raise the wrist and turn the crown. Swipe sideways for another output.
struct MixerScreen: View {
    let mix: RemoteMix
    @Environment(MixerStore.self) private var store
    /// The last output used in this profile.
    @AppStorage private var last: String
    @State private var selected: String
    @State private var isShowingMixer = false
    /// An output, then one of its sources.
    @State private var path: [String] = []

    init(mix: RemoteMix) {
        self.mix = mix
        let key = "output." + mix.profile.uuidString
        _last = AppStorage(wrappedValue: "", key)
        let last = UserDefaults.standard.string(forKey: key) ?? ""
        _selected = State(initialValue: mix.output(last)?.id ?? mix.outputs.first?.id ?? "")
    }

    var body: some View {
        NavigationStack(path: $path) {
            TabView(selection: $selected) {
                ForEach(mix.outputs) { output in
                    Dial(key: .output(output.id), meter: output.id, title: output.name,
                         color: output.color, problem: mix.isMixing ? problem(output) : "Stopped",
                         isShown: selected == output.id) {
                        MuteButton(name: output.name, isMuted: output.isMuted) {
                            store.perform(.setOutputMuted(output.id, !output.isMuted))
                        }
                        NavigationLink(value: output.id) {
                            Image(systemName: "slider.horizontal.3").foregroundStyle(output.color)
                        }
                        .accessibilityLabel("Sources in " + output.name)
                    }
                    .tag(output.id)
                }
            }
            .tabViewStyle(.page)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { isShowingMixer = true } label: {
                        Image(systemName: mix.isMixing ? "waveform" : "pause.fill")
                            .foregroundStyle(mix.isMixing ? Palette.teal : Palette.warning)
                    }
                    .accessibilityLabel(mix.isMixing ? "Mixing. Profiles." : "Stopped. Profiles.")
                }
            }
            .navigationDestination(for: String.self) { id in
                if id == path.first {
                    SourceList(mix: mix, output: id)
                } else {
                    SendScreen(source: id, output: path.first ?? "")
                }
            }
        }
        .sheet(isPresented: $isShowingMixer) { MixerSheet(mix: mix) }
        .onChange(of: selected) { last = selected }
        .onChange(of: mix.outputs.map(\.id)) { _, ids in
            if !ids.contains(selected) { selected = ids.first ?? "" }
        }
        #if DEBUG
        .onAppear {
                isShowingMixer = Launch.show == "mixer"
                if Launch.show == "sources" { path = ["personal"] }
                if Launch.show == "send" { path = ["personal", "app:music"] }
            }
        #endif
    }

    private func problem(_ output: RemoteOutput) -> String? {
        output.isConnected ? output.isMuted ? "Muted" : nil : output.status ?? "Disconnected"
    }
}

// MARK: Sources

private struct SourceList: View {
    let mix: RemoteMix
    let output: String

    var body: some View {
        if let output = mix.output(output) {
            List(mix.sources) { source in
                if output.excluded.contains(source.id) {
                    SourceRow(source: source, output: output)
                } else {
                    NavigationLink(value: source.id) {
                        SourceRow(source: source, output: output)
                    }
                }
            }
            .navigationTitle { Text(output.name).foregroundStyle(output.color) }
        }
    }
}

private struct SourceRow: View {
    let source: RemoteSource
    let output: RemoteOutput
    @Environment(MixerStore.self) private var store

    var body: some View {
        let send = source.send(to: output.id)
        let isExcluded = output.excluded.contains(source.id)
        HStack(spacing: 9) {
            SourceIcon(source: source, size: 30).opacity(send.isOn && source.isAvailable ? 1 : 0.55)
            VStack(alignment: .leading, spacing: 4) {
                Text(source.name).font(.body.weight(.medium)).lineLimit(1).minimumScaleFactor(0.75)
                if source.isMuted {
                    Text("Muted").font(.caption2).foregroundStyle(Palette.muted)
                } else if isExcluded || !send.isOn {
                    Text(isExcluded ? "Excluded" : "Off").font(.caption2).foregroundStyle(.secondary)
                } else {
                    let level = store.level(.send(source: source.id, output: output.id)).value
                    HStack(spacing: 7) {
                        ProgressView(value: Double(level), total: 100).tint(output.color)
                        Text("\(level)%").font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(output.color).fixedSize()
                    }
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

private struct SendScreen: View {
    let source: String
    let output: String
    @Environment(MixerStore.self) private var store
    @State private var isAsking = false

    var body: some View {
        if let mix = store.mix, let source = mix.source(source), let output = mix.output(output) {
            let send = source.send(to: output.id)
            Dial(
                key: .send(source: source.id, output: output.id),
                meter: source.id,
                title: source.name,
                destination: output.name,
                color: output.color,
                problem: !send.isOn ? "Off" : source.isMuted ? "Muted" : source.isAvailable ? nil : source.status,
                isShown: send.isOn
            ) {
                Button {
                    if send.isOn {
                        store.perform(.stopSend(source: source.id, output: output.id))
                    } else if mix.needsConfirmation(source: source.id, output: output.id) {
                        isAsking = true
                    } else {
                        store.perform(.startSend(source: source.id, output: output.id, device: output.device))
                    }
                } label: {
                    ActionLabel(title: send.isOn ? "Turn off" : "Send", symbol: "power",
                                color: send.isOn ? output.color : .primary)
                }
                .accessibilityLabel((send.isOn ? "Stop sending " : "Send ") + source.name + " to " + output.name)
                MuteButton(
                    name: source.name + " in every output",
                    isMuted: source.isMuted,
                    isMic: source.kind == .input,
                    scope: "Mute all"
                ) {
                    store.perform(.setSourceMuted(source.id, !source.isMuted))
                }
            }
            .confirmationDialog("Monitor \(source.name) through \(output.name)?", isPresented: $isAsking,
                                titleVisibility: .visible) {
                Button("Enable monitoring") {
                    store.perform(.startSend(source: source.id, output: output.id, device: output.device))
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Speakers can cause feedback.")
            }
            // The question was about this device, not whichever the Mac puts in its place.
            .onChange(of: output.device) { isAsking = false }
        }
    }
}

// MARK: Mixing and profiles

private struct MixerSheet: View {
    let mix: RemoteMix
    @Environment(MixerStore.self) private var store
    @Environment(WatchLink.self) private var link
    @Environment(\.dismiss) private var dismiss
    @State private var isStopping = false

    var body: some View {
        NavigationStack {
            List {
                Button {
                    if mix.isMixing { isStopping = true } else { store.perform(.setMixing(true)) }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: mix.isMixing ? "waveform" : "play.fill").font(.title3)
                            .foregroundStyle(mix.isMixing ? Palette.teal : Palette.warning).frame(width: 28)
                        VStack(alignment: .leading) {
                            Text(mix.isMixing ? "Mixing" : "Stopped").font(.headline)
                            Text(mix.isMixing ? "Tap to stop" : "Tap to start").font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Section("Profiles") {
                    ForEach(mix.profiles) { profile in
                        Button {
                            store.perform(.selectProfile(profile.id))
                            dismiss()
                        } label: {
                            HStack {
                                Text(profile.name)
                                Spacer()
                                if profile.id == mix.profile {
                                    Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Palette.teal)
                                }
                            }
                        }
                        .accessibilityAddTraits(profile.id == mix.profile ? .isSelected : [])
                    }
                }
            }
            .navigationTitle(link.macName ?? "Mixer")
            .confirmationDialog("Stop mixing?", isPresented: $isStopping, titleVisibility: .visible) {
                Button("Stop mixing", role: .destructive) { store.perform(.setMixing(false)) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Apps go back to their own volume, which may be louder.")
            }
        }
    }
}
