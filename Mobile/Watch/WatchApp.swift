import MixerRemote
import SwiftUI

@main
struct WatchApp: App {
    @State private var link = WatchLink()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(link.conversation)
                .environment(link.conversation.store)
        }
        .onChange(of: phase, initial: true) {
            if phase == .active { link.conversation.start() } else if phase == .background { link.conversation.stop() }
        }
    }
}

private struct RootView: View {
    @Environment(WatchConversation.self) private var link
    @Environment(MixerStore.self) private var store
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    /// Set once the connection has been gone for a while.
    @State private var isLost = false

    var body: some View {
        Group {
            if let mix = store.mix, !isLost, link.state != .needsPhone {
                MixerScreen(mix: mix)
                    .disabled(!link.isConnected)
                    .opacity(link.isConnected ? 1 : 0.4)
                    .acting(on: mix, in: store)
            } else {
                StatusScreen(state: link.state)
            }
        }
        .onChange(of: isLuminanceReduced, initial: true) { link.isDimmed = isLuminanceReduced }
        .task(id: link.isConnected) {
            isLost = false
            guard !link.isConnected else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { isLost = true }
        }
    }
}

private struct StatusScreen: View {
    let state: WatchConversation.State

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                Image(systemName: symbol).font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(isWorking ? Palette.teal : Palette.warning)
                    .symbolEffect(.variableColor.iterative, options: .repeating, isActive: isWorking)
                    .frame(height: 44)
                Text(title).font(.headline)
                Text(text).font(.footnote).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.top, 14)
        }
    }

    private var isWorking: Bool {
        if case .connecting = state { true } else { false }
    }

    private var symbol: String {
        switch state {
        case .connecting, .connected: "waveform"
        case .needsPhone: "iphone"
        case .noPhone: "iphone.slash"
        }
    }

    private var title: String {
        switch state {
        case .connecting, .connected: "Connecting…"
        case .needsPhone: "Open your iPhone"
        case .noPhone: "Can’t reach your iPhone"
        }
    }

    private var text: String {
        switch state {
        case let .connecting(mac?), let .connected(mac): "Looking for \(mac)."
        case .connecting(nil): "Through your iPhone."
        case .needsPhone: "Connect MacMeeter to your Mac there first."
        case .noPhone: "It needs to be on and nearby, with MacMeeter on it."
        }
    }
}
