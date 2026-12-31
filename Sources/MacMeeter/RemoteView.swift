import MixerRemote
import SwiftUI

/// Which devices may control this mixer, and a way to add one.
struct RemoteSheet: View {
    let remote: RemoteControl
    @Environment(\.dismiss) private var dismiss
    @State private var removing: PairedDevice?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Remote control").font(.title2.weight(.semibold))
            switch remote.pairing.state {
            case nil: settings
            case .waiting: waiting
            case let .comparing(name, code): compare(name, code)
            case let .paired(name): paired(name)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24).frame(width: 400)
        .onDisappear { remote.pairing.stop() }
    }

    // MARK: Settings

    @ViewBuilder
    private var settings: some View {
        Text("Use this mixer from an iPhone, iPad or Apple Watch on the same network. Sound stays on this Mac.")
            .foregroundStyle(.secondary)
        Toggle("Allow remote control", isOn: Binding(get: { remote.isOn }, set: { remote.setOn($0) }))
            .toggleStyle(.switch)
        if remote.isOn, !remote.devices.isEmpty {
            VStack(spacing: 0) {
                ForEach(remote.devices) { device in
                    row(device)
                    if device.id != remote.devices.last?.id { Divider() }
                }
            }
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
        }
        problem
        HStack {
            Button("Add a device…") { remote.pairing.start() }
            Spacer()
            Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
        }
        .confirmationDialog(
            "Remove “\(removing?.name.name ?? "")”?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing
        ) { device in
            Button("Remove", role: .destructive) { remote.remove(device) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("It can’t control this mixer until you add it again.")
        }
    }

    private func row(_ device: PairedDevice) -> some View {
        let isConnected = remote.connected.contains(device.id)
        return HStack(spacing: 10) {
            Image(systemName: device.name.name.localizedCaseInsensitiveContains("ipad") ? "ipad" : "iphone")
                .font(.system(size: 17)).foregroundStyle(isConnected ? Palette.teal : Palette.subdued)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(device.name.name).lineLimit(1)
                Text(isConnected ? "Connected" : "Not connected").font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Remove…") { removing = device }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    @ViewBuilder
    private var problem: some View {
        if let problem = remote.pairing.problem ?? remote.problem {
            Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        }
    }

    // MARK: Adding a device

    @ViewBuilder
    private var waiting: some View {
        HStack(spacing: 12) {
            ProgressView().controlSize(.small)
            Text("Open MacMeeter on your iPhone or iPad and choose “\(RemoteControl.computerName)”.")
        }
        Text("An Apple Watch connects through its iPhone.").foregroundStyle(.secondary)
        problem
        HStack {
            Spacer()
            Button("Cancel", role: .cancel) { remote.pairing.stop() }.keyboardShortcut(.cancelAction)
        }
    }

    @ViewBuilder
    private func compare(_ name: String, _ code: String) -> some View {
        Text("“\(name)” wants to control this mixer. Allow it only if it shows the same code.")
        Text(code)
            .font(.system(size: 44, weight: .semibold, design: .rounded).monospacedDigit())
            .foregroundStyle(Palette.teal)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .accessibilityLabel(code.map(String.init).joined(separator: " "))
        // Neither is the default, so nobody lets a device in by pressing Return.
        HStack {
            Spacer()
            Button("Don’t Allow") { remote.pairing.refuse() }.keyboardShortcut(.cancelAction)
            Button("Allow") { remote.pairing.allow() }
        }
    }

    @ViewBuilder
    private func paired(_ name: String) -> some View {
        Label("“\(name)” can control this mixer.", systemImage: "checkmark.circle.fill")
            .foregroundStyle(Palette.teal, .primary)
        HStack {
            Spacer()
            Button("Done") { remote.pairing.stop() }.keyboardShortcut(.defaultAction)
        }
    }
}
