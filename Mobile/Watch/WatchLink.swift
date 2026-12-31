import MixerRemote
import WatchConnectivity

/// Carries the watch's questions to its iPhone.
final class WatchLink: NSObject {
    private(set) lazy var conversation = makeConversation()

    private func makeConversation() -> WatchConversation {
        if let mix = Launch.demo { return WatchConversation(demo: mix) }
        WCSession.default.delegate = self
        WCSession.default.activate()
        return WatchConversation(ask: Self.ask)
    }

    /// Nil if the phone can't be reached.
    private static func ask(_ request: WatchRequest) async -> WatchUpdate? {
        guard WCSession.default.activationState == .activated, let data = WatchCoder.encode(request) else { return nil }
        let answer: Data? = await withCheckedContinuation { continuation in
            // Both are called on a thread of their own, and only one of them.
            WCSession.default.sendMessageData(data) { @Sendable answer in
                continuation.resume(returning: answer)
            } errorHandler: { @Sendable _ in
                continuation.resume(returning: nil)
            }
        }
        return answer.flatMap { WatchCoder.decode(WatchUpdate.self, from: $0) }
    }
}

extension WatchLink: WCSessionDelegate {
    nonisolated func session(_: WCSession, activationDidCompleteWith _: WCSessionActivationState, error _: Error?) {
        DispatchQueue.main.async { self.conversation.hurry() }
    }

    nonisolated func sessionReachabilityDidChange(_: WCSession) {
        DispatchQueue.main.async { self.conversation.hurry() }
    }
}
