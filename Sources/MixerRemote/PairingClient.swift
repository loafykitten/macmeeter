import Foundation
import Network
import Observation

/// The phone's side of meeting a new Mac: shows the ones that are waiting for a device, and pairs with one.
@MainActor
@Observable
public final class PairingClient {
    public enum State: Equatable, Sendable {
        /// Choosing a Mac.
        case choosing
        case contacting(String)
        /// The user is comparing codes. The Mac asks them to allow it.
        case comparing(mac: String, code: String)
        case failed(Problem)
        case paired(PairedMac)
    }

    public enum Problem: Equatable, Sendable {
        case declined(mac: String)
        case lost(mac: String)
        case incompatible(mac: String)
        /// The user has kept the app off the local network.
        case notAllowed
    }

    public struct Mac: Identifiable, Equatable, Sendable {
        public let id: UUID
        public let name: String
        let endpoint: NWEndpoint
    }

    public private(set) var macs: [Mac] = []
    public private(set) var state = State.choosing

    @ObservationIgnored private let deviceName: String
    @ObservationIgnored private let browser = RemoteBrowser(type: RemoteService.pairing)
    @ObservationIgnored private var channel: RemoteChannel?
    @ObservationIgnored private var pairing: PhonePairing?

    /// `deviceName` is what the Mac calls this device.
    public init(deviceName: String) {
        self.deviceName = deviceName
        browser.onChange = { [weak self] found in
            self?.macs = found.map { Mac(id: $0.id, name: $0.name, endpoint: $0.endpoint) }
        }
        browser.onAllowed = { [weak self] isAllowed in
            guard let self, isAllowed == (self.state == .failed(.notAllowed)) else { return }
            self.state = isAllowed ? .choosing : .failed(.notAllowed)
        }
    }

    public func start() {
        browser.start()
    }

    public func stop() {
        browser.stop()
        cancel()
    }

    /// Go back to choosing.
    public func cancel() {
        channel?.close()
        channel = nil
        pairing = nil
        state = .choosing
    }

    public func pair(with mac: Mac) {
        pair(at: mac.endpoint, name: mac.name)
    }

    func pair(at endpoint: NWEndpoint, name: String) {
        cancel()
        state = .contacting(name)
        // A new identity each time, so nobody can follow this device from one Mac to another.
        let pairing = PhonePairing(phone: PairedName(id: UUID(), name: deviceName))
        self.pairing = pairing
        let channel = RemoteChannel(NWConnection(to: endpoint, using: RemoteService.pairingParameters),
                                    limit: Frame.pairingLimit)
        channel.onReady = { [weak channel] in channel?.send(pairing.request) }
        channel.onFrame = { [weak self] in self?.receive($0, from: name) }
        channel.onEnd = { [weak self] end in
            self?.finish(.failed(end == .notAllowed ? .notAllowed : .lost(mac: name)))
        }
        self.channel = channel
        channel.start()
    }

    private func receive(_ frame: Frame, from name: String) {
        guard case let .message(data) = frame, var pairing else { return }
        do {
            let reply = try pairing.receive(JSONDecoder().decode(PairingMessage.self, from: data))
            self.pairing = pairing
            if let reply { channel?.send(reply) }
            if let mac = pairing.pairedMac {
                finish(.paired(mac))
            } else if let secret = pairing.secret {
                state = .comparing(mac: pairing.macName ?? name, code: secret.spacedCode)
            }
        } catch PairingFailure.declined {
            finish(.failed(.declined(mac: name)))
        } catch PairingFailure.unsupported {
            finish(.failed(.incompatible(mac: name)))
        } catch {
            finish(.failed(.lost(mac: name)))
        }
    }

    private func finish(_ state: State) {
        channel?.close()
        channel = nil
        pairing = nil
        self.state = state
    }
}
