import MixerRemote
import SwiftUI

struct MixerView: View {
    let model: MixerModel
    /// Nil in previews and tests.
    var remote: RemoteControl?
    @State private var animate = true

    var body: some View {
        // Change profiles only through this binding. The model hands each edit to the saver and the engine as it
        // happens. `onChange` runs later, so quitting could miss the last one.
        let profiles = Binding(get: { model.profiles }, set: { model.profiles = $0 })
        MixerPanel(model: model, remote: remote, profiles: profiles, mix: profiles.mix, animate: $animate)
            // The menu bar can switch profiles while a sheet or a question is open. Starting over closes it, so the
            // answer can't land in the other profile.
            .id(model.profiles.selected)
            .environment(\.meterStore, model.meters)
            .environment(model)
            .onDisappear { model.saveNow() }
    }
}

/// An input someone is about to hear through an output.
private struct Monitor {
    let source: Source
    let bus: Bus
    /// A remote can choose other speakers or another microphone meanwhile, and nobody agreed to those.
    let place: RemotePlace
}

private struct MixerPanel: View {
    let model: MixerModel
    let remote: RemoteControl?
    @Binding var profiles: Profiles
    @Binding var mix: Mix
    @State private var editor: Editor?
    @State private var physicalOffset = 0
    @State private var virtualOffset = 0
    @State private var showingSummary = false
    @Binding var animate: Bool
    @State private var monitor: Monitor?
    @State private var showMicWarning = false
    @State private var choosingApp = false
    /// The mixer it is chosen for.
    @State private var choosingFor: RemotePlace?
    @State private var showingRemote = false
    @AppStorage("appearance") private var appearance = Appearance.dark

