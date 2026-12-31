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

/// A sheet, and the mixer it was opened on.
private struct OpenSheet: Identifiable {
    let sheet: MixerSheet
    let place: RemotePlace

    var id: MixerSheet {
        sheet
    }
}

/// Opens a sheet over the mixer. Not a closure, for the same reason as `Perform`.
struct ShowSheet: Equatable {
    fileprivate var store: MixerStore?
    fileprivate var opened = Binding<OpenSheet?>.constant(nil)

    func callAsFunction(_ sheet: MixerSheet) {
        opened.wrappedValue = store?.mix.map { OpenSheet(sheet: sheet, place: $0.place) }
    }

    /// Each window has its own, so the store says enough.
    static func == (one: Self, other: Self) -> Bool {
        one.store === other.store
    }
}

extension EnvironmentValues {
    @Entry var showSheet = ShowSheet()
}

struct MixerScreen: View {
    let session: AppModel.Session
    @Environment(AppModel.self) private var model
    @Environment(MixerStore.self) private var store
    @State private var opened: OpenSheet?
    /// Tells this window from the app's others.
    @State private var window = UUID()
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
                    mixer(mix).disabled(!isConnected).acting(on: mix, in: store)
                } else {
                    LostScreen(session: session, isLost: isLost)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.base.ignoresSafeArea())
            .toolbar { toolbar }
            .navigationBarTitleDisplayMode(.inline)
        }
        .environment(\.showSheet, show)
        .sheet(item: $opened) { opened in
            SheetView(sheet: opened.sheet)
                .environment(store).environment(\.meters, session.meters)
                .acting(in: opened.place, of: store)
        }
        .onChange(of: store.mix?.place) { opened = nil }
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
            opened = nil
            session.meters.clear()
            // Most drops are shorter than this.
            try? await Task.sleep(for: .seconds(store.mix == nil ? 5 : 2))
            if !Task.isCancelled { isLost = true }
        }
        .onChange(of: keepsScreenOn && isConnected, initial: true) { _, keep in
            model.keepAwake(keep, for: window)
        }
        .onDisappear { model.keepAwake(false, for: window) }
        .onAppear {
            switch Launch.show {
            case "source": show(.source(store.mix?.sources.first?.id ?? ""))
            case "addSource": show(.addSource)
            case "microphone": show(.editMicrophone("mic"))
            case "notices": show(.notices)
            default: break
            }
        }
    }

    private var show: ShowSheet {
        ShowSheet(store: store, opened: $opened)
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
                if proxy.size.width >= 700 {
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
            ToolbarItem(placement: .topBarLeading) {
                ProfileMenu(mix: mix, show: show).disabled(!isConnected).acting(on: mix, in: store)
            }
            ToolbarItem(placement: .topBarTrailing) {
                MixingButton(isMixing: mix.isMixing).disabled(!isConnected).acting(on: mix, in: store)
            }
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
        }
        ToolbarItem(placement: .topBarTrailing) {
            MoreMenu(session: session, isConnected: isConnected, keepsScreenOn: $keepsScreenOn, show: show)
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
    let show: ShowSheet
    @Environment(\.perform) private var perform
    @State private var isDeleting = false

    private var name: String {
        mix.profiles.first { $0.id == mix.profile }?.name ?? ""
    }

    var body: some View {
        Menu {
            Picker("Profiles", selection: Binding(get: { mix.profile }, set: { perform(.selectProfile($0)) })) {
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
            Button("Delete profile", role: .destructive) { perform(.deleteProfile(mix.profile)) }
            Button("Cancel", role: .cancel) {}
        }
    }
}

private struct MixingButton: View {
    let isMixing: Bool
    @Environment(\.perform) private var perform
    @State private var isStopping = false

    var body: some View {
        Button {
            if isMixing { isStopping = true } else { perform(.setMixing(true)) }
        } label: {
            BarLabel(title: isMixing ? "Mixing" : "Stopped", symbol: isMixing ? "waveform" : "play.fill")
        }
        .tint(isMixing ? Palette.teal : Palette.warning)
        .accessibilityLabel(isMixing ? "Stop mixing" : "Start mixing")
        // On the Mac someone hears the difference at once. Here they may be in another room.
        .confirmationDialog("Stop mixing?", isPresented: $isStopping, titleVisibility: .visible) {
            Button("Stop mixing", role: .destructive) { perform(.setMixing(false)) }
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
    let show: ShowSheet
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

// MARK: Nothing to show

/// In place of the sources. The outputs are still there, and new apps go to the first of them.
struct EmptyMixer: View {
    @Environment(\.showSheet) private var showSheet

    var body: some View {
        VStack(spacing: 20) {
            Message(title: "Add an app or input",
                    text: "Give each one its own volume in every output. Everything you don’t add plays as usual.")
            PrimaryButton("Add source") { showSheet(.addSource) }.controlSize(.large)
        }
        .frame(maxWidth: 380).padding(.horizontal, 24).padding(.vertical, 56)
        .frame(maxWidth: .infinity)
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
                        text: """
                        \(client
                            .macName) isn’t answering. Check that it’s awake, on this network, and that MacMeeter is \
                        open. Its mix plays on without this device.
                        """
                    )
                    PrimaryButton("Try again") { client.tryAgain() }.controlSize(.large)
                }
            } else {
                Message(title: "Connecting to \(client.macName)…", text: "")
            }
        }
    }
}
