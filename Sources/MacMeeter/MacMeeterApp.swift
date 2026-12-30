import SwiftUI

@main
struct MacMeeterApp: App {
    var body: some Scene {
        Window("MacMeeter", id: "mixer") {
            MixerView()
        }
        .defaultSize(width: 1040, height: 646)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified)
        .commands { CommandGroup(replacing: .newItem) {} }
    }
}
