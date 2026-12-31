import MixerRemote
import SwiftUI

@main
struct WatchApp: App {
    @State private var store = MixerStore(Launch.mix)

    var body: some Scene {
        WindowGroup {
            List(store.mix.outputs) { output in
                Label(output.name, systemImage: output.symbol).foregroundStyle(output.color)
            }
            .environment(store)
        }
    }
}
