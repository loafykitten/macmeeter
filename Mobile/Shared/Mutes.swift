import MixerRemote
import SwiftUI

// A mute shows at once, but nobody may trust it before the Mac has answered.

extension MixerStore {
    /// For VoiceOver.
    func muteStatus(of id: String) -> String {
        unansweredMutes.contains(id) ? "Muting, waiting for your Mac" : "Muted"
    }
}

extension View {
    /// Pale until the Mac has answered the last mute or unmute of these sources and outputs. Usually that takes no
    /// time,
    /// so it only shows after a moment.
    func waitsForMute(of ids: Set<String>) -> some View {
        modifier(MuteWait(ids: ids))
    }

    /// For the button itself: also a tap on the finger or the wrist, once it is done.
    func feelsMute(of id: String) -> some View {
        modifier(MuteWait(ids: [id])).modifier(MuteTap(id: id))
    }
}

private struct MuteWait: ViewModifier {
    let ids: Set<String>
    @Environment(MixerStore.self) private var store

    func body(content: Content) -> some View {
        let isWaiting = !store.unansweredMutes.isDisjoint(with: ids)
        content.opacity(isWaiting ? 0.4 : 1)
            .animation(isWaiting ? .easeOut(duration: 0.15).delay(0.15) : .easeOut(duration: 0.1), value: isWaiting)
            .accessibilityValue(isWaiting ? "Waiting for your Mac" : "")
    }
}

private struct MuteTap: ViewModifier {
    struct Done: Equatable {
        let id: String
        let count: Int
    }

    let id: String
    @Environment(MixerStore.self) private var store

    func body(content: Content) -> some View {
        content.sensoryFeedback(trigger: Done(id: id, count: store.doneMutes[id] ?? 0)) { old, new in
            // The phone uses a button again when it shows another output, and then nothing has been done.
            old.id == new.id ? .impact(weight: .light) : nil
        }
    }
}
