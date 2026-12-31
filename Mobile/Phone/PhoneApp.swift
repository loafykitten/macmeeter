import MixerRemote
import SwiftUI

@main
struct PhoneApp: App {
    @State private var store = MixerStore(Launch.mix)

    var body: some Scene {
        WindowGroup {
            List(store.mix.sources) { source in
                Label { Text(source.name) } icon: { SourceIcon(source: source) }
            }
            .environment(store)
        }
    }
}
