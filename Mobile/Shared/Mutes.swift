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
    /// Pale until the Mac has answered the last mute or unmute of a source or an output. Usually that takes no time, so
    /// it only shows after a moment.
    func waitsForMute(of id: String) -> some View {
        modifier(MuteWait(id: id))
    }

    /// For the button itself: also a tap on the finger or the wrist, once it is done.
    func feelsMute(of id: String, isMuted: Bool) -> some View {
        modifier(MuteWait(id: id)).modifier(MuteTap(id: id, isMuted: isMuted))
    }
}

private struct MuteWait: ViewModifier {
    let id: String
    @Environment(MixerStore.self) private var store

    func body(content: Content) -> some View {
        let isWaiting = store.unansweredMutes.contains(id)
        content.opacity(isWaiting ? 0.4 : 1)
            .animation(isWaiting ? .easeOut(duration: 0.15).delay(0.15) : .easeOut(duration: 0.1), value: isWaiting)
    }
}

private struct MuteTap: ViewModifier {
    struct State: Equatable {
        let isMuted, isWaiting: Bool
    }

    let id: String
    let isMuted: Bool
    @Environment(MixerStore.self) private var store

    func body(content: Content) -> some View {
        let state = State(isMuted: isMuted, isWaiting: store.unansweredMutes.contains(id))
        content.accessibilityValue(state.isWaiting ? "Waiting for your Mac" : "")
            // If it was refused or lost, it also goes back to what it was.
            .sensoryFeedback(.impact(weight: .light), trigger: state) { old, new in
                old.isWaiting && !new.isWaiting && old.isMuted == new.isMuted
            }
    }
}
