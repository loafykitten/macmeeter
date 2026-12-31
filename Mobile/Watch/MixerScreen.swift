import MixerRemote
import SwiftUI

/// What opens over the outputs. Each says all it needs, because a screen is made before `path` has changed.
enum Route: Hashable {
    case sources(output: String)
    case send(source: String, output: String)
}

/// Raise the wrist and turn the crown. Swipe sideways for another output.
struct MixerScreen: View {
    let mix: RemoteMix
    @Environment(\.perform) private var perform
    /// The last output used in this profile.
    @AppStorage private var last: String
    @State private var selected: String
    @State private var isShowingMixer = false
    @State private var path: [Route] = []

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
                        MuteButton(id: output.id, name: output.name, isMuted: output.isMuted) {
                            perform(.setOutputMuted(output.id, !output.isMuted))
                        }
                        NavigationLink(value: Route.sources(output: output.id)) {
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
            .navigationDestination(for: Route.self) { route in
                switch route {
                case let .sources(output): SourceList(mix: mix, output: output)
                case let .send(source, output): SendScreen(source: source, output: output)
                }
            }
        }
        .sheet(isPresented: $isShowingMixer) { MixerSheet(mix: mix).environment(\.perform, perform) }
        .onChange(of: selected) { last = selected }
        .onChange(of: mix.outputs.map(\.id)) { _, ids in
            if !ids.contains(selected) { selected = ids.first ?? "" }
        }
        .onAppear {
            isShowingMixer = Launch.show == "mixer"
            if Launch.show == "sources" { path = [.sources(output: "personal")] }
            if Launch.show == "send" {
                path = [.sources(output: "personal"), .send(source: "app:music", output: "personal")]
            }
        }
    }

    private func problem(_ output: RemoteOutput) -> String? {
        output.isConnected ? output.isMuted ? "Muted" : nil : output.status ?? "Disconnected"
    }
}

// MARK: Mixing and profiles

private struct MixerSheet: View {
    let mix: RemoteMix
    @Environment(\.perform) private var perform
    @Environment(WatchConversation.self) private var link
    @Environment(\.dismiss) private var dismiss
    @State private var isStopping = false

    var body: some View {
        NavigationStack {
            List {
                Button {
                    if mix.isMixing { isStopping = true } else { perform(.setMixing(true)) }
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
                            perform(.selectProfile(profile.id))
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
                Button("Stop mixing", role: .destructive) { perform(.setMixing(false)) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Apps go back to their own volume, which may be louder.")
            }
        }
    }
}
