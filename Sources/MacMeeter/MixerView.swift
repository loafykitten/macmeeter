import SwiftUI

struct MixerView: View {
    @State private var profiles: Profiles
    @State private var saver: ProfileSaver
    private let defaults: UserDefaults
    private let readHardware: () throws -> Hardware

    init(
        defaults: UserDefaults = .standard,
        readHardware: @escaping () throws -> Hardware = Hardware.read,
        center: NotificationCenter = .default
    ) {
        let devices = (try? readHardware()) ?? Hardware()
        _profiles = State(initialValue: Profiles.load(from: defaults, hardware: devices))
        _saver = State(initialValue: ProfileSaver(defaults: defaults, center: center))
        self.defaults = defaults
        self.readHardware = readHardware
    }

    /// Hand each edit to the saver as it happens. `onChange` runs later, so quitting could miss the last one.
    private var profilesBinding: Binding<Profiles> {
        Binding(
            get: { profiles },
            set: { newValue in
                profiles = newValue
                saver.schedule(newValue)
            }
        )
    }

    var body: some View {
        let binding = profilesBinding
        MixerPanel(profiles: binding, mix: binding.mix)
            .onAppear { profiles.save(to: defaults) }
            .onDisappear { saver.flush() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                refreshDevices()
            }
            .task {
                for await _ in Hardware.changes() {
                    refreshDevices()
                }
            }
    }

    private func refreshDevices() {
        guard let devices = try? readHardware() else { return }
        var updated = profiles
        updated.updateHardware(devices)
        guard updated != profiles else { return }
        profilesBinding.wrappedValue = updated
    }
}

private enum Appearance: String, CaseIterable {
    case system = "System", light = "Light", dark = "Dark"

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

private struct MixerPanel: View {
    @Binding var profiles: Profiles
    @Binding var mix: Mix
    @State private var editor: Editor?
    @State private var physicalOffset = 0
    @State private var virtualOffset = 0
    @State private var showingSummary = false
    @State private var animate = true
    @State private var monitor: (source: Source, bus: Bus)?
    @State private var showMicWarning = false
    @AppStorage("appearance") private var appearance = Appearance.dark

    var body: some View {
        VStack(spacing: 0) {
            if !mix.session.captureAllowed {
                warning("App audio access denied. Apps play outside the mixer.", button: "Restore access") {
                    mix.session.captureAllowed = true
                }
            }
            if let missing = mix.session.missingOutput {
                warning("\(missing.name) disconnected. Its routes are held in silence.", button: "Reconnect") {
                    mix.session.missingOutput = nil
                }
            }
            GeometryReader { proxy in
                let sizes = Columns(width: proxy.size.width, mix: mix,
                                    physicalOffset: physicalOffset, virtualOffset: virtualOffset)
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                            Section {
                                section("Applications", inputs: false, sizes: sizes)
                                section("Inputs", inputs: true, sizes: sizes)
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
                simulationMenu
            }
            ToolbarItem(placement: .primaryAction) {
                settings
            }
        }
        .preferredColorScheme(appearance.colorScheme)
        .onChange(of: profiles.selected) {
            physicalOffset = 0
            virtualOffset = 0
        }
        .sheet(item: $editor) { action in
            EditSheet(editor: action, profiles: $profiles) { bus in
                virtualOffset = mix.virtualBuses.firstIndex(of: bus) ?? 0
            }
        }
        .confirmationDialog(monitoringQuestion, isPresented: $showMicWarning, titleVisibility: .visible) {
            Button("Enable monitoring") {
                if let monitor { mix.setEnabled(true, monitor.source, monitor.bus) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Speakers can cause feedback. With hardware monitoring, you may hear yourself twice. "
                + "This preview is silent.")
        }
    }

    private var monitoringQuestion: String {
        guard let monitor else { return "Enable monitoring?" }
        return "Monitor \(mix.name(monitor.source)) through \(mix.busMix(monitor.bus).name)?"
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
            Button("Restore simulated devices", systemImage: "arrow.counterclockwise") { mix.session = Simulation() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
        } label: {
            Label("Simulated audio", systemImage: "waveform.badge.magnifyingglass")
        }
        .labelStyle(.titleAndIcon)
        .help("Try feedback protection, missing devices and permission changes")
    }

    private var settings: some View {
        Menu {
            Toggle("Animate meters", isOn: $animate)
            Picker("Appearance", selection: $appearance) {
                ForEach(Appearance.allCases, id: \.self) { Text($0.rawValue) }
            }
            Divider()
            Text("Only added apps follow the mixer.")
            Text("Other apps keep their system output.")
        } label: {
            Label("View options", systemImage: "ellipsis")
        }
        .help("View options")
    }

    private func warning(_ text: String, button: String, action: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(text)
            Spacer()
            Button(button, action: action)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 10))
        .padding(.bottom, 10)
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
                .disabled(!canAddSource)
                .help("New apps go to \(mix.busMix(mix.primary).name) only. New inputs start with all sends off.")
            }
            .padding(.leading, 19)
            .frame(width: sizes.source, alignment: .leading)
            VStack(spacing: 0) {
                OutputGroups(mix: $mix, physicalOffset: $physicalOffset, virtualOffset: $virtualOffset,
                             sizes: sizes, addVirtual: addOutput)
                BusColumns(sizes: sizes) { bus in
                    OutputView(
                        state: OutputState(bus: bus, mix: mix, animate: animate, compact: sizes.compact),
                        liveMix: liveMix
                    ) {
                        editor = bus.isVirtual ? .virtual(bus) : .output(bus)
                    }
                    .equatable()
                } empty: {
                    Button("Add virtual output", action: addOutput)
                }
            }
        }
        .frame(height: 150)
    }

    func addOutput() {
        editor = .virtual(.virtual(UUID().uuidString))
    }

    var canAddSource: Bool {
        Source.apps.contains { mix.channels[$0] == nil } || !mix.availableInputs.isEmpty
    }

    @ViewBuilder
    var sourceChoices: some View {
        Section("Apps · \(mix.busMix(mix.primary).name) only") {
            ForEach(Source.apps.filter { mix.channels[$0] == nil }) { source in
                Button(source.rawValue) { mix.add(source) }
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
        LiveMix(get: { mix }, update: { $0(&mix) })
    }

    func section(_ title: String, inputs: Bool, sizes: Columns) -> some View {
        let sources = mix.sources.filter { $0.isInput == inputs }
        return VStack(spacing: 0) {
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
                    editSource: { editor = .input(source) },
                    enableSend: { enable(source, $0) }
                )
                .equatable()
                .id(source)
            }
        }
    }

    /// Hearing an input through a physical output can feed back, so ask first.
    func enable(_ source: Source, _ bus: Bus) {
        if source.isInput, !bus.isVirtual {
            monitor = (source, bus)
            showMicWarning = true
        } else {
            mix.setEnabled(true, source, bus)
        }
    }

    var footer: some View {
        HStack(spacing: 7) {
            Image(systemName: "info.circle")
            Text("Preview only. Your Mac’s audio is unchanged.")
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
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(18)
        }
        .frame(width: 340, height: min(340, 48 + CGFloat(mix.virtualBuses.count) * 60))
    }
}

#Preview {
    MixerView().frame(width: 1040, height: 596)
}
