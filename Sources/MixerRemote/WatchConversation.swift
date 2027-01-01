import Foundation
import Observation

/// The watch's side: asks its iPhone again and again while the mixer is on screen, and shows what it says.
@MainActor
@Observable
public final class WatchConversation {
    public enum State: Equatable, Sendable {
        /// What the store shows may be old.
        case connecting(mac: String?)
        case connected(mac: String)
        /// Something has to be done on the phone.
        case needsPhone
        /// The phone is off, too far away, or doesn't have the app.
        case noPhone
    }

    public private(set) var state = State.connecting(mac: nil)
    /// Levels from 0 to 1, by the id of a source or an output.
    public private(set) var meters: [String: Double] = [:]
    /// Whether the wrist is down. Then there is little to see, and no hurry.
    @ObservationIgnored public var isDimmed = false {
        didSet {
            guard oldValue != isDimmed, !isDemo else { return }
            hasMoved = true
            // Or the last ones would still be there when the wrist comes up.
            if !meters.isEmpty { meters = [:] }
            hurry()
        }
    }

    @ObservationIgnored public let store: MixerStore
    /// Takes a question to the phone, and brings the answer or nil if there is none.
    @ObservationIgnored private let ask: (WatchRequest) async -> WatchUpdate?
    /// How long to wait for an answer. Waking the phone's app takes a second or two. Longer than `WatchRequest.limit`,
    /// so that what the watch takes back is never done after all.
    @ObservationIgnored private let patience: Duration
    @ObservationIgnored private let isDemo: Bool
    @ObservationIgnored private var outbox: [RemoteMessage] = []
    /// When the user asked for the first of those.
    @ObservationIgnored private var oldest = Date.now
    @ObservationIgnored private var needsAll = true
    /// Whether the wrist has gone up or down since the last question.
    @ObservationIgnored private var hasMoved = false
    @ObservationIgnored private var talk: Task<Void, Never>?
    @ObservationIgnored private var pause: Task<Void, Never>?

    public init(patience: Duration = .seconds(8), ask: @escaping (WatchRequest) async -> WatchUpdate?) {
        store = MixerStore()
        self.ask = ask
        self.patience = patience
        isDemo = false
        store.onMeters = { [weak self] ids, frame in
            guard let self, !self.isDimmed else { return }
            self.meters = Dictionary(zip(ids, frame.levels.map(MeterFrame.position)), uniquingKeysWith: max)
        }
    }

    /// A made-up mix, with nobody to ask.
    public init(demo: RemoteMix) {
        store = MixerStore(demo: demo)
        ask = { _ in nil }
        patience = .zero
        isDemo = true
        state = .connected(mac: "Studio Mac")
        meters = Dictionary(uniqueKeysWithValues: demo.sources.map { ($0.id, $0.demoLevel(at: 1.2)) }
            + demo.outputs.map { ($0.id, demo.demoLevel(of: $0, at: 1.2)) })
    }

    public var macName: String? {
        switch state {
        case let .connected(mac): mac
        case let .connecting(mac): mac
        case .needsPhone, .noPhone: nil
        }
    }

    public var isConnected: Bool {
        if case .connected = state { true } else { false }
    }

    public func start() {
        guard talk == nil, !isDemo else { return }
        needsAll = true
        talk = Task { [weak self] in
            while !Task.isCancelled, let self {
                await self.exchange()
                await self.rest()
            }
        }
    }

    public func stop() {
        guard talk != nil else { return }
        talk?.cancel()
        talk = nil
        // Someone who puts their arm down after a mute counts on it. Nothing else is passed on any more, so it mustn't
        // look done.
        let last = WatchRequest(messages: outbox.filter(\.onlySilences), isLast: true, date: oldest)
        lose(.connecting(mac: macName))
        let ask = ask
        Task { _ = await ask(last) }
    }

    /// Ask now, because something about the phone has changed.
    public func hurry() {
        pause?.cancel()
    }

    /// Goes with the next question, which it brings forward.
    private func enqueue(_ message: RemoteMessage) {
        // Only the last level of a turn of the crown still matters. But one from before anything else stays there:
        // turned down and then unmuted mustn't become unmuted and then turned down.
        if let key = message.levelKey, outbox.last?.levelKey == key { outbox.removeLast() }
        if outbox.isEmpty { oldest = .now }
        outbox.append(message)
        pause?.cancel()
    }

    /// One question and its answer. There is never more than one on its way, so nothing arrives in the wrong order.
    private func exchange() async {
        hasMoved = false
        let request = WatchRequest(messages: outbox, needsAll: needsAll, wantsMeters: !isDimmed,
                                   date: outbox.isEmpty ? .now : oldest)
        outbox = []
        let update = await answer(to: request)
        guard !Task.isCancelled else { return }
        needsAll = update == nil
        if let update { receive(update) } else { lose(.noPhone) }
    }

    /// Nil if there is none in time. One that comes after that is dropped, and the next question asks for everything.
    private func answer(to request: WatchRequest) async -> WatchUpdate? {
        let (answers, continuation) = AsyncStream.makeStream(of: WatchUpdate?.self)
        let ask = ask
        Task { continuation.yield(await ask(request)) }
        let limit = Task {
            try? await Task.sleep(for: patience)
            if !Task.isCancelled { continuation.yield(nil) }
        }
        defer { limit.cancel() }
        for await answer in answers {
            return answer
        }
        return nil
    }

    private func rest() async {
        // If the wrist has moved since, the phone should know at once.
        guard outbox.isEmpty, !hasMoved, !Task.isCancelled else { return }
        let time: Duration = isDimmed ? .seconds(3) : isConnected ? .milliseconds(150) : .milliseconds(600)
        let pause = Task { _ = try? await Task.sleep(for: time) }
        self.pause = pause
        await pause.value
    }

    private func receive(_ update: WatchUpdate) {
        // Whatever the user has asked since may count on it.
        if update.startsOver { lose(state) }
        update.messages.forEach(store.receive)
        // Levels from before the wrist moved are old.
        if let meters = update.meters, !hasMoved { store.receive(meters) }
        switch update.status {
        case let .connected(mac) where store.mix != nil:
            if state != .connected(mac: mac) { state = .connected(mac: mac) }
            if store.send == nil { store.send = { [weak self] in self?.enqueue($0) } }
        case let .connected(mac), let .connecting(mac): lose(.connecting(mac: mac))
        case .needsPhone: lose(.needsPhone)
        }
    }

    private func lose(_ new: State) {
        if new != state { state = new }
        // Nothing asked from here on may wait for the next connection either.
        store.send = nil
        outbox = []
        if !meters.isEmpty { meters = [:] }
        store.disconnected()
    }
}

private extension RemoteMessage {
    var onlySilences: Bool {
        if case let .command(command, _, _) = self { command.onlySilences } else { false }
    }

    /// The slider this moves, if it does.
    var levelKey: RemoteLevel? {
        if case let .command(.setLevel(key, _), _, _) = self { key } else { nil }
    }
}
