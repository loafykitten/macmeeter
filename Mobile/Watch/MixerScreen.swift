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

/// A level under the crown, lit segment by segment like the Mac's meters.
struct Dial<Actions: View>: View {
    let key: RemoteLevel
    /// Whose sound the meter shows.
    let meter: String
    let title: String
    /// Where it goes, for a send.
    var destination: String?
    let color: Color
    /// Why nothing is heard, if nothing is.
    let problem: String?
    /// Whether the crown belongs to this one.
    let isShown: Bool
    @ViewBuilder let actions: Actions
    @Environment(MixerStore.self) private var store
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @State private var crown = 0.0
    @State private var isTurning = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let level = store.level(key).value
        VStack(spacing: 4) {
            ZStack {
                Segments(level: level, color: problem == nil ? color : Palette.subdued)
                VStack(spacing: -2) {
                    Text("\(level)%")
                        .font(.system(size: 34, weight: .bold, design: .rounded).monospacedDigit())
                        .contentTransition(.numericText(value: Double(level)))
                    if let destination {
                        Text("in " + destination).font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8).frame(maxWidth: 88)
                    }
                }
            }
            // In the dial's open end.
            .overlay(alignment: .bottom) {
                if let problem {
                    Text(problem).font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(problem == "Muted" ? Palette.muted : Palette.warning).lineLimit(1)
                        .minimumScaleFactor(0.7)
                } else {
                    LiveMeter(id: meter, color: color).frame(width: 58, height: 5).padding(.bottom, 6)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title + (destination.map { " in " + $0 } ?? ""))
            .accessibilityValue("\(level) percent" + (problem.map { ", " + $0 } ?? ""))
            .accessibilityAdjustableAction { direction in
                let next = level + (direction == .increment ? 5 : -5)
                store.perform(.setLevel(key, min(100, max(0, next))))
            }
            HStack(spacing: 8) { actions }
                .buttonStyle(ActionStyle())
                .padding(.horizontal, 6)
        }
        // Down to the dots that say which page this is.
        .padding(.bottom, 14)
        .ignoresSafeArea(edges: .bottom)
        .navigationTitle { Text(title).foregroundStyle(color) }
        .background {
            RadialGradient(colors: [color.opacity(problem == nil ? 0.26 : 0.08), .clear], center: .center,
                           startRadius: 0, endRadius: 110)
                .opacity(isLuminanceReduced ? 0 : 1).ignoresSafeArea()
        }
        .focusable(isShown)
        .focused($isFocused)
        .digitalCrownRotation(detent: $crown, from: 0, through: 100, by: 1, sensitivity: .medium,
                              isContinuous: false, isHapticFeedbackEnabled: true) { _ in
            isTurning = true
        } onIdle: {
            isTurning = false
            crown = Double(store.level(key).value)
        }
        .onChange(of: crown) {
            // Catching up with the Mac ends at the same level, so that sends nothing back.
            let next = Int(crown.rounded())
            if next != store.level(key).value { store.perform(.setLevel(key, next)) }
        }
        .onChange(of: level) { if !isTurning { crown = Double(level) } }
        .onAppear {
            crown = Double(level)
            isFocused = isShown
        }
        .onChange(of: isShown) { isFocused = isShown }
    }
}

/// Lit clockwise from the lower left up to the level, open at the bottom.
private struct Segments: View {
    let level: Int
    let color: Color

    var body: some View {
        Canvas { context, size in
            let count = 33
            let length: CGFloat = 12
            let radius = min(size.width / 2, size.height / 1.6) - 2
            let center = CGPoint(x: size.width / 2, y: radius + 2)
            for index in 0 ..< count {
                let part = Double(index) / Double(count - 1)
                let angle = Angle.degrees(147 + part * 246).radians
                var line = Path()
                line.move(to: CGPoint(x: center.x + cos(angle) * (radius - length),
                                      y: center.y + sin(angle) * (radius - length)))
                line.addLine(to: CGPoint(x: center.x + cos(angle) * radius, y: center.y + sin(angle) * radius))
                let isLit = level > 0 && part * 100 <= Double(level)
                context.stroke(line, with: .color(isLit ? color : Color.white.opacity(0.16)),
                               style: StrokeStyle(lineWidth: 4, lineCap: .round))
            }
        }
        .accessibilityHidden(true)
    }
}

/// Only this redraws when levels arrive.
private struct LiveMeter: View {
    let id: String
    let color: Color
    @Environment(WatchLink.self) private var link
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced

    var body: some View {
        MeterLine(level: isLuminanceReduced ? 0 : link.meters[id] ?? 0, color: color)
    }
}

/// The Mac's meter.
private struct MeterLine: View {
    let level: Double
    let color: Color

    var body: some View {
        GeometryReader { proxy in
            let style = StrokeStyle(lineWidth: proxy.size.height, dash: [3, 1])
            Line().stroke(Palette.track.opacity(0.64), style: style)
            Line().trim(from: 0, to: level).stroke(color, style: style)
                .animation(.linear(duration: 0.16), value: level)
        }
        .accessibilityHidden(true)
    }

    private nonisolated struct Line: Shape {
        func path(in rect: CGRect) -> Path {
            Path {
                $0.move(to: CGPoint(x: rect.minX, y: rect.midY))
                $0.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            }
        }
    }
}

struct MuteButton: View {
    let name: String
    let isMuted: Bool
    var isMic = false
    /// Said beside the symbol when it mutes more than this screen shows.
    var scope: String?
    let toggle: () -> Void

    var body: some View {
        let symbol = isMic ? "mic" : "speaker"
        Button(action: toggle) {
            ActionLabel(title: scope.map { isMuted ? "Unmute" : $0 },
                        symbol: isMuted ? symbol + ".slash.fill" : isMic ? "mic.fill" : "speaker.fill",
                        color: isMuted ? Palette.muted : .primary)
        }
        .accessibilityLabel((isMuted ? "Unmute " : "Mute ") + name)
        .sensoryFeedback(.impact, trigger: isMuted)
    }
}

private struct ActionLabel: View {
    var title: String?
    let symbol: String
    let color: Color

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: title == nil ? 19 : 13, weight: .semibold))
            if let title { Text(title).font(.system(size: 12, weight: .semibold)).lineLimit(1).fixedSize() }
        }
        .foregroundStyle(color)
    }
}

struct ActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 19, weight: .semibold))
            .frame(maxWidth: .infinity, minHeight: 36)
            .background(Color.white.opacity(configuration.isPressed ? 0.26 : 0.14), in: Capsule())
            .contentShape(Capsule())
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
                    if !send.isOn, mix.needsConfirmation(source: source.id, output: output.id) {
                        isAsking = true
                    } else {
                        store.perform(.setSend(source: source.id, output: output.id, isOn: !send.isOn))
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
                    store.perform(.setSend(source: source.id, output: output.id, isOn: true))
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Speakers can cause feedback.")
            }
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
            .navigationTitle(macName)
            .confirmationDialog("Stop mixing?", isPresented: $isStopping, titleVisibility: .visible) {
                Button("Stop mixing", role: .destructive) { store.perform(.setMixing(false)) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Apps go back to their own volume, which may be louder.")
            }
        }
    }

    private var macName: String {
        if case let .connected(mac) = link.state { mac } else { "Mixer" }
    }
}
