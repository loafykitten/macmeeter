import MixerRemote
import SwiftUI

/// Everything that opens over the mixer.
enum MixerSheet: Identifiable, Hashable {
    /// One source in every output.
    case source(String)
    case notices
    case addSource, addOutput
    case newProfile, duplicateProfile, renameProfile
    case editInput(String)
    case editOutput(String)
    /// Nil for a new one.
    case editMicrophone(String?)
    /// What each virtual microphone carries.
    case summaries

    var id: Self {
        self
    }
}

extension EnvironmentValues {
    @Entry var showSheet: (MixerSheet) -> Void = { _ in }
}

struct MixerScreen: View {
    let session: AppModel.Session
    @Environment(AppModel.self) private var model
    @Environment(MixerStore.self) private var store
    @State private var sheet: MixerSheet?
    /// Set once a lost connection has lasted.
    @State private var isLost = false
    @AppStorage("keepsScreenOn") private var keepsScreenOn = UIDevice.current.userInterfaceIdiom == .pad

    private var isConnected: Bool {
        session.client.map { $0.state == .connected } ?? true
    }

    var body: some View {
        NavigationStack {
            Group {
                if let mix = store.mix, !isLost {
                    mixer(mix)
                        .disabled(!isConnected)
                        // Another profile is another mixer. Nothing being dragged or asked may carry over.
                        .id(mix.profile)
                } else {
                    LostScreen(session: session, isLost: isLost)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.base.ignoresSafeArea())
            .toolbar { toolbar }
            .navigationBarTitleDisplayMode(.inline)
        }
        .environment(\.showSheet) { sheet = $0 }
        .sheet(item: $sheet) { SheetView(sheet: $0).environment(store).environment(\.meters, session.meters) }
        .onChange(of: store.mix?.profile) { sheet = nil }
        .alert(
            "Not changed",
            isPresented: Binding(get: { store.refusal != nil }, set: { if !$0 { store.refusal = nil } })
        ) {
            Button("OK") {}
        } message: {
            Text(store.refusal ?? "")
        }
        .task(id: isConnected) {
            guard !isConnected else {
                isLost = false
                return
            }
            sheet = nil
            session.meters.clear()
            // Most drops are shorter than this.
            try? await Task.sleep(for: .seconds(store.mix == nil ? 5 : 2))
            if !Task.isCancelled { isLost = true }
        }
        .onChange(of: keepsScreenOn && isConnected, initial: true) { _, keep in
            UIApplication.shared.isIdleTimerDisabled = keep
        }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        #if DEBUG
            .onAppear {
                sheet = switch Launch.show {
                case "source": .source(store.mix?.sources.first?.id ?? "")
                case "addSource": .addSource
                case "microphone": .editMicrophone("mic")
                case "notices": .notices
                default: nil
                }
            }
        #endif
    }

    private func mixer(_ mix: RemoteMix) -> some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                if !isConnected {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Reconnecting…").font(.subheadline.weight(.medium))
                    }
                    .foregroundStyle(Palette.subdued).padding(.bottom, 10)
                } else if !mix.isMixing {
                    StoppedBar()
                } else if let notice = mix.notices.first {
                    NoticeBar(notice: notice, others: mix.notices.count - 1)
                }
                if mix.sources.isEmpty {
                    EmptyMixer(mix: mix)
                } else if proxy.size.width >= 700 {
                    GridView(mix: mix, width: proxy.size.width - 32)
                        .opacity(isConnected && mix.isMixing ? 1 : 0.5)
                } else {
                    OutputPager(mix: mix, isDimmed: !isConnected || !mix.isMixing)
                }
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if let mix = store.mix, !isLost {
            ToolbarItem(placement: .topBarLeading) { ProfileMenu(mix: mix, show: { sheet = $0 }).disabled(!isConnected)
            }
            ToolbarItem(placement: .topBarTrailing) { MixingButton(isMixing: mix.isMixing).disabled(!isConnected) }
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
        }
        ToolbarItem(placement: .topBarTrailing) {
            MoreMenu(session: session, isConnected: isConnected, keepsScreenOn: $keepsScreenOn, show: { sheet = $0 })
        }
    }
}

