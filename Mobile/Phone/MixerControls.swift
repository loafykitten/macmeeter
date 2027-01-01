import MixerRemote
import SwiftUI

struct MuteButton: View {
    /// A source or an output.
    let id: String
    let name: String
    let isMuted: Bool
    var isMic = false
    let toggle: () -> Void

    var body: some View {
        let symbol = isMic ? "mic" : "speaker"
        Button(action: toggle) {
            Image(systemName: isMuted ? "\(symbol).slash.fill" : isMic ? "mic.fill" : "speaker.wave.2.fill")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(isMuted ? Palette.muted : Palette.subdued)
                .frame(width: 40, height: 40)
                .background(isMuted ? Palette.muted.opacity(0.16) : Color.primary.opacity(0.055),
                            in: RoundedRectangle(cornerRadius: 11))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel((isMuted ? "Unmute " : "Mute ") + name + " in this mix")
        .feelsMute(of: id)
    }
}

extension MuteButton {
    init(source: RemoteSource, perform: Perform) {
        self.init(id: source.id, name: source.name, isMuted: source.isMuted, isMic: source.kind == .input) {
            perform(.setSourceMuted(source.id, !source.isMuted))
        }
    }

    init(output: RemoteOutput, perform: Perform) {
        self.init(id: output.id, name: output.name, isMuted: output.isMuted) {
            perform(.setOutputMuted(output.id, !output.isMuted))
        }
    }
}

/// One crossing of the grid: a send that is on, off or not possible.
struct SendCell: View {
    /// Where the percentage goes.
    enum Style {
        case wide
        /// Above the slider, which then keeps its length in a narrow column.
        case narrow
    }

    let source: RemoteSource
    let output: RemoteOutput
    var style = Style.wide
    @Environment(MixerStore.self) private var store
    @Environment(\.perform) private var perform
    @State private var isAsking = false

    private var send: RemoteSend {
        source.send(to: output.id)
    }

    private var key: RemoteLevel {
        .send(source: source.id, output: output.id)
    }

    private var name: String {
        source.name + " to " + output.name
    }

    /// Whether something else keeps it silent.
    private var isDimmed: Bool {
        source.isMuted || !source.isAvailable || output.isMuted || !output.isConnected
    }

    var body: some View {
        if output.excluded.contains(source.id) {
            Label("Excluded", systemImage: "lock.fill")
                .font(.subheadline).foregroundStyle(Palette.subdued)
                .padding(.leading, 12)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .accessibilityLabel("\(source.name) is excluded from \(output.name)")
        } else if send.isOn {
            HStack(spacing: 4) {
                Button { perform(.stopSend(source: source.id, output: output.id)) } label: {
                    Image(systemName: "power.circle.fill").font(.system(size: 26)).foregroundStyle(output.color)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Stop sending " + name)
                level
            }
            .opacity(isDimmed ? 0.48 : 1)
        } else if output.isConnected {
            off
        } else {
            // It can't be turned on for whichever device comes next.
            Text("—").foregroundStyle(Palette.subdued).frame(maxWidth: .infinity, minHeight: 44)
                .accessibilityLabel(name + " is off")
        }
    }

    @ViewBuilder
    private var level: some View {
        let slider = LevelSlider(key: key, name: name, color: output.color)
        switch style {
        case .wide:
            slider.padding(.trailing, 4)
            LevelText(key: key).font(.callout.weight(.medium)).frame(minWidth: 46, alignment: .trailing)
        case .narrow:
            slider.overlay(alignment: .topTrailing) {
                LevelText(key: key).font(.footnote.weight(.medium)).offset(y: -4).allowsHitTesting(false)
            }
            .padding(.top, 6)
        }
    }

    private var off: some View {
        Button {
            // Hearing an input through a speaker can feed back, so ask first.
            if source.kind == .input, !output.isVirtual { isAsking = true } else { start() }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "plus.circle").font(.system(size: 25, weight: .light)).frame(width: 44)
                Text("Send").font(.subheadline.weight(.medium))
                Spacer(minLength: 4)
                // What it goes back to, if it has been set before.
                if source.sends[output.id] != nil {
                    LevelText(key: key).font(style == .wide ? .callout : .footnote).opacity(0.7)
                }
            }
            .foregroundStyle(Palette.subdued)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isDimmed ? 0.6 : 1)
        .accessibilityLabel("Send " + name)
        .accessibilityValue(source.sends[output.id] == nil ? "" : "\(store.level(key).value) percent")
        .modifier(MonitoringQuestion(source: source, output: output, isAsking: $isAsking, enable: start))
    }

