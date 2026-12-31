import MixerRemote
import SwiftUI

extension EnvironmentValues {
    /// Asks the Mac for a change, meant for the mixer as this view shows it. See `RemotePlace`.
    @Entry var perform: (RemoteCommand) -> Void = { _ in }
}

extension View {
    /// Everything inside acts on this mix. When it becomes another one, whatever was being dragged or asked is over.
    func acting(on mix: RemoteMix, in store: MixerStore) -> some View {
        let place = mix.place
        return id(place).environment(\.perform) { store.perform($0, in: place) }
    }
}