// MARK: Top bar

/// Bars drop the title of a plain label, and these need theirs.
private struct BarLabel: View {
    let title: String
    let symbol: String
    var isMenu = false

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol)
            Text(title).fontWeight(.medium).lineLimit(1).frame(maxWidth: 150)
                .fixedSize(horizontal: true, vertical: false)
            if isMenu { Image(systemName: "chevron.down").font(.caption2.bold()).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, 4)
    }
}

private struct ProfileMenu: View {
    let mix: RemoteMix
    let show: (MixerSheet) -> Void
    @Environment(MixerStore.self) private var store
    @State private var isDeleting = false

    private var name: String {
        mix.profiles.first { $0.id == mix.profile }?.name ?? ""
    }

    var body: some View {
        Menu {
            Picker("Profiles", selection: Binding(get: { mix.profile }, set: { store.perform(.selectProfile($0)) })) {
                ForEach(mix.profiles) { Text($0.name).tag($0.id) }
            }
            .pickerStyle(.inline)
            Divider()
            Button("New profile…", systemImage: "plus") { show(.newProfile) }
            Button("Duplicate profile…", systemImage: "square.on.square") { show(.duplicateProfile) }
            Button("Rename profile…", systemImage: "pencil") { show(.renameProfile) }
            Button("Delete profile…", systemImage: "trash", role: .destructive) { isDeleting = true }
                .disabled(mix.profiles.count < 2)
        } label: {
            BarLabel(title: name, symbol: "rectangle.stack", isMenu: true)
        }
        .tint(.primary)
        .accessibilityLabel("Profile, " + name)
        .confirmationDialog("Delete “\(name)” and its saved mix?", isPresented: $isDeleting,
                            titleVisibility: .visible) {
            Button("Delete profile", role: .destructive) { store.perform(.deleteProfile(mix.profile)) }
            Button("Cancel", role: .cancel) {}
        }
    }
}

private struct MixingButton: View {
    let isMixing: Bool
    @Environment(MixerStore.self) private var store
    @State private var isStopping = false

    var body: some View {
        Button {
            if isMixing { isStopping = true } else { store.perform(.setMixing(true)) }
        } label: {
            BarLabel(title: isMixing ? "Mixing" : "Stopped", symbol: isMixing ? "waveform" : "play.fill")
        }
        .tint(isMixing ? Palette.teal : .orange)
        .accessibilityLabel(isMixing ? "Stop mixing" : "Start mixing")
        // On the Mac someone hears the difference at once. Here they may be in another room.
        .confirmationDialog("Stop mixing?", isPresented: $isStopping, titleVisibility: .visible) {
            Button("Stop mixing", role: .destructive) { store.perform(.setMixing(false)) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your added apps go back to their own volume and output right away, which may be louder.")
        }
    }
}

private struct MoreMenu: View {
    let session: AppModel.Session
    let isConnected: Bool
    @Binding var keepsScreenOn: Bool
    let show: (MixerSheet) -> Void
    @Environment(AppModel.self) private var model
    @AppStorage("appearance") private var appearance = Appearance.dark

    var body: some View {
        Menu("More", systemImage: "ellipsis") {
            Section {
                Button("Add source…", systemImage: "plus") { show(.addSource) }
                Button("Add output…", systemImage: "hifispeaker") { show(.addOutput) }
            }
            .disabled(!isConnected)
            Section {
                Toggle("Keep the screen on", isOn: $keepsScreenOn)
                Picker("Appearance", selection: $appearance) {
                    ForEach(Appearance.allCases, id: \.self) { Text($0.rawValue) }
                }
                .pickerStyle(.menu)
            }
            if let client = session.client {
                Section(client.macName) {
                    Button("Choose another Mac…", systemImage: "desktopcomputer") { model.isChoosing = true }
                }
            } else {
                Section("This is a demo") {
                    Button("Connect to a Mac…", systemImage: "desktopcomputer") {
                        model.leaveDemo()
                    }
                }
            }
        }
        .tint(.primary)
    }
}

// MARK: Banners

private struct StoppedBar: View {
    @Environment(MixerStore.self) private var store

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Stopped").font(.headline)
                Text("Added apps play at their own volume.").font(.footnote).foregroundStyle(Palette.subdued)
            }
            Spacer(minLength: 0)
            Button("Start mixing") { store.perform(.setMixing(true)) }
                .buttonStyle(.borderedProminent).fontWeight(.semibold)
        }
        .padding(14)
        .background(Color.orange.opacity(0.13), in: RoundedRectangle(cornerRadius: 18))
        .padding(.horizontal, 14).padding(.bottom, 10)
    }
}

