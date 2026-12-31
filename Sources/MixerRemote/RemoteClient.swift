import Foundation
import Network
import Observation

/// Finds one paired Mac, connects to it, and keeps connecting whenever it goes away.
@MainActor
@Observable
public final class RemoteClient {
    public enum State: Equatable, Sendable {
        case stopped
        /// Not found yet, or found and not connected yet.
        case connecting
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
    @ObservationIgnored private var showsMeters = false

    public init(_ mac: PairedMac, store: MixerStore) {
        self.mac = mac
        self.store = store
        macName = mac.mac.name
        browser.onChange = { [weak self] in self?.found($0) }
        browser.onNotAllowed = { [weak self] in self?.state = .notAllowed }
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
        guard show != showsMeters else { return }
        showsMeters = show
        if state == .connected { channel?.send(RemoteMessage.showMeters(show)) }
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
        channel.start()
    }

    private func ended(_ end: RemoteChannel.End) {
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
        switch frame {
        case let .meters(meters): store.receive(meters)
        case let .message(data):
            // One from a newer Mac that this version doesn't know is skipped.
            guard let message = try? JSONDecoder().decode(MacMessage.self, from: data) else { return }
            if case let .welcome(version, name) = message { welcomed(version, name) }
            store.receive(message)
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
        failures = 0
        state = .connected
        store.send = { [weak self] in self?.channel?.send($0) }
        if showsMeters { channel?.send(RemoteMessage.showMeters(true)) }
    }
}