    var body: some View {
        VStack(spacing: 0) {
            ForEach(model.notices.prefix(2)) { NoticeBar(notice: $0) }
            GeometryReader { proxy in
                let sizes = Columns(width: proxy.size.width, mix: mix,
                                    physicalOffset: physicalOffset, virtualOffset: virtualOffset)
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                            Section {
                                if mix.sources.isEmpty {
                                    emptyState
                                } else {
                                    section("Applications", inputs: false, sizes: sizes)
                                    section("Inputs", inputs: true, sizes: sizes)
                                }
                            } header: {
                                header(sizes)
                                    .background(Palette.surface)
                                    .overlay(alignment: .bottom) { Divider() }
                            }
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .onChange(of: mix.sources) { before, after in
                        if let added = after.first(where: { !before.contains($0) }) {
                            reader.scrollTo(added, anchor: .bottom)
                        }
                    }
                }
                .background(Palette.surface)
                .clipShape(RoundedRectangle(cornerRadius: 15))
                .overlay(RoundedRectangle(cornerRadius: 15).stroke(Palette.rule, lineWidth: 1))
            }
            footer
        }
        .padding(.horizontal, 18)
        .padding(.top, 13)
        .frame(minWidth: 880, idealWidth: 1040, minHeight: 588, idealHeight: 594)
        .background(Palette.base.ignoresSafeArea())
        .toolbar(removing: .title)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                HStack(spacing: 8) {
                    Image(systemName: "waveform")
                        .font(.system(size: 20, weight: .bold)).foregroundStyle(Palette.teal)
                    Text("MacMeeter").font(.system(size: 17, weight: .semibold))
                }
                .padding(.leading, 6)
                .padding(.trailing, 11)
            }
            .sharedBackgroundVisibility(.hidden)
            ToolbarItem(placement: .navigation) {
                ProfileMenu(profiles: $profiles, editor: $editor)
            }
            ToolbarSpacer(.flexible, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) {
                if model.isDemo { simulationMenu } else { mixingButton }
            }
            ToolbarItem(placement: .primaryAction) {
                settings
            }
        }
        .preferredColorScheme(appearance.colorScheme)
        .sheet(item: $editor) { action in
            EditSheet(editor: action, profiles: $profiles) { bus in
                virtualOffset = mix.virtualBuses.firstIndex(of: bus) ?? 0
            }
        }
        .sheet(isPresented: $showingRemote) {
            if let remote { RemoteSheet(remote: remote) }
        }
        .confirmationDialog(monitoringQuestion, isPresented: $showMicWarning, titleVisibility: .visible) {
            Button("Enable monitoring") {
                if let monitor, model.place == monitor.place {
                    mix.setEnabled(true, monitor.source, monitor.bus)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Speakers can cause feedback. With hardware monitoring, you may hear yourself twice.")
        }
        .fileImporter(isPresented: $choosingApp, allowedContentTypes: [.application]) { result in
            if case let .success(url) = result { add(to: choosingFor) { model.addApp(at: url) } }
        }
        .fileDialogDefaultDirectory(URL(filePath: "/Applications"))
    }

    private var monitoringQuestion: String {
        guard let monitor else { return "Enable monitoring?" }
        return "Monitor \(mix.name(monitor.source)) through \(mix.busMix(monitor.bus).name)?"
    }

    private var mixingButton: some View {
        Button { model.setMixing(!model.isMixing) } label: {
            Label(model.isMixing ? "Mixing" : "Stopped", systemImage: model.isMixing ? "waveform" : "play.fill")
        }
        .labelStyle(.titleAndIcon)
        .help(model.isMixing ? "Stop mixing. Added apps go back to their own volume and output." : "Start mixing")
        .accessibilityLabel(model.isMixing ? "Stop mixing" : "Start mixing")
    }

    private var simulationMenu: some View {
        let primary = mix.busMix(mix.primary)
        return Menu {
            Toggle("App audio permission", isOn: $mix.session.captureAllowed)
            Toggle("\(primary.name) connected", isOn: Binding(
                get: { mix.session.missingOutput?.id != primary.device?.id },
                set: { mix.session.missingOutput = $0 ? nil : primary.device }
            ))
            .disabled(primary.device == nil)
            Divider()
            Button("Restore simulated devices", systemImage: "arrow.counterclockwise") { mix.session = Session() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
        } label: {
            Label("Simulated audio", systemImage: "waveform.badge.magnifyingglass")
        }
        .labelStyle(.titleAndIcon)
        .help("Try feedback protection, missing devices and permission changes")
    }

    private var settings: some View {
        Menu {
            Toggle(model.isDemo ? "Animate meters" : "Show levels", isOn: $animate)
            Picker("Appearance", selection: $appearance) {
                ForEach(Appearance.allCases, id: \.self) { Text($0.rawValue) }
            }
            if !model.isDemo {
                Picker("Latency", selection: Binding(get: { model.latency }, set: { model.setLatency($0) })) {
                    ForEach(Latency.allCases, id: \.self) { Text($0.name) }
                }
                if let report = model.report, report.driver != .missing {
                    Divider()
                    Button("Remove virtual audio driver…") { DriverInstaller.remove() }
                }
            }
            if remote != nil {
                Divider()
                Button("Remote control…", systemImage: "iphone") { showingRemote = true }
            }
            Divider()
            if mix.hasDesktop {
                Text("Every app follows the mixer.")
            } else {
                Text("Only added apps follow the mixer.")
                Text("Other apps keep their system output.")
            }
        } label: {
            Label("View options", systemImage: "ellipsis")
        }
        .help("View options")
    }
}

private extension MixerPanel {
    func header(_ sizes: Columns) -> some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Sources").font(.system(size: 21, weight: .semibold))
                Menu {
                    sourceChoices
                } label: {
                    Label("Add source", systemImage: "plus")
                }
                .fixedSize()
                .controlSize(.regular)
                .help(firstOutput.map { "New apps go to \($0) only. New inputs start with all sends off." }
                    ?? "New sources start with all sends off.")
            }
            .padding(.leading, 19)
            .frame(width: sizes.source, alignment: .leading)
            VStack(spacing: 0) {
                OutputGroups(mix: $mix, physicalOffset: $physicalOffset, virtualOffset: $virtualOffset,
                             sizes: sizes, canAddVirtual: profiles.canAddVirtual, addVirtual: addOutput)
                BusColumns(sizes: sizes) { bus in
                    OutputView(
                        state: OutputState(bus: bus, mix: mix, animate: animate, compact: sizes.compact,
                                           isLastUse: profiles.isLastUse(of: bus), simulated: model.isDemo),
                        liveMix: liveMix
                    ) {
                        editor = bus.isVirtual ? .virtual(bus) : .output(bus)
                    }
                    .equatable()
                } empty: {
                    Button("Add virtual output", action: addOutput).disabled(!profiles.canAddVirtual)
                }
            }
        }
        .frame(height: 150)
    }

    var emptyState: some View {
        VStack(spacing: 12) {
            Text("Add an app or input").font(.system(size: 17, weight: .semibold))
            Text("Give each one its own volume in every output. Everything you don’t add plays as usual.")
                .foregroundStyle(Palette.subdued).multilineTextAlignment(.center)
            Menu("Add source") { sourceChoices }.fixedSize()
        }
        .frame(maxWidth: 380).padding(.vertical, 90)
        .frame(maxWidth: .infinity)
    }

    func addOutput() {
        editor = .virtual(.virtual(UUID().uuidString))
    }

    /// Where new apps start. Nil without a device, because then they start off.
    var firstOutput: String? {
        let output = mix.busMix(mix.primary)
        return output.device == nil ? nil : output.name
    }

    /// New apps start on the first output. While someone is choosing one, a remote can put other speakers there.
    func add(to place: RemotePlace?, _ add: () -> Void) {
        if model.place == place { add() }
    }

    @ViewBuilder
    var sourceChoices: some View {
        let place = model.place
        if !mix.hasDesktop {
            Button { add(to: place) { mix.addDesktop() } } label: {
                Text("Desktop audio")
                Text("Every app you don’t add by itself")
            }
            Divider()
        }
        Section(firstOutput.map { "Apps · \($0) only" } ?? "Apps") {
            ForEach(model.addableApps) { app in
                Button(app.name) { add(to: place) { mix.add(app) } }
            }
            if !model.isDemo {
                Button("Choose another app…") {
                    choosingFor = place
                    choosingApp = true
                }
            }
        }
        Section("Inputs") {
            ForEach(mix.availableInputs) { device in
                Button(device.name) { mix.addInput(device) }
            }
            if mix.availableInputs.isEmpty { Text("No other inputs available") }
        }
    }

    var liveMix: LiveMix {
        LiveMix { $0(&mix) }
    }

    @ViewBuilder
    func section(_ title: String, inputs: Bool, sizes: Columns) -> some View {
        let sources = mix.sources.filter { $0.isInput == inputs }
        HStack(spacing: 8) {
            Text(title.uppercased()).font(.system(size: 11, weight: .semibold)).tracking(1.1)
            Text("\(sources.count)")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
            Spacer()
        }
        .foregroundStyle(Palette.subdued)
        .padding(.horizontal, 19).frame(height: 31)
        .background(Palette.section)
        ForEach(sources) { source in
            MixerRow(
                source: source, mix: mix, sizes: sizes,
                animate: animate, showDivider: source != sources.last, liveMix: liveMix,
                editSource: {
                    // Offer the channels it has now. Nobody hears about a change to one that isn't open.
                    model.refreshDevices()
                    editor = .input(source)
                },
                enableSend: { enable(source, $0) }
            )
            .equatable()
            .id(source)
        }
    }

    /// Hearing an input through a physical output can feed back, so ask first.
    func enable(_ source: Source, _ bus: Bus) {
        if source.isInput, !bus.isVirtual {
            monitor = Monitor(source: source, bus: bus, place: model.place)
            showMicWarning = true
        } else {
            mix.setEnabled(true, source, bus)
        }
    }

    var footer: some View {
        HStack(spacing: 7) {
            Image(systemName: "info.circle")
            Text(model.footnote)
            Spacer(minLength: 18)
            if let first = mix.virtualBuses.first {
                Button { showingSummary.toggle() } label: { summaryLabel(first) }
                    .buttonStyle(.plain).help("Review all virtual mixes")
                    .popover(isPresented: $showingSummary, arrowEdge: .top) { virtualSummaries }
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(Palette.subdued)
        .padding(.horizontal, 5)
        .frame(height: 42)
    }

    func summaryLabel(_ first: Bus) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "waveform").foregroundStyle(first.color)
            if mix.virtualBuses.count == 1 {
                Text(mix.busMix(first).name).fontWeight(.medium)
                Image(systemName: "arrow.left").font(.caption)
                Text(mix.summary(first)).foregroundStyle(Color.primary)
            } else {
                Text("Review \(mix.virtualBuses.count) virtual outputs").fontWeight(.medium)
            }
            Image(systemName: "chevron.up").font(.caption)
        }
        .lineLimit(1)
    }

    var virtualSummaries: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(mix.virtualBuses) { bus in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(mix.busMix(bus).name)
                            .font(.headline).foregroundStyle(bus.color)
                        Text(mix.summary(bus))
                    }
                }
                Text("Muting here changes only these mixes. An app that uses a microphone directly still hears it.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(18)
        }
        .frame(width: 340, height: min(340, 104 + CGFloat(mix.virtualBuses.count) * 60))
    }
}

#Preview {
    MixerView(model: MixerModel(
        store: ProfileStore(defaults: UserDefaults(suiteName: "MacMeeter.demo") ?? .standard),
        demo: true
    ))
    .frame(width: 1040, height: 596)
}
