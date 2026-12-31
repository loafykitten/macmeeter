import MixerRemote
import SwiftUI

@main
struct PhoneApp: App {
    @UIApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        WindowGroup {
            RootView(model: delegate.model)
        }
    }
}

/// Lives through every window closing, because a watch can use the connection without one.
final class AppDelegate: NSObject, UIApplicationDelegate {
    let model = AppModel()
    private(set) lazy var relay = WatchRelay(model: model)

    func application(_: UIApplication,
                     didFinishLaunchingWithOptions _: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        relay.activate()
        let center = NotificationCenter.default
        // For the app, not one of its windows. An iPad can show several.
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.model.enterForeground() }
        }
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.model.enterForeground() }
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.model.enterBackground() }
        }
        return true
    }
}

enum Appearance: String, CaseIterable {
    case system = "System", light = "Light", dark = "Dark"

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

private struct RootView: View {
    let model: AppModel
    @AppStorage("appearance") private var appearance = Appearance.dark

    var body: some View {
        Group {
            if let session = model.session, !model.isChoosing {
                MixerScreen(session: session)
                    .id(session.id)
                    .environment(session.store)
                    .environment(\.meters, session.meters)
            } else {
                ConnectScreen()
            }
        }
        .environment(model)
        .preferredColorScheme(appearance.colorScheme)
        .tint(Palette.teal)
    }
}