/// The most important notice, and how many more there are.
private struct NoticeBar: View {
    let notice: RemoteNotice
    let others: Int
    @Environment(\.showSheet) private var showSheet

    var body: some View {
        HStack(spacing: 10) {
            NoticeText(notice: notice)
            Spacer(minLength: 0)
            NoticeActions(notice: notice)
            if others > 0 {
                Button("+\(others)") { showSheet(.notices) }
                    .buttonStyle(.bordered).tint(.primary)
                    .accessibilityLabel(others == 1 ? "1 more notice" : "\(others) more notices")
            }
        }
        .font(.footnote)
        .padding(.leading, 14).padding(.trailing, 8).padding(.vertical, 8)
        .background(notice.color.opacity(0.13), in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 14).padding(.bottom, 10)
    }
}

extension RemoteNotice {
    var color: Color {
        isWarning ? .orange : Palette.teal
    }
}

struct NoticeText: View {
    let notice: RemoteNotice

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: notice.isWarning ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .foregroundStyle(notice.color)
            Text(notice.text).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

struct NoticeActions: View {
    let notice: RemoteNotice
    @Environment(MixerStore.self) private var store

    var body: some View {
        ForEach(notice.actions, id: \.self) { action in
            Button(action) { store.perform(.answer(notice: notice.id, action: action)) }
                .buttonStyle(.bordered).tint(notice.color).fontWeight(.semibold)
        }
    }
}

// MARK: Nothing to show

private struct EmptyMixer: View {
    let mix: RemoteMix
    @Environment(\.showSheet) private var showSheet

    var body: some View {
        VStack(spacing: 20) {
            Message(title: "Add an app or input",
                    text: "Give each one its own volume in every output. Everything you don’t add plays as usual.")
            Button("Add source") { showSheet(.addSource) }.buttonStyle(.glassProminent).controlSize(.large)
        }
        .frame(maxWidth: 380).padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// While there is no Mac to show a mixer for.
private struct LostScreen: View {
    let session: AppModel.Session
    let isLost: Bool
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(spacing: 32) {
                Artwork(isWorking: !isLost)
                if let client = session.client { explanation(client) }
                if isLost || session.client?.state != .connecting {
                    Button("Choose another Mac") { model.isChoosing = true }.buttonStyle(.glass).controlSize(.large)
                }
            }
            .padding(24).padding(.top, 72)
            .frame(maxWidth: 480).frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    @ViewBuilder
    private func explanation(_ client: RemoteClient) -> some View {
        switch client.state {
        case .notAllowed: LocalNetworkHelp()
        case .forgotten:
            Message(title: "Pair again", text: "\(client.macName) no longer lets this device in.")
        case .incompatible(macIsOlder: true):
            Message(title: "Update your Mac", text: "MacMeeter on \(client.macName) is too old for this device.")
        case .incompatible:
            Message(title: "Update this device", text: "MacMeeter on \(client.macName) is newer than this one.")
        case .connected, .connecting, .stopped:
            if isLost {
                VStack(spacing: 20) {
                    Message(
                        title: "Can’t reach your Mac",
                        text: "\(client.macName) isn’t answering. Check that it’s awake, on this network, and that MacMeeter is open. Its mix plays on without this device."
                    )
                    Button("Try again") { client.tryAgain() }.buttonStyle(.glassProminent).controlSize(.large)
                }
            } else {
                Message(title: "Connecting to \(client.macName)…", text: "")
            }
        }
    }
}
