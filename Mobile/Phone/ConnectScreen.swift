import MixerRemote
import SwiftUI

/// Choosing a Mac, and pairing with a new one.
struct ConnectScreen: View {
    @Environment(AppModel.self) private var model
    @State private var pairing = PairingClient(deviceName: AppModel.deviceName)

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                Artwork(isWorking: true).padding(.top, 72).padding(.bottom, 32)
                switch pairing.state {
                case .choosing: choosing
                case let .contacting(mac): message("Contacting \(mac)…", "")
                case let .comparing(mac, code): compare(mac, code)
                case let .failed(problem): failed(problem)
                case .paired: message("Connected", "")
                }
            }
            .padding(.horizontal, 24).padding(.bottom, 24)
            .frame(maxWidth: 480).frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom) { bottomButton.padding(.bottom, 12) }
        .background(Palette.base.ignoresSafeArea())
        .onAppear { pairing.start() }
        .onDisappear { pairing.stop() }
        .onChange(of: pairing.state) {
            if case let .paired(mac) = pairing.state { model.paired(with: mac) }
        }
        .alert("Something went wrong", isPresented: Binding(get: { model.problem != nil },
                                                            set: { if !$0 { model.problem = nil } })) {
            Button("OK") { pairing.cancel() }
        } message: {
            Text(model.problem ?? "")
        }
        .sensoryFeedback(.success, trigger: pairing.state) { if case .paired = $1 { true } else { false } }
    }

    @ViewBuilder
    private var bottomButton: some View {
        if pairing.state != .choosing {
            Button("Cancel") { pairing.cancel() }.buttonStyle(.glass).controlSize(.large)
        } else if model.session != nil {
            Button("Back to the mixer") { model.isChoosing = false }.buttonStyle(.glass).controlSize(.large)
        } else {
            Button("Look around without a Mac") { model.startDemo() }.buttonStyle(.glass).controlSize(.large)
        }
    }

    // MARK: Choosing

    @ViewBuilder
    private var choosing: some View {
        let new = pairing.macs.filter { mac in !model.macs.contains { $0.id == mac.id } }
        // A Mac that has forgotten this device has to be paired with again.
        let again = pairing.macs.filter { mac in model.macs.contains { $0.id == mac.id } }
        if model.macs.isEmpty {
            message("Find your Mac",
                    "Open MacMeeter on it. Choose **Remote control** from the … menu there, then **Add a device**.")
        } else {
            message("Choose a Mac", "To add another, choose **Remote control** from the … menu there.")
        }
        if !model.macs.isEmpty {
            list(model.macs.map { mac in
                Row(id: mac.id, name: mac.mac.name, symbol: "desktopcomputer") { model.choose(mac) }
            })
            .padding(.top, 24)
        }
        list((new + again).map { mac in
            Row(id: mac.id, name: mac.name, symbol: "plus") { pairing.pair(with: mac) }
        })
        .padding(.top, 24)
        HStack(spacing: 10) {
            ProgressView()
            Text("Looking for Macs…")
        }
        .font(.subheadline).foregroundStyle(Palette.subdued)
        .padding(.top, 24)
    }

    private struct Row: Identifiable {
        let id: UUID
        let name: String
        let symbol: String
        let action: () -> Void
    }

    @ViewBuilder
    private func list(_ rows: [Row]) -> some View {
        if !rows.isEmpty {
            VStack(spacing: 0) {
                ForEach(rows) { row in
                    Button(action: row.action) {
                        HStack(spacing: 14) {
                            Image(systemName: row.symbol).font(.title3).foregroundStyle(Palette.teal).frame(width: 34)
                            Text(row.name).font(.body.weight(.medium)).multilineTextAlignment(.leading)
                            Spacer()
                            Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(Palette.subdued)
                        }
                        .padding(.horizontal, 16).padding(.vertical, 12).frame(minHeight: 58)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        if let mac = model.macs.first(where: { $0.id == row.id }), row.symbol != "plus" {
                            Button("Forget this Mac", systemImage: "trash", role: .destructive) { model.forget(mac) }
                        }
                    }
                    if row.id != rows.last?.id { Divider().padding(.leading, 64) }
                }
            }
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: 22))
        }
    }

    // MARK: Pairing

    @ViewBuilder
    private func compare(_ mac: String, _ code: String) -> some View {
        Text("Does your Mac show this code?").font(.title2.weight(.semibold)).multilineTextAlignment(.center)
        Text(code)
            .font(.system(size: 60, weight: .semibold, design: .rounded).monospacedDigit())
            .minimumScaleFactor(0.5).lineLimit(1)
            .foregroundStyle(Palette.teal).padding(.vertical, 14)
            .accessibilityLabel(code.map(String.init).joined(separator: " "))
        Text("If it does, choose **Allow** on \(mac). If the codes are different, choose **Don’t Allow**.")
            .foregroundStyle(Palette.subdued).multilineTextAlignment(.center)
    }

    @ViewBuilder
    private func failed(_ problem: PairingClient.Problem) -> some View {
        switch problem {
        case let .declined(mac): message("Not allowed", "\(mac) didn’t let this device in.")
        case let .lost(mac): message("Couldn’t connect", "\(mac) stopped answering. Try again from its Remote control.")
        case let .incompatible(mac): message("Update needed", "Update MacMeeter on \(mac) and on this device.")
        case .notAllowed: LocalNetworkHelp()
        }
    }

    private func message(_ title: String, _ text: LocalizedStringKey) -> some View {
        Message(title: title, text: text)
    }
}

/// A phone and a Mac, and how things are between them.
struct Artwork: View {
    var isWorking = false

    var body: some View {
        HStack(spacing: 26) {
            Image(systemName: UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone")
                .font(.system(size: 62, weight: .thin))
            if isWorking {
                Image(systemName: "waveform").font(.system(size: 30, weight: .bold)).foregroundStyle(Palette.teal)
                    .symbolEffect(.variableColor.iterative, options: .repeating)
            } else {
                Image(systemName: "exclamationmark.triangle").font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(Palette.warning)
            }
            Image(systemName: "macbook").font(.system(size: 84, weight: .thin))
        }
        .foregroundStyle(Palette.subdued)
        .accessibilityHidden(true)
    }
}

struct Message: View {
    let title: String
    let text: LocalizedStringKey

    var body: some View {
        VStack(spacing: 6) {
            Text(title).font(.title2.weight(.semibold))
            Text(text).foregroundStyle(Palette.subdued)
        }
        .multilineTextAlignment(.center)
        .accessibilityElement(children: .combine)
    }
}

struct LocalNetworkHelp: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(spacing: 20) {
            Message(title: "Allow the local network",
                    text: "MacMeeter needs it to find your Mac. Turn on **Local Network** in Settings.")
            PrimaryButton("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            }
            .controlSize(.large)
        }
    }
}