    private func start() {
        perform(.startSend(source: source.id, output: output.id))
    }
}

private struct MonitoringQuestion: ViewModifier {
    let source: RemoteSource
    let output: RemoteOutput
    @Binding var isAsking: Bool
    let enable: () -> Void

    func body(content: Content) -> some View {
        if source.kind == .input, !output.isVirtual {
            content.confirmationDialog("Monitor \(source.name) through \(output.name)?", isPresented: $isAsking,
                                       titleVisibility: .visible) {
                Button("Enable monitoring", action: enable)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Speakers can cause feedback. With hardware monitoring, you may hear yourself twice.")
            }
            // Another window can show another output here while this is open.
            .onChange(of: output.id) { isAsking = false }
        } else {
            content
        }
    }
}

/// An output's name, level, mute and meter: a column's header.
struct OutputHeader: View {
    enum Style {
        /// Alone at the top of a phone.
        case large
        case column
        /// A narrow column, with the percentage beside the meter.
        case narrow
    }

    let output: RemoteOutput
    let style: Style
    @Environment(\.perform) private var perform

    var body: some View {
        VStack(alignment: .leading, spacing: style == .large ? 6 : 4) {
            HStack(spacing: style == .large ? 12 : 9) {
                OutputMenu(output: output) {
                    HStack(spacing: style == .large ? 12 : 9) {
                        OutputIcon(output: output, size: style == .large ? 44 : 36)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(output.name).font(style == .large ? .title3.weight(.semibold) : .headline)
                                .lineLimit(1).minimumScaleFactor(0.75)
                            HStack(spacing: 4) {
                                Text(output.status ?? output.detail ?? "Output settings").lineLimit(1)
                                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                            }
                            .font(style == .large ? .subheadline : .caption)
                            .foregroundStyle(output.isConnected ? Palette.subdued : Palette.warning)
                        }
                    }
                }
                Spacer(minLength: 0)
                if style == .large, output.isConnected { MuteButton(output: output, perform: perform) }
            }
            if output.isConnected { levels } else { absence }
        }
    }

    private var absence: some View {
        Text(output.isVirtual ? "Other apps hear silence" : "Silent until it returns")
            .font(style == .large ? .subheadline : .footnote).foregroundStyle(Palette.subdued)
            .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
    }

    private var levels: some View {
        VStack(alignment: .leading, spacing: style == .large ? 6 : 4) {
            HStack(spacing: 8) {
                if style != .large { MuteButton(output: output, perform: perform) }
                HStack(spacing: 8) {
                    LevelSlider(key: .output(output.id), name: output.name + " output", color: output.color,
                                isOutput: true)
                    if style != .narrow {
                        LevelText(key: .output(output.id)).font(.callout.weight(.medium))
                            .frame(minWidth: 46, alignment: .trailing)
                    }
                }
                .opacity(output.isMuted ? 0.48 : 1)
            }
            HStack(spacing: 8) {
                Meter(id: output.id, color: output.color)
                if style == .narrow {
                    LevelText(key: .output(output.id)).font(.footnote.weight(.medium))
                }
            }
        }
    }
}

struct OutputIcon: View {
    let output: RemoteOutput
    let size: CGFloat

