import MixerRemote
import SwiftUI

/// The phone's mixer: one column of the Mac's at a time, with the others a tap away under the thumb.
struct OutputPager: View {
    let mix: RemoteMix
    /// Whether nothing here can be heard or changed right now.
    let isDimmed: Bool
    /// The last one used. If this mix doesn't have it, the first one shows, and nothing is put in its place.
    @AppStorage private var selected: String

    init(mix: RemoteMix, isDimmed: Bool) {
        self.mix = mix
        self.isDimmed = isDimmed
        _selected = AppStorage(wrappedValue: "", "output." + mix.profile.uuidString)
    }

    var body: some View {
        if let output = mix.output(selected) ?? mix.outputs.first {
            VStack(spacing: 10) {
                OutputHeader(output: output, style: .large)
                    .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 14)
                    .background(LinearGradient(colors: [output.color.opacity(0.14), output.color.opacity(0.05)],
                                               startPoint: .top, endPoint: .bottom))
                    .panel()
                    .padding(.horizontal, 14)
                    .opacity(isDimmed ? 0.5 : 1)
                ScrollView {
                    VStack(spacing: 0) {
                        section("Applications", mix.sources.filter { $0.kind != .input }, output)
                        section("Inputs", mix.sources.filter { $0.kind == .input }, output)
                    }
                    .panel()
                    .padding(.horizontal, 14).padding(.bottom, 10)
                    .opacity(isDimmed ? 0.5 : 1)
                }
                .scrollBounceBehavior(.basedOnSize)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    OutputBar(outputs: mix.outputs, selected: output.id) { selected = $0 }
                }
            }
            .id(output.id)
        }
    }

    @ViewBuilder
    private func section(_ title: String, _ sources: [RemoteSource], _ output: RemoteOutput) -> some View {
        if !sources.isEmpty {
            SectionLabel(title: title, count: sources.count)
            ForEach(sources) { source in
                SourceRow(source: source, output: output)
                if source.id != sources.last?.id { Rule(inset: 62) }
            }
        }
    }
}

/// The same height whether the send is on or off, so nothing moves when it changes.
private struct SourceRow: View {
    let source: RemoteSource
    let output: RemoteOutput
    @Environment(MixerStore.self) private var store

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                SourceLabel(source: source)
                MuteButton(source: source, store: store)
            }
            SendCell(source: source, output: output).padding(.leading, -3).padding(.trailing, 6)
                // Both lines are as tall as a finger, and most of that is air.
                .padding(.top, -4)
        }
        .padding(.leading, 14).padding(.trailing, 8).padding(.top, 5).padding(.bottom, 1)
        .accessibilityElement(children: .contain)
    }
}

/// The Mac's columns. Each shows whether it is playing.
private struct OutputBar: View {
    let outputs: [RemoteOutput]
    let selected: String
    let select: (String) -> Void

    var body: some View {
        // Share the width while every name fits in it, and scroll once they don't.
        ViewThatFits(in: .horizontal) {
            items(fill: true)
            ScrollViewReader { reader in
                ScrollView(.horizontal) { items(fill: false) }
                    .scrollIndicators(.hidden)
                    .onAppear { reader.scrollTo(selected) }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 26))
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26))
        .padding(.horizontal, 14).padding(.vertical, 6)
        .sensoryFeedback(.selection, trigger: selected)
    }

    private func items(fill: Bool) -> some View {
        HStack(spacing: 2) {
            ForEach(outputs) { output in
                if output.isVirtual, output.id == outputs.first(where: \.isVirtual)?.id,
                   output.id != outputs.first?.id {
                    Rectangle().fill(Color.primary.opacity(0.16)).frame(width: 1, height: 34)
                }
                item(output, fill: fill).id(output.id)
            }
        }
        .padding(5)
    }

    private func item(_ output: RemoteOutput, fill: Bool) -> some View {
        let isSelected = output.id == selected
        let status = output.isConnected ? output.isMuted ? "Muted" : nil : output.status
        return Button { select(output.id) } label: {
            VStack(spacing: 3) {
                Image(systemName: output.isConnected ? output.isMuted ? "speaker.slash.fill" : output.symbol
                    : "exclamationmark.triangle.fill")
                    .font(.system(size: 18, weight: .semibold)).frame(height: 22)
                Text(output.name).font(.caption2.weight(.semibold)).lineLimit(1).fixedSize()
                Meter(id: output.id, color: output.color, thickness: 3).frame(width: 48)
            }
            .foregroundStyle(!output.isConnected ? .orange : output.isMuted ? .red : isSelected ? output.color
                : Palette.subdued)
            .padding(.horizontal, 8).padding(.vertical, 8)
            .frame(minWidth: 72, maxWidth: fill ? .infinity : nil, minHeight: 56)
            .background(isSelected ? output.color.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 21))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(output.name)
        .accessibilityValue(status ?? "")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}
