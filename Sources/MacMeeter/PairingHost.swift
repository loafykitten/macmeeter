import Foundation
import MixerRemote
import Network
import Observation

/// Meets one new device, while the user has asked for one and is looking.
@MainActor
@Observable
final class PairingHost {
    enum State: Equatable {
        case waiting
        /// The user is comparing codes.
        case comparing(name: String, code: String)
        case paired(name: String)
    }

    /// Nil unless the user is adding a device.
    private(set) var state: State?
    /// Why devices can't find this Mac, if they can't.
    private(set) var problem: String?

    /// Takes a device the user has allowed, and returns what it is called from now on.
    @ObservationIgnored var onPaired: ((PairedDevice) -> String)?
    @ObservationIgnored private let mac: PairedName
    @ObservationIgnored private let makeListener: () -> NWListener?
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var channel: RemoteChannel?
    @ObservationIgnored private var exchange: MacPairing?

    init(mac: PairedName, makeListener: @escaping () -> NWListener?) {
        self.mac = mac
        self.makeListener = makeListener
    }

    var port: NWEndpoint.Port? {
        listener?.port
    }

    func start() {
        guard listener == nil else { return }
        state = .waiting
        listen()
    }

    func stop() {
        stopListening()
        dropChannel(saying: exchange == nil ? nil : .declined)
        state = nil
        problem = nil
    }

    private func stopListening() {
        retry?.cancel()
        listener?.cancel()
        listener = nil
    }

    private func listen() {
        guard let new = makeListener() else { return failed(nil) }
        new.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated { self?.meet(connection) }
        }
        new.stateUpdateHandler = { [weak self, weak new] state in
            MainActor.assumeIsolated {
                guard let self, let new, self.listener === new else { return }
                switch state {
                case .ready: self.problem = nil
                case let .waiting(error): self.problem = RemoteControl.explanation(of: error)
                case let .failed(error): self.failed(error)
                default: break
                }
            }
        }
        listener = new
        new.start(queue: .main)
    }

    /// Keep trying for as long as the user is waiting.
    private func failed(_ error: NWError?) {
        stopListening()
        problem = RemoteControl.explanation(of: error)
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if let self, !Task.isCancelled, self.state != nil { self.listen() }
        }
    }

    /// One at a time, so the code on screen can only belong to one device.
    private func meet(_ connection: NWConnection) {
        guard state == .waiting, channel == nil else { return connection.cancel() }
        exchange = MacPairing(mac: mac)
        let channel = RemoteChannel(connection, limit: Frame.pairingLimit)
        channel.onFrame = { [weak self] in self?.receive($0) }
        channel.onEnd = { [weak self] _ in self?.ended() }
        self.channel = channel
        channel.start()
        // Someone who connects and says nothing mustn't keep others out.
        Task { [weak self, weak channel] in
            try? await Task.sleep(for: .seconds(10))
            if let self, let channel, self.channel === channel, self.state == .waiting { self.refuse() }
        }
    }

    private func receive(_ frame: Frame) {
        guard case let .message(data) = frame, var exchange else { return }
        do {
            let reply = try exchange.receive(JSONDecoder().decode(PairingMessage.self, from: data))
            self.exchange = exchange
            if let reply { channel?.send(reply) }
            if let phone = exchange.phone, let secret = exchange.secret {
                state = .comparing(name: phone.name, code: secret.spacedCode)
            }
        } catch PairingFailure.unsupported {
            dropChannel(saying: .unsupported)
        } catch {
            refuse()
        }
    }

    private func ended() {
        channel = nil
        exchange = nil
        if case .comparing = state { state = .waiting }
    }

    func allow() {
        guard case .comparing = state, let (device, reply) = exchange?.accept(), let onPaired else { return }
        let name = onPaired(device)
        dropChannel(saying: reply)
        stopListening()
        state = .paired(name: name)
    }

    func refuse() {
        dropChannel(saying: .declined)
        if state != nil { state = .waiting }
    }

    private func dropChannel(saying last: PairingMessage?) {
        if let last { channel?.send(last) }
        channel?.close()
        channel = nil
        exchange = nil
    }
}
