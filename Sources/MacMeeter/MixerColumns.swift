import SwiftUI

/// Keep at least one column for virtual outputs, including the "Add" affordance when empty.
struct Columns: Equatable {
    let width: CGFloat
    let physical: Page
    let virtual: Page

    struct Page: Equatable {
        let first: Int
        let buses: [Bus]
        let total: Int

        init(_ all: [Bus], capacity: Int, offset: Int) {
            first = max(0, min(offset, all.count - capacity))
            buses = Array(all.dropFirst(first).prefix(capacity))
            total = all.count
        }

        var paged: Bool {
            total > buses.count
        }
    }

    init(width: CGFloat, mix: Mix, physicalOffset: Int, virtualOffset: Int) {
        self.width = width
        let capacity = max(3, Int((width - 220) / 192))
        physical = Page(mix.physicalBuses, capacity: capacity - 1, offset: physicalOffset)
        virtual = Page(mix.virtualBuses, capacity: capacity - physical.buses.count, offset: virtualOffset)
    }

    var compact: Bool {
        width < 975 || buses.count > 3
    }

    var source: CGFloat {
        compact ? 220 : min(260, width * 0.235)
    }

    var outputWidth: CGFloat {
        floor((width - source) / CGFloat(physical.buses.count + max(1, virtual.buses.count)))
    }

    var buses: [Bus] {
        physical.buses + virtual.buses
    }
}

struct OutputGroups: View {
    @Binding var mix: Mix
    @Binding var physicalOffset: Int
    @Binding var virtualOffset: Int
    let sizes: Columns
    let canAddVirtual: Bool
    let addVirtual: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 7) {
                Text(sizes.physical.buses.count == 1 ? "PHYSICAL" : "PHYSICAL OUTPUTS").tracking(0.8)
                if !sizes.physical.paged {
                    Text("\(mix.physicalBuses.count) / \(Bus.physicalSlots.count)").monospacedDigit()
                }
                Spacer(minLength: 0)
                paging(sizes.physical, offset: $physicalOffset, kind: "physical")
                addPhysical
            }
            .padding(.horizontal, 12)
            .frame(width: CGFloat(sizes.physical.buses.count) * sizes.outputWidth)
            .overlay(alignment: .leading) { Divider() }
            HStack(spacing: 7) {
                Text(sizes.virtual.paged ? "VIRTUAL" : "VIRTUAL OUTPUTS").tracking(0.8)
                Spacer(minLength: 0)
                paging(sizes.virtual, offset: $virtualOffset, kind: "virtual")
                Button(action: addVirtual) {
                    Image(systemName: "plus.circle.fill").font(.system(size: 17))
                }
                .disabled(!canAddVirtual)
                .accessibilityLabel("Add virtual output")
                .help(canAddVirtual ? "Add virtual output" : "Your profiles already use every virtual output available")
            }
            .padding(.horizontal, 12)
            .overlay(alignment: .leading) { Divider() }
        }
        .buttonStyle(.plain)
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(Palette.subdued)
        .frame(height: 34)
        .background(Palette.section)
        .overlay(alignment: .bottom) { Divider() }
    }

    private var addPhysical: some View {
        let full = mix.physicalBuses.count == Bus.physicalSlots.count
        return Menu {
            ForEach(mix.availableOutputs) { device in
                Button(device.name) {
                    mix.addPhysical(device)
                    physicalOffset = mix.physicalBuses.firstIndex { mix.outputs[$0]?.device?.id == device.id } ?? 0
                }
            }
            if mix.availableOutputs.isEmpty { Text("No other outputs available") }
        } label: {
            Image(systemName: "plus.circle.fill").font(.system(size: 17))
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .disabled(full)
        .accessibilityLabel("Add physical output")
        .help(full ? "Up to three physical outputs per profile" : "Add physical output")
    }

    @ViewBuilder
    private func paging(_ page: Columns.Page, offset: Binding<Int>, kind: String) -> some View {
        if page.paged {
            Button { offset.wrappedValue = page.first - 1 } label: { Image(systemName: "chevron.left") }
                .disabled(page.first == 0).help("Previous \(kind) output")
            let range = page.buses.count > 1 ? "–\(page.first + page.buses.count)" : ""
            Text("\(page.first + 1)\(range)/\(page.total)").monospacedDigit()
            Button { offset.wrappedValue = page.first + 1 } label: { Image(systemName: "chevron.right") }
                .disabled(page.first + page.buses.count >= page.total)
                .help("Next \(kind) output")
        }
    }
}

/// One cell per visible output, or `empty` across the virtual group when it has none.
struct BusColumns<Cell: View, Empty: View>: View {
    let sizes: Columns
    @ViewBuilder let cell: (Bus) -> Cell
    @ViewBuilder let empty: Empty

    var body: some View {
        HStack(spacing: 0) {
            ForEach(sizes.buses) { bus in
                cell(bus)
                    .frame(width: bus.isVirtual ? nil : sizes.outputWidth)
                    .overlay(alignment: .leading) { rule(strong: bus == sizes.virtual.buses.first) }
            }
            if sizes.virtual.buses.isEmpty {
                empty
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .leading) { rule(strong: true) }
            }
        }
    }

    private func rule(strong: Bool) -> some View {
        Rectangle().fill(strong ? Color.primary.opacity(0.22) : Palette.rule).frame(width: 1)
    }
}

struct MixerRow: View, Equatable {
    let source: SourceState
    let sends: [Bus: SendState]
    let sizes: Columns
    let showDivider: Bool
    let liveMix: LiveMix
    let editSource: () -> Void
    let enableSend: (Bus) -> Void

    init(
        source: Source,
        mix: Mix,
        sizes: Columns,
        animate: Bool,
        showDivider: Bool,
        liveMix: LiveMix,
        editSource: @escaping () -> Void,
        enableSend: @escaping (Bus) -> Void
    ) {
        let state = SourceState(source: source, mix: mix, animate: animate)
        self.source = state
        sends = sizes.buses.reduce(into: [:]) { sends, bus in
            sends[bus] = SendState(source: state, bus: bus, mix: mix, compact: sizes.compact)
        }
        self.sizes = sizes
        self.showDivider = showDivider
        self.liveMix = liveMix
        self.editSource = editSource
        self.enableSend = enableSend
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.source == rhs.source &&
            lhs.sends == rhs.sends &&
            lhs.sizes == rhs.sizes &&
            lhs.showDivider == rhs.showDivider
    }

    var body: some View {
        HStack(spacing: 0) {
            SourceView(state: source, liveMix: liveMix, edit: editSource)
                .equatable()
                .frame(width: sizes.source)
            BusColumns(sizes: sizes) { bus in
                if let send = sends[bus] {
                    SendView(state: send, liveMix: liveMix) { enableSend(bus) }
                        .equatable()
                }
            } empty: {
                Color.clear
            }
        }
        .frame(height: 63)
        .overlay(alignment: .bottom) {
            if showDivider { Rectangle().fill(Palette.rule).frame(height: 1) }
        }
    }
}
