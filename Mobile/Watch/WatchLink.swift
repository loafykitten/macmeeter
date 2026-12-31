import MixerRemote
import Observation
import WatchConnectivity

/// The watch's side of the connection, through the iPhone.
@Observable
final class WatchLink: NSObject {
    enum State: Equatable {
        case connecting(mac: String?)
        case connected(mac: String)
        /// Something has to be done on the phone.
        case needsPhone
        /// The phone is off, too far away, or doesn't have the app.
        case noPhone
    }

    private(set) var state = State.connecting(mac: nil)
    /// Levels from 0 to 1, by the id of a source or an output.
    private(set) var meters: [String: Double] = [:]
    /// Whether the wrist is down. Then there is little to see, and no hurry.
    @ObservationIgnored var isDimmed = false

    @ObservationIgnored let store: MixerStore
    @ObservationIgnored private var outbox: [RemoteMessage] = []
    @ObservationIgnored private var needsAll = true
    @ObservationIgnored private var conversation: Task<Void, Never>?
    @ObservationIgnored private var pause: Task<Void, Never>?

    override init() {
        #if DEBUG
            store = MixerStore(demo: Launch.demo)
        #else
            store = MixerStore()
        #endif
        super.init()
        if store.mix != nil {
            showDemo()
            return
        }
        store.send = { [weak self] in self?.enqueue($0) }
        store.onMeters = { [weak self] ids, frame in
            self?.meters = Dictionary(zip(ids, frame.levels.map(MeterFrame.position)), uniquingKeysWith: max)
        }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// For pictures.
    private func showDemo() {
        state = .connected(mac: "Studio Mac")
        guard let mix = store.latest else { return }
        meters = Dictionary(uniqueKeysWithValues: mix.sources.map { ($0.id, $0.demoLevel(at: 1.2)) }
            + mix.outputs.map { ($0.id, mix.demoLevel(of: $0, at: 1.2)) })
    }

    func start() {
        guard conversation == nil, store.send != nil else { return }
        needsAll = true
        conversation = Task { [weak self] in
            while !Task.isCancelled, let self {
                await self.exchange()
                await self.rest()
            }
        }
    }

    func stop() {
        guard conversation != nil else { return }
        conversation?.cancel()
        conversation = nil
        // Whatever hasn't been passed on never will be, so it mustn't look done.
        lose(.connecting(mac: macName))
        Task { _ = await Self.ask(WatchRequest(isLast: true)) }
    }

    /// Goes with the next question, which it brings forward.
    private func enqueue(_ message: RemoteMessage) {
        // Only the last level of a turn of the crown still matters.
        if case let .command(.setLevel(key, _), _, _) = message {
            outbox.removeAll { if case .command(.setLevel(key, _), _, _) = $0 { true } else { false } }
        }
        outbox.append(message)
        pause?.cancel()
    }

    var macName: String? {
        switch state {
        case let .connected(mac): mac
        case let .connecting(mac): mac
        case .needsPhone, .noPhone: nil
        }
    }

    // MARK: Asking

    /// One question and its answer. There is never more than one on its way, so nothing arrives in the wrong order.
    private func exchange() async {
        let request = WatchRequest(messages: outbox, needsAll: needsAll)
        outbox = []
        let update = await Self.ask(request)
        guard !Task.isCancelled else { return }
        if let update { receive(update) } else { lose(.noPhone) }
        needsAll = update == nil
    }

    private func rest() async {
        guard outbox.isEmpty, !Task.isCancelled else { return }
        let isConnected = if case .connected = state { true } else { false }
        let time: Duration = isDimmed ? .seconds(3) : isConnected ? .milliseconds(150) : .milliseconds(600)
        let pause = Task { _ = try? await Task.sleep(for: time) }
        self.pause = pause
        await pause.value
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

    private func receive(_ update: WatchUpdate) {
        update.messages.forEach(store.receive)
        if let meters = update.meters { store.receive(meters) }
        switch update.status {
        case let .connected(mac): if state != .connected(mac: mac) { state = .connected(mac: mac) }
        case let .connecting(mac): lose(.connecting(mac: mac))
        case .needsPhone: lose(.needsPhone)
        }
    }

    private func lose(_ new: State) {
        guard new != state else { return }
        state = new
        outbox = []
        meters = [:]
        store.disconnected()
    }
}

extension WatchLink: WCSessionDelegate {
    nonisolated func session(_: WCSession, activationDidCompleteWith _: WCSessionActivationState, error _: Error?) {
        DispatchQueue.main.async { self.pause?.cancel() }
    }

    nonisolated func sessionReachabilityDidChange(_: WCSession) {
        DispatchQueue.main.async { self.pause?.cancel() }
    }
}
