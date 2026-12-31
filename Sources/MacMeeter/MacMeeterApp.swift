import AppKit
import SwiftUI

@main
struct MacMeeterApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        Window("MacMeeter", id: "mixer") {
            MixerView(model: delegate.model, remote: delegate.remote)
        }
        .defaultSize(width: 1040, height: 646)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified)
        .commands { CommandGroup(replacing: .newItem) {} }

        MenuBarExtra {
            StatusMenu(model: delegate.model)
        } label: {
            Image(systemName: delegate.model.isMixing ? "slider.vertical.3" : "pause")
                .accessibilityLabel(delegate.model.isMixing ? "MacMeeter, mixing" : "MacMeeter, stopped")
        }
    }
}

/// The mixer keeps running when its window closes, so it needs a way back and a way out.
private struct StatusMenu: View {
    let model: MixerModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(model.isMixing ? "Mixing “\(model.profiles.current.name)”" : "Stopped. Apps play normally.")
        Divider()
        Button("Open MacMeeter") {
            openWindow(id: "mixer")
            NSApp.activate()
        }
        Button(model.isMixing ? "Stop mixing" : "Start mixing") { model.setMixing(!model.isMixing) }
        if model.profiles.items.count > 1 {
            Picker("Profile", selection: Binding(
                get: { model.profiles.selected },
                set: { model.profiles.select($0) }
            )) {
                ForEach(model.profiles.items) { Text($0.name).tag($0.id) }
            }
        }
        Divider()
        Button("Quit MacMeeter") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// `--demo` shows the mixer with made-up apps and no audio, and keeps its own settings.
    private static let isDemo = CommandLine.arguments.contains("--demo")

    private let defaults = isDemo ? UserDefaults(suiteName: "MacMeeter.demo") ?? .standard : .standard
    private(set) lazy var model = makeModel()
    private(set) lazy var remote = RemoteControl(model: model, defaults: defaults)

    private func makeModel() -> MixerModel {
        let model = MixerModel(store: ProfileStore(defaults: defaults), demo: Self.isDemo)
        if !Self.isDemo { model.startLiveAudio() }
        return model
    }

    func applicationDidFinishLaunching(_: Notification) {
        model.watch()
        // Remotes work without the window ever opening.
        _ = remote
    }

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
        false
    }

    func applicationDidBecomeActive(_: Notification) {
        model.refreshDevices()
        model.refreshApps()
    }

    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        let key = "skipQuitWarning"
        // Never hold up logging out, restarting or shutting down.
        let isSystemQuit = NSAppleEventManager.shared().currentAppleEvent?
            .attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) != nil
        guard model.quittingChangesPlayback, !isSystemQuit, !UserDefaults.standard.bool(forKey: key) else {
            return .terminateNow
        }
        let alert = NSAlert()
        alert.messageText = "Quit MacMeeter?"
        alert.informativeText = "Your added apps go back to their own volume and output right away, "
            + "which may be louder. Close the window instead to keep mixing."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        alert.showsSuppressionButton = true
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        if alert.suppressionButton?.state == .on { UserDefaults.standard.set(true, forKey: key) }
        return .terminateNow
    }

    func applicationWillTerminate(_: Notification) {
        remote.shutDown()
        model.shutDown()
    }
}
