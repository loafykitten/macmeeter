import Foundation
import Network
import Observation

/// Finds one paired Mac, connects to it, and keeps connecting whenever it goes away.
@MainActor
@Observable
public final class RemoteClient {
    public enum State: Equatable, Sendable {
        case stopped
        /// Not found yet, or found and not connected yet. What the store shows may be old.
        case connecting
        /// The Mac has said how its mixer is now, and can be told to change it.
        case connected
        /// The Mac has removed this device, so they have to pair again.
        case forgotten
        /// One of them is too old for the other.
        case incompatible(macIsOlder: Bool)
        /// The user has kept the app off the local network.
        case notAllowed
    }

    public private(set) var state = State.stopped
    /// The Mac's name now, which may not be what it was when they paired.
    public private(set) var macName: String

    @ObservationIgnored public let mac: PairedMac
    @ObservationIgnored private let store: MixerStore
    @ObservationIgnored private let browser = RemoteBrowser(type: RemoteService.control)
    @ObservationIgnored private var endpoint: NWEndpoint?
    @ObservationIgnored private var channel: RemoteChannel?
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var failures = 0
    /// Since when the Mac should send levels. Nil while it shouldn't.
    @ObservationIgnored private var metersSince: ContinuousClock.Instant?
    @ObservationIgnored private var lastHeard = ContinuousClock.now
    /// When the Mac's clock was at 0.
    @ObservationIgnored private var macStart: ContinuousClock.Instant?
    @ObservationIgnored private var watchdog: Task<Void, Never>?

    public init(_ mac: PairedMac, store: MixerStore) {
        self.mac = mac
        self.store = store
        macName = mac.mac.name
        browser.onChange = { [weak self] in self?.found($0) }
        browser.onAllowed = { [weak self] isAllowed in
            guard let self, isAllowed == (self.state == .notAllowed) else { return }
            self.state = isAllowed ? .connecting : .notAllowed
        }
    }

    public func start() {
        guard state == .stopped else { return }
        state = .connecting
        browser.start()
    }

    /// For tests, which don't advertise anything.
    func start(at endpoint: NWEndpoint) {
        state = .connecting
        self.endpoint = endpoint
        connect()
    }

    public func stop() {
        browser.stop()
        retry?.cancel()
        watchdog?.cancel()
        channel?.close()
        channel = nil
        endpoint = nil
        failures = 0
        state = .stopped
        store.send = nil
        store.disconnected()
    }

    /// Look again from the start, now.
    public func tryAgain() {
        stop()
        start()
    }

    /// Whether the Mac should send levels. Turn it off when none are on screen.
    public func showMeters(_ show: Bool) {
        guard show != (metersSince != nil) else { return }
        metersSince = show ? .now : nil
        if state == .connected { send(.showMeters(show)) }
    }

    /// Since when the Mac has said nothing though it should have. Nil while nothing is expected of it.
    private var quietSince: ContinuousClock.Instant? {
        [metersSince, store.waitingSince].compactMap(\.self).min().map { max($0, lastHeard) }
    }

    private func send(_ message: RemoteMessage) {
        guard let macStart else { return }
        // The watchdog may have been counting for a while.
        let end = (quietSince ?? .now) + .seconds(TimedMessage.patience)
        channel?.send(TimedMessage(message, expires: (end - macStart) / .seconds(1)))
    }

    // MARK: Connecting

    private func found(_ macs: [RemoteBrowser.Found]) {
        guard let found = macs.first(where: { $0.id == mac.id }) else {
            endpoint = nil
            return
        }
        macName = found.name
        guard found.endpoint != endpoint || channel == nil else { return }
        endpoint = found.endpoint
        if channel == nil, state != .forgotten { connect() }
    }

    private func connect() {
        guard let endpoint, channel == nil else { return }
        retry?.cancel()
        let parameters = RemoteService.parameters(keys: [(mac.phone, mac.key)])
        let channel = RemoteChannel(NWConnection(to: endpoint, using: parameters))
        let hello = RemoteMessage.hello(version: remoteProtocolVersion, device: mac.phone)
        channel.onReady = { [weak channel] in channel?.send(hello) }
        channel.onFrame = { [weak self] in self?.receive($0) }
        channel.onEnd = { [weak self] in self?.ended($0) }
        self.channel = channel
        macStart = nil
        lastHeard = .now
        channel.start()
        watch(channel)
    }

    /// Give up on a Mac that has gone quiet, though the network may take a while to say so. Levels arrive all the time
    /// while they are on screen, every command is answered, and a new connection starts with the mix.
    private func watch(_ channel: RemoteChannel) {
        watchdog?.cancel()
        watchdog = Task { [weak self, weak channel] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, let channel, self.channel === channel else { return }
                let isConnected = self.state == .connected
                guard let since = isConnected ? self.quietSince : self.lastHeard,
                      ContinuousClock.now - since > .seconds(isConnected ? TimedMessage.patience : 6)
                else { continue }
                channel.drop()
                return self.ended(.closed)
            }
        }
    }

    private func ended(_ end: RemoteChannel.End) {
        watchdog?.cancel()
        channel = nil
        store.send = nil
        store.disconnected()
        switch end {
        case .unknownKey: state = .forgotten
        case .notAllowed: state = .notAllowed
        case .closed:
            if case .incompatible = state { return }
            state = .connecting
            // Soon at first, then every few seconds. A Mac that comes back announces itself, which doesn't wait.
            let delay = min(5, 0.3 * pow(2, Double(failures)))
            failures += 1
            retry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                if !Task.isCancelled { self?.connect() }
            }
        }
    }

    private func receive(_ frame: Frame) {
        lastHeard = .now
        switch frame {
        case let .meters(meters): store.receive(meters)
        case let .message(data):
            // One from a newer Mac that this version doesn't know is skipped.
            guard let message = try? JSONDecoder().decode(MacMessage.self, from: data) else { return }
            store.receive(message)
            switch message {
            case let .welcome(version, name, time):
                macStart = .now - .seconds(time)
                welcomed(version, name)
            // Until now everything on screen was from before, and nobody may act on that.
            case .mix where state == .connecting: ready()
            case .removed:
                channel?.close()
                ended(.unknownKey)
            default: break
            }
        }
    }

    private func welcomed(_ version: Int, _ name: String) {
        macName = name
        guard version == remoteProtocolVersion else {
            state = .incompatible(macIsOlder: version < remoteProtocolVersion)
            channel?.close()
            channel = nil
            return
        }
    }

    private func ready() {
        failures = 0
        state = .connected
        store.send = { [weak self] in self?.send($0) }
        if metersSince != nil { send(.showMeters(true)) }
    }
}
