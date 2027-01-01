import MixerRemote
import SwiftUI

/// The Mac's mixer at the size of a finger: sources down, outputs across.
struct GridView: View {
    let mix: RemoteMix
    let width: CGFloat
    @State private var physicalOffset = 0
    @State private var virtualOffset = 0
    @ScaledMetric(relativeTo: .callout) private var smallestRow: CGFloat = 50
    @Environment(\.showSheet) private var showSheet
    @Environment(\.verticalSizeClass) private var heightClass

    /// A phone on its side has room for the mixer and little else.
    private var isShort: Bool {
        heightClass == .compact
    }

    var body: some View {
        let columns = Columns(width: width, mix: mix, physicalOffset: physicalOffset, virtualOffset: virtualOffset)
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                header(columns)
                GeometryReader { proxy in
                    let rows = Rows(height: proxy.size.height, count: mix.sources.count, smallest: smallestRow)
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            if mix.sources.isEmpty { EmptyMixer() }
                            section("Applications", mix.sources.filter { $0.kind != .input }, columns, rows)
                            section("Inputs", mix.sources.filter { $0.kind == .input }, columns, rows)
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
            }
            .panel(24)
            .padding(.horizontal, 16)
            if isShort { Color.clear.frame(height: 8) } else { footer }
        }
    }

    // MARK: Outputs

    private func header(_ columns: Columns) -> some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Sources").font(.title2.weight(.semibold))
                Button { showSheet(.addSource) } label: { Label("Add source", systemImage: "plus") }
                    .buttonStyle(.bordered).tint(.primary)
            }
            .padding(.leading, 18)
            .frame(width: columns.source, alignment: .leading)
            VStack(spacing: 0) {
                // They are also the way to the outputs that don't fit.
                if !isShort || columns.physical.isPaged || columns.virtual.isPaged {
                    HStack(spacing: 0) {
                        group("Physical", columns.physical, $physicalOffset, limit: 3, in: columns)
                            .frame(width: columns.output * CGFloat(columns.physical.outputs.count))
                            .overlay(alignment: .leading) { VerticalRule() }
                        group("Virtual", columns.virtual, $virtualOffset, in: columns)
                            .overlay(alignment: .leading) { VerticalRule(isStrong: true) }
                    }
                    .frame(height: 38)
                    .background(Palette.section)
                }
                HStack(spacing: 0) {
                    ForEach(columns.outputs) { output in
                        OutputHeader(output: output, style: columns.isNarrow ? .narrow : .column)
                            .padding(.horizontal, columns.isNarrow ? 10 : 14).padding(.vertical, 12)
                            .frame(width: columns.output)
                            .frame(maxHeight: .infinity, alignment: .top)
                            .background(LinearGradient(
                                colors: [output.color.opacity(0.12), output.color.opacity(0.02)],
                                startPoint: .top, endPoint: .bottom
                            ))
                            .overlay(alignment: .leading) { VerticalRule(isStrong: columns.isFirstVirtual(output)) }
                    }
                    if columns.virtual.outputs.isEmpty { noVirtual }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .overlay(alignment: .bottom) { Rule() }
    }

    private var noVirtual: some View {
        Button("Add virtual output") { showSheet(.editMicrophone(nil)) }
            .buttonStyle(.bordered).tint(.primary).font(.subheadline)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .leading) { VerticalRule(isStrong: true) }
    }

    private func group(_ title: String, _ page: Page, _ offset: Binding<Int>, limit: Int? = nil,
                       in columns: Columns) -> some View {
        Group {
            // One narrow column has no room for arrows and a button.
            if page.isPaged, page.outputs.count == 1 {
                GroupMenu(title: title, page: page, offset: offset)
            } else {
                groupBar(title, page, offset, limit: limit, in: columns)
            }
        }
        .buttonStyle(.plain)
        .font(.caption2.weight(.semibold))
        .foregroundStyle(Palette.subdued)
        .padding(.leading, 14)
    }

    private func groupBar(_ title: String, _ page: Page, _ offset: Binding<Int>, limit: Int?,
                          in columns: Columns) -> some View {
        HStack(spacing: 6) {
            // Short when it has to share the width.
            Text((page.isPaged || page.outputs.count < 2 && columns.isNarrow ? title : title + " outputs").uppercased())
                .tracking(0.8).lineLimit(1)
            if let limit, !page.isPaged { Text("\(page.total) / \(limit)").monospacedDigit() }
            Spacer(minLength: 0)
            if page.isPaged {
                Button { offset.wrappedValue = page.first - 1 } label: {
                    Image(systemName: "chevron.left").frame(width: 28, height: 38).contentShape(Rectangle())
                }
                .disabled(page.first == 0).accessibilityLabel("Previous output")
                Text("\(page.first + 1)–\(page.first + page.outputs.count) / \(page.total)").monospacedDigit()
                    .fixedSize()
                Button { offset.wrappedValue = page.first + 1 } label: {
                    Image(systemName: "chevron.right").frame(width: 28, height: 38).contentShape(Rectangle())
                }
                .disabled(page.first + page.outputs.count >= page.total).accessibilityLabel("Next output")
            }
            add
        }
    }

    private var add: some View {
        Button { showSheet(.addOutput) } label: {
            Image(systemName: "plus.circle.fill").font(.system(size: 19)).frame(width: 40, height: 38)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Add output")
    }

    // MARK: Sources

    @ViewBuilder
    private func section(_ title: String, _ sources: [RemoteSource], _ columns: Columns, _ rows: Rows) -> some View {
        if !sources.isEmpty {
            if rows.hasLabels {
                SectionLabel(title: title, count: sources.count)
            } else if title == "Inputs" {
                // Always told apart: these are microphones.
                SectionLabel(title: title, count: sources.count, isSmall: true)
            }
            ForEach(sources) { source in
                GridRow(source: source, columns: columns)
                    .frame(minHeight: rows.height)
                    .overlay(alignment: .bottom) { if source.id != sources.last?.id { Rule() } }
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle")
            Text(mix.footnote).lineLimit(1)
            Spacer(minLength: 16)
            let virtual = mix.outputs.filter(\.isVirtual)
            if let first = virtual.first {
                Button { showSheet(.summaries) } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "waveform").foregroundStyle(first.color)
                        if virtual.count == 1 {
                            Text(first.name).fontWeight(.medium).layoutPriority(1)
                            Image(systemName: "arrow.left").font(.caption)
                            Text(mix.summary(of: first)).foregroundStyle(Color.primary)
                                .waitsForMute(of: mix.mutes(for: first))
                        } else {
                            Text("Review \(virtual.count) virtual outputs").fontWeight(.medium)
                        }
                        Image(systemName: "chevron.up").font(.caption)
                    }
                    .lineLimit(1)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .font(.footnote)
        .foregroundStyle(Palette.subdued)
        .padding(.horizontal, 24)
        .frame(minHeight: 44)
    }
}

/// Which one of a group's outputs to show, when there is only room for one.
private struct GroupMenu: View {
    let title: String
    let page: GridView.Page
    @Binding var offset: Int
    @Environment(\.showSheet) private var showSheet

    var body: some View {
        Menu {
            Picker(title, selection: Binding(get: { page.first }, set: { offset = $0 })) {
                ForEach(Array(page.all.enumerated()), id: \.element.id) { index, output in
                    Label(output.name, systemImage: output.symbol).tag(index)
                }
            }
            .pickerStyle(.inline)
            Button("Add output…", systemImage: "plus") { showSheet(.addOutput) }
        } label: {
            HStack(spacing: 6) {
                Text(title.uppercased()).tracking(0.8)
                Text("\(page.first + 1) / \(page.total)").monospacedDigit()
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold))
                Spacer(minLength: 0)
            }
            .lineLimit(1)
            .frame(height: 38)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("\(title) output \(page.first + 1) of \(page.total)")
    }
}

