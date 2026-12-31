import MixerRemote
import SwiftUI

struct SourceList: View {
    let mix: RemoteMix
    let output: String

    var body: some View {
        if let output = mix.output(output) {
            List(mix.sources) { source in
                if output.excluded.contains(source.id) {
                    SourceRow(source: source, output: output)
                } else {
                    NavigationLink(value: Route.send(source: source.id, output: output.id)) {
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
                    Text("Muted").font(.caption2).foregroundStyle(Palette.muted).waitsForMute(of: [source.id])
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

struct SendScreen: View {
    let source: String
    let output: String
    @Environment(MixerStore.self) private var store
    @Environment(\.perform) private var perform
    @State private var isAsking = false

    var body: some View {
        if let mix = store.mix, let source = mix.source(source), let output = mix.output(output) {
            let send = source.send(to: output.id)
            // The Mac can exclude it while this is open.
            let isExcluded = output.excluded.contains(source.id)
            Dial(
                key: .send(source: source.id, output: output.id),
                meter: source.id,
                title: source.name,
                destination: output.name,
                color: output.color,
                problem: isExcluded ? "Excluded" : !send.isOn ? "Off" : source.isMuted ? "Muted" : source
                    .isAvailable ? nil : source.status,
                isShown: send.isOn && !isExcluded
            ) {
                Button {
                    if send.isOn {
                        perform(.stopSend(source: source.id, output: output.id))
                    } else if mix.needsConfirmation(source: source.id, output: output.id) {
                        isAsking = true
                    } else {
                        perform(.startSend(source: source.id, output: output.id))
                    }
                } label: {
                    ActionLabel(title: send.isOn ? "Turn off" : "Send", symbol: "power",
                                color: send.isOn ? output.color : .primary)
                }
                // It can't be turned on for whichever device comes next.
                .disabled(isExcluded || !send.isOn && !output.isConnected)
                .accessibilityLabel((send.isOn ? "Stop sending " : "Send ") + source.name + " to " + output.name)
                MuteButton(
                    id: source.id,
                    name: source.name + " in every output",
                    isMuted: source.isMuted,
                    isMic: source.kind == .input,
                    scope: "Mute all"
                ) {
                    perform(.setSourceMuted(source.id, !source.isMuted))
                }
            }
            .confirmationDialog("Monitor \(source.name) through \(output.name)?", isPresented: $isAsking,
                                titleVisibility: .visible) {
                Button("Enable monitoring") {
                    perform(.startSend(source: source.id, output: output.id))
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Speakers can cause feedback.")
            }
        }
    }
}
