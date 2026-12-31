import MixerRemote
import SwiftUI

/// Asks the Mac for a change, meant for the mixer as the view that asks showed it. See `RemotePlace`.
///
/// Not a closure, because SwiftUI can't tell whether two of those are the same. Every view that has one would redraw
/// with every change of the mix.
struct Perform: Equatable {
    fileprivate(set) var store: MixerStore?
    fileprivate(set) var place: RemotePlace?

    func callAsFunction(_ command: RemoteCommand) {
        if let store, let place { store.perform(command, in: place) }
    }

    static func == (one: Self, other: Self) -> Bool {
        one.store === other.store && one.place == other.place
    }
}

extension EnvironmentValues {
    @Entry var perform = Perform()
}

extension View {
    /// Pale while the Mac hasn't confirmed what this shows. Usually that takes no time, so it only shows after a
    /// moment.
    func waiting(_ isWaiting: Bool) -> some View {
        opacity(isWaiting ? 0.4 : 1)
            .animation(isWaiting ? .easeOut(duration: 0.15).delay(0.15) : .easeOut(duration: 0.1), value: isWaiting)
            .accessibilityValue(isWaiting ? "Waiting for your Mac" : "")
    }

    /// Everything inside acts on this mix. When it becomes another one, whatever was being dragged or asked is over.
    func acting(on mix: RemoteMix, in store: MixerStore) -> some View {
        let place = mix.place
        return id(place).acting(in: place, of: store)
    }

    /// Everything inside acts on the mixer as it was then, however long it stays.
    func acting(in place: RemotePlace, of store: MixerStore) -> some View {
        environment(\.perform, Perform(store: store, place: place))
    }
}