private struct GridRow: View {
    let source: RemoteSource
    let columns: GridView.Columns
    @Environment(\.perform) private var perform

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 4) {
                SourceLabel(source: source, iconSize: columns.isNarrow ? 34 : 38, showsDetail: !columns.isNarrow,
                            isNarrow: columns.isNarrow)
                MuteButton(source: source, perform: perform)
            }
            .padding(.leading, columns.isNarrow ? 10 : 14).padding(.trailing, columns.isNarrow ? 4 : 8)
            .frame(width: columns.source)
            ForEach(columns.outputs) { output in
                SendCell(source: source, output: output, style: columns.isNarrow ? .narrow : .wide)
                    .padding(.leading, columns.isNarrow ? 2 : 6).padding(.trailing, columns.isNarrow ? 12 : 14)
                    .frame(width: columns.output)
                    .frame(maxHeight: .infinity)
                    .overlay(alignment: .leading) { VerticalRule(isStrong: columns.isFirstVirtual(output)) }
            }
            if columns.virtual.outputs.isEmpty {
                Color.clear.overlay(alignment: .leading) { VerticalRule(isStrong: true) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(source.name)
    }
}

private struct VerticalRule: View {
    var isStrong = false

    var body: some View {
        Rectangle().fill(isStrong ? Color.primary.opacity(0.22) : Palette.rule).frame(width: 1)
    }
}

