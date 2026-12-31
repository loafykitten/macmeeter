import MixerEngine
import SwiftUI

struct OutputView: View, Equatable {
    let state: OutputState
    let liveMix: LiveMix
    let edit: () -> Void
    /// The output as it was when the user asked to remove it. A remote can put another device in its place meanwhile.
    @State private var removing: BusMix?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.state == rhs.state
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: state.compact ? 7 : 11) {
                iconButton
                VStack(alignment: .leading, spacing: 2) {
                    nameButton
                    deviceMenu
                }
            }
            .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
            if state.connected {
                levels
            } else {
                recovery
            }
        }
        .padding(.horizontal, state.compact ? 10 : 17)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LinearGradient(colors: [bus.color.opacity(0.07), bus.color.opacity(0.01)],
                                   startPoint: .top, endPoint: .bottom))
    }

    private var bus: Bus {
        state.bus
    }

    private var output: BusMix {
        state.output
    }

    private var iconButton: some View {
        Button(action: edit) {
            Image(systemName: (output.icon ?? bus.defaultIcon).rawValue)
                .font(.system(size: state.compact ? 16 : 18, weight: .semibold))
                .foregroundStyle(bus.color)
                .frame(width: state.compact ? 30 : 36, height: state.compact ? 30 : 36)
                .background(bus.color.opacity(0.13), in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .disabled(!canEdit)
        .accessibilityLabel("Edit " + output.name)
        .help("Edit " + output.name)
    }

    private var nameButton: some View {
        Button(action: edit) {
            HStack(spacing: 4) {
                ViewThatFits(in: .horizontal) {
                    Text(output.name).font(.system(size: 16, weight: .semibold)).fixedSize()
                    Text(output.name).font(.system(size: 14, weight: .semibold))
                        .lineLimit(2).minimumScaleFactor(0.9).multilineTextAlignment(.leading)
                }
                if !bus.isVirtual, canEdit {
                    Image(systemName: "pencil").font(.caption).foregroundStyle(Palette.subdued)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canEdit)
        .help(output.name)
    }

    @ViewBuilder
    private var levels: some View {
        HStack(spacing: 8) {
            MuteButton(name: output.name, muted: output.muted) { liveMix.update { $0.toggleMute(bus) } }
            LevelControl(key: .output(bus), color: bus.color, name: output.name + " output")
                .opacity(output.muted ? 0.45 : 1)
        }
        let sends = state.meterSends
        Meter(key: .output(bus), color: bus.color, active: !output.muted, animate: state.animate) { time in
            let power = sends.reduce(0.0) { total, send in
                let sample = send.source.simulatedLevel(at: time) * send.gain
                return total + sample * sample
            }
            return min(1, sqrt(power))
        }
        .frame(height: 5)
    }

    @ViewBuilder
    private var recovery: some View {
        if bus.isVirtual, state.driver != .ready {
            Button(state.driver == .missing ? "Set up…" : "Update driver…") { DriverInstaller.install() }
                .help("Install MacMeeter’s virtual audio driver, so other apps can pick this mix as a microphone.")
                .frame(height: 41)
        } else if bus.isVirtual, state.simulated {
            Button("Connect demo mic") { liveMix.update { $0.session.toggleConnection(bus) } }
                .frame(height: 41)
        } else if state.isMissingOutput {
            Button("Reconnect") { liveMix.update { $0.session.missingOutput = nil } }
                .frame(height: 41)
        } else {
            Text(state.problem.map { _ in
                "Couldn’t open"
            } ??
                (bus.isVirtual ? "Starting…" : output.device == nil ? "No device assigned" : "Disconnected"))
                .font(.callout).foregroundStyle(.secondary).frame(height: 41)
                .help(state.problem ?? "")
        }
    }

    private var canEdit: Bool {
        bus.isVirtual || output.device != nil
    }

    private var deviceMenu: some View {
        Menu {
            if bus.isVirtual {
                Button("Edit virtual output…", systemImage: "pencil", action: edit)
                if state.simulated {
                    Button(state.connected ? "Disconnect" : "Reconnect") {
                        liveMix.update { $0.session.toggleConnection(bus) }
                    }
                }
                Divider()
                Button("Remove output…", systemImage: "trash", role: .destructive) { removing = output }
            } else {
                Button("Edit physical output…", systemImage: "pencil", action: edit)
                    .disabled(!canEdit)
                Divider()
                ForEach(state.deviceOptions) { option in
                    Button {
                        // A remote can send another input here while this menu is open.
                        liveMix.update {
                            if $0.inputs(heardIn: bus).isSubset(of: state.inputs) { $0.assign(option.device, to: bus) }
                        }
                    } label: {
                        if option.device.id == output.device?.id {
                            Label(option.device.name, systemImage: "checkmark")
                        } else {
                            Text(option.device.name)
                        }
                    }
                    .disabled(!option.canAssign)
                }
                Text("Each device can carry one mix.")
                if state.canRemovePhysical {
                    Divider()
                    Button("Remove output…", systemImage: "trash", role: .destructive) { removing = output }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(deviceLabel)
                    .lineLimit(1).minimumScaleFactor(0.88).truncationMode(.tail)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                    .accessibilityHidden(true)
            }
            .font(.system(size: 12))
            .foregroundStyle(state.connected ? Palette.subdued : .orange)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .help(deviceLabel + " · Configure " + output.name)
        .confirmationDialog(
            "Remove “\((removing ?? output).name)” and its sends?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing
        ) { asked in
            Button("Remove output", role: .destructive) {
                liveMix.update { if $0.busMix(bus).device == asked.device { $0.removeOutput(bus) } }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            if removalStopsRecording {
                Text("An app is recording from it now. It will lose this microphone.")
            } else if bus.isVirtual, !state.isLastUse {
                Text("Another profile uses it too, so apps keep it as a silent microphone.")
            }
        }
        .onChange(of: output.device) { removing = nil }
    }

    private var removalStopsRecording: Bool {
        guard removing != nil, !state.simulated, state.isLastUse, case let .virtual(id) = bus else { return false }
        return VirtualAudio.isInUse(id)
    }

    private var deviceLabel: String {
        if let subtitle = output.subtitle { return subtitle }
        if bus.isVirtual, state.driver == .missing { return "Driver not installed" }
        if state.problem != nil { return "Not playing" }
        if !state.connected { return bus.isVirtual ? "Not connected" : "Choose device" }
        return "Output settings"
    }
}

struct SourceView: View, Equatable {
    let state: SourceState
    let liveMix: LiveMix
    let edit: () -> Void
    @Environment(\.meterStore) private var meterStore
    @Environment(MixerModel.self) private var model: MixerModel?

    private var simulated: Bool {
        meterStore == nil
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.state == rhs.state
    }

    var body: some View {
        HStack(spacing: 7) {
            if state.source.isInput {
                Button(action: edit) { identity }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Edit " + state.name)
            } else {
                identity
            }
            MuteButton(name: state.name, muted: state.muted, isMic: state.source.isInput) {
                liveMix.update { $0.toggleMute(state.source) }
            }
        }
        .padding(.leading, 11).padding(.trailing, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .contextMenu {
            Text(state.deviceName)
            if state.source.isInput {
                Button("Edit input…", systemImage: "pencil", action: edit)
                if let device = state.replacement {
                    Button("Use the connected “\(device.name)”") {
                        liveMix.update {
                            guard $0.outputs(hearing: state.source).isSubset(of: state.outputs) else { return }
                            $0.replaceDevice(of: state.source, with: device)
                        }
                    }
                }
            } else if simulated, state.source != .desktop {
                Button(state.stopped ? "Simulate launch" : "Simulate quit") {
                    liveMix.update { $0.session.toggleRunning(state.source) }
                }
            }
            if state.canReconnect, !simulated {
                Button("Reconnect", systemImage: "arrow.clockwise") { model?.reconnect(state.source) }
            }
            Button("Remove from mixer", systemImage: "minus.circle") {
                liveMix.update { $0.remove(state.source) }
            }
        }
        .help(state.source.isInput ? state.deviceName + " · Click to edit" : state.name + " · Right-click for options")
    }

    private var identity: some View {
        HStack(spacing: 7) {
            SourceIcon(source: state.source, inputIcon: state.inputIcon)
                .opacity(state.unavailableReason != nil || state.muted ? 0.55 : 1)
            VStack(alignment: .leading, spacing: state.subtitle == nil ? 6 : 3) {
                HStack(spacing: 4) {
                    Text(state.name).lineLimit(state.subtitle == nil && state.source.isInput ? 2 : 1)
                        .minimumScaleFactor(0.9)
                    if state.source.isInput {
                        Image(systemName: "pencil").font(.caption).foregroundStyle(Palette.subdued)
                    }
                }
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(state.unavailableReason == nil && !state.muted ? Color.primary : Palette.subdued)
                if let subtitle = state.subtitle {
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(Palette.subdued)
                        .lineLimit(1).minimumScaleFactor(0.9)
                }
                if let status = state.unavailableReason ?? (state.muted ? "Muted" : state.note?.label) {
                    Text(status).font(.system(size: 11)).foregroundStyle(Palette.subdued)
                        .help(state.note?.help ?? "")
                } else {
                    Meter(key: .source(state.source), color: Palette.subdued, active: true, animate: state.animate) {
                        state.source.simulatedLevel(at: $0)
                    }
                    .frame(maxWidth: 104, maxHeight: 5)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
    }
}

struct SendView: View, Equatable {
    let state: SendState
    let liveMix: LiveMix
    let enable: () -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.state == rhs.state
    }

    var body: some View {
        let name = state.sourceName + " to " + state.busName
        Group {
            if state.protected {
                Label("Excluded", systemImage: "lock.fill")
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.subdued)
                    .help("Change exclusions in this virtual output’s settings.")
                    .accessibilityLabel("Excluded from " + state.busName + " by this profile")
            } else if !state.connected {
                Text("—").foregroundStyle(Palette.subdued)
            } else if state.route.enabled {
                HStack(spacing: 8) {
                    StopSendButton(name: name, color: state.bus.color) {
                        liveMix.update { $0.setEnabled(false, state.source, state.bus) }
                    }
                    LevelControl(key: .send(state.source, state.bus), color: state.bus.color, name: name)
                }
            } else {
                StartSendButton(name: name, level: state.route.level, color: state.bus.color, action: enable)
            }
        }
        // Closed apps and unplugged inputs keep their settings, and can be set up before they return.
        .opacity(state.unavailable || state.muted ? 0.48 : 1)
        .padding(.horizontal, state.compact ? 10 : 17)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The two send buttons replace each other under the pointer, so each tracks its own hover.
private struct StopSendButton: View {
    let name: String
    let color: Color
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: hovering ? "minus.circle.fill" : "power.circle.fill")
                .font(.system(size: 18))
                .foregroundStyle(color)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Stop sending " + name + " and remember the level")
        .accessibilityLabel("Stop sending " + name)
    }
}

private struct StartSendButton: View {
    let name: String
    let level: Int
    let color: Color
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: "plus.circle").font(.system(size: 17))
                    .frame(width: 28, height: 28)
                Text("Send").font(.system(size: 12, weight: .medium))
                    .padding(.trailing, 12)
            }
            .foregroundStyle(hovering ? color : Palette.subdued)
            .background(hovering ? color.opacity(0.13) : Color.clear, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityLabel("Send " + name)
        .help("Send " + name + " at \(level)%")
    }
}