    var body: some View {
        Image(systemName: output.symbol)
            .font(.system(size: size * 0.47, weight: .semibold))
            .foregroundStyle(output.color)
            .frame(width: size, height: size)
            .background(output.color.opacity(0.15), in: RoundedRectangle(cornerRadius: size * 0.28))
            .accessibilityHidden(true)
    }
}

/// A source's icon, name and meter, or why there is no meter. Opens the source in every output.
struct SourceLabel: View {
    let source: RemoteSource
    var iconSize: CGFloat = 38
    /// Whether to show what kind of thing it is, or which device.
    var showsDetail = false
    /// Whether the name needs all the width there is.
    var isNarrow = false
    @Environment(MixerStore.self) private var store
    @Environment(\.showSheet) private var showSheet

    var body: some View {
        Button { showSheet(.source(source.id)) } label: {
            HStack(spacing: 10) {
                SourceIcon(source: source, size: iconSize)
                    .opacity(source.isMuted || !source.isAvailable ? 0.55 : 1)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        if isNarrow {
                            // Two lines before it gets cut short.
                            ViewThatFits(in: .horizontal) {
                                Text(source.name).fixedSize()
                                Text(source.name).font(.footnote.weight(.medium)).fixedSize()
                                Text(source.name).lineLimit(2).minimumScaleFactor(0.85).multilineTextAlignment(.leading)
                            }
                            .font(.subheadline.weight(.medium))
                        } else {
                            Text(source.name).font(.callout.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
                            Image(systemName: "chevron.right").font(.caption2.weight(.bold))
                                .foregroundStyle(Palette.subdued.opacity(0.7))
                        }
                    }
                    if source.isMuted {
                        Text("Muted").font(.caption).foregroundStyle(Palette.muted).waitsForMute(of: [source.id])
                    } else if let status = source.status {
                        Text(status).font(.caption).foregroundStyle(Palette.subdued).lineLimit(1)
                    } else {
                        if let detail = source.detail, showsDetail {
                            Text(detail).font(.caption).foregroundStyle(Palette.subdued).lineLimit(1)
                        }
                        Meter(id: source.id, color: Palette.subdued).frame(maxWidth: 112)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(source.name)
        .accessibilityValue(source.isMuted ? store.muteStatus(of: source.id) : source.status ?? "")
        .accessibilityHint("Shows it in every output")
        .accessibilityAddTraits(.isButton)
    }
}

struct SectionLabel: View {
    let title: String
    let count: Int
    var isSmall = false

    var body: some View {
        HStack(spacing: 8) {
            Text(title.uppercased()).tracking(1.1)
            Text("\(count)").monospacedDigit()
            Spacer()
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(Palette.subdued)
        .padding(.horizontal, 16)
        .frame(minHeight: isSmall ? 20 : 30)
        .background(Palette.section)
        .accessibilityAddTraits(.isHeader)
    }
}

/// The one thing to do on a screen.
struct PrimaryButton: View {
    let title: String
    let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title).fontWeight(.semibold).foregroundStyle(Palette.onTeal)
        }
        .buttonStyle(.glassProminent).tint(Palette.teal)
    }
}

/// The tick at the top of a sheet.
struct ConfirmButton: View {
    var title = "Done"
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Image(systemName: "checkmark").fontWeight(.semibold)
                .foregroundStyle(isEnabled ? AnyShapeStyle(Palette.onTeal) : AnyShapeStyle(.tertiary))
        }
        .buttonStyle(.glassProminent).tint(Palette.teal)
        .accessibilityLabel(title)
    }
}

struct Rule: View {
    var inset: CGFloat = 0

    var body: some View {
        Rectangle().fill(Palette.rule).frame(height: 1).padding(.leading, inset)
    }
}

extension View {
    /// The Mac's rounded panel.
    func panel(_ radius: CGFloat = 22) -> some View {
        background(Palette.surface)
            .clipShape(RoundedRectangle(cornerRadius: radius))
            .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(Palette.rule).allowsHitTesting(false))
    }
}