extension GridView {
    /// The outputs of one group that are showing.
    struct Page {
        let first: Int
        let outputs: [RemoteOutput]
        let all: [RemoteOutput]

        init(_ all: [RemoteOutput], capacity: Int, offset: Int) {
            first = max(0, min(offset, all.count - capacity))
            outputs = Array(all.dropFirst(first).prefix(capacity))
            self.all = all
        }

        var total: Int {
            all.count
        }

        var isPaged: Bool {
            total > outputs.count
        }
    }

    /// Which outputs fit, as on the Mac: columns get narrower first, then they are paged. There is always one for a
    /// virtual output.
    struct Columns {
        let source: CGFloat
        let output: CGFloat
        let physical: Page
        let virtual: Page

        init(width: CGFloat, mix: RemoteMix, physicalOffset: Int, virtualOffset: Int) {
            let narrowSource: CGFloat = 206
            let capacity = max(2, Int((width - narrowSource) / 176))
            physical = Page(mix.outputs.filter { !$0.isVirtual }, capacity: capacity - 1, offset: physicalOffset)
            virtual = Page(mix.outputs.filter(\.isVirtual), capacity: capacity - physical.outputs.count,
                           offset: virtualOffset)
            let count = CGFloat(physical.outputs.count + max(1, virtual.outputs.count))
            let wideSource = min(270, width * 0.225)
            source = (width - wideSource) / count >= Self.wide ? wideSource : narrowSource
            output = floor((width - source) / count)
        }

        /// From here on there is room for a slider with its percentage beside it.
        private static let wide: CGFloat = 230

        var isNarrow: Bool {
            output < Self.wide
        }

        var outputs: [RemoteOutput] {
            physical.outputs + virtual.outputs
        }

        func isFirstVirtual(_ output: RemoteOutput) -> Bool {
            output.id == virtual.outputs.first?.id
        }
    }

    /// Rows grow into spare room. When there is little, the headings go first, then rows shrink, and only then does
    /// anything scroll.
    struct Rows {
        let height: CGFloat
        let hasLabels: Bool

        init(height available: CGFloat, count: Int, smallest: CGFloat) {
            let count = CGFloat(max(1, count))
            hasLabels = (available - 64) / count >= smallest * 1.15
            let room = available - (hasLabels ? 64 : 20)
            height = max(smallest, min(max(84, smallest), floor(room / count)))
        }
    }
}
