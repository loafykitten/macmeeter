import Foundation
import Network

/// How the Mac is found and spoken to on the local network.
public enum RemoteService {
    /// Paired devices connect here.
    public static let control = "_macmeeter._tcp"
    /// Only there while the Mac is waiting for a new device.
    public static let pairing = "_macmeeter-pair._tcp"
    /// Where the Mac says which one it is, because its name can change.
    static let identifierKey = "id"

    public static func advertisement(name: String, id: UUID, type: String) -> NWListener.Service {
        var record = NWTXTRecord()
        record[identifierKey] = id.uuidString
        return NWListener.Service(name: name, type: type, txtRecord: record)
    }

    /// Encrypted with keys both sides already have, so there is no certificate to trust. Someone without one can't
    /// connect, and doesn't get far enough to say anything.
    public static func parameters(keys: [(id: UUID, key: Data)]) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        for (id, key) in keys {
            sec_protocol_options_add_pre_shared_key(options, key.dispatchData, Data(id.uuidString.utf8).dispatchData)
        }
        // The first makes fresh keys for each connection, so a stolen one can't open what was recorded before.
        for suite: UInt16 in [0xCCAC, 0x00A8] {
            // TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256, TLS_PSK_WITH_AES_128_GCM_SHA256
            if let suite = tls_ciphersuite_t(rawValue: suite) {
                sec_protocol_options_append_tls_ciphersuite(options, suite)
            }
        }
        // Apple supports keys like these in this version only.
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        return parameters(tls: tls)
    }

    /// For pairing, which brings its own protection.
    public static var pairingParameters: NWParameters {
        parameters(tls: nil)
    }

    private static func parameters(tls: NWProtocolTLS.Options?) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        // A slider's steps are tiny, and waiting to fill a packet would make them lag.
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 3
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3
        tcp.connectionTimeout = 5
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.serviceClass = .responsiveData
        // Only the local network.
        parameters.prohibitedInterfaceTypes = [.cellular]
        return parameters
    }
}

/// One connection, and the frames that travel over it.
@MainActor
public final class RemoteChannel {
    public enum End: Equatable, Sendable {
        /// Closed, or lost.
        case closed
        /// The Mac doesn't know this device's key.
        case unknownKey
        /// The user has kept the app off the local network.
        case notAllowed
    }

    public var onReady: (() -> Void)?
    public var onFrame: ((Frame) -> Void)?
    /// Called once, unless this side closed it.
    public var onEnd: ((End) -> Void)?
    /// Called when everything sent so far is on its way.
    public var onIdle: (() -> Void)?
    /// How much is still waiting to go. Skip what can be skipped until it is 0.
    public private(set) var unsent = 0

    private let connection: NWConnection
    private var reader: FrameReader
    private var wasReady = false
    private var isOver = false

    public init(_ connection: NWConnection, limit: Int = Frame.limit) {
        self.connection = connection
        reader = FrameReader(limit: limit)
    }

    public func start() {
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated { self?.changed(state) }
        }
        connection.start(queue: .main)
        receive()
    }

    public func send(_ frame: Frame) {
        guard !isOver else { return }
        unsent += 1
        connection.send(content: frame.data, completion: .contentProcessed { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.unsent -= 1
                if self.unsent == 0, !self.isOver { self.onIdle?() }
            }
        })
    }

    public func send(_ message: some Encodable) {
        if let frame = try? Frame(message) { send(frame) }
    }

    /// Finish sending, then close. `onEnd` isn't called. What can't be sent within a second never is, because this side
    /// has already taken it back.
    public func close() {
        guard !isOver else { return }
        isOver = true
        let connection = connection
        // Nothing can be sent before then, and waiting for it would keep a silent stranger connected.
        guard wasReady else { return connection.cancel() }
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { connection.forceCancel() }
    }

    /// Close at once, along with whatever is still on its way. A plain `cancel` would go on trying to deliver it.
    public func drop() {
        isOver = true
        connection.forceCancel()
    }

    private func changed(_ state: NWConnection.State) {
        switch state {
        case .ready:
            wasReady = true
            if !isOver { onReady?() }
        // Waiting for the network to improve would leave the user looking at a mixer that does nothing.
        case let .waiting(error), let .failed(error): end(reason(for: error))
        case .cancelled: end(.closed)
        default: break
        }
    }

    private func reason(for error: NWError) -> End {
        switch error {
        case .tls(errSSLUnknownPSKIdentity) where !wasReady, .tls(errSSLPeerBadRecordMac) where !wasReady: .unknownKey
        case _ where error.isNotAllowed: .notAllowed
        default: .closed
        }
    }

    private func receive() {
        connection
            .receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, isComplete, error in
                MainActor.assumeIsolated {
                    guard let self, !self.isOver else { return }
                    if let data { self.received(data) }
                    if let error {
                        self.end(self.reason(for: error))
                    } else if isComplete {
                        self.end(.closed)
                    } else if !self.isOver {
                        self.receive()
                    }
                }
            }
    }

    private func received(_ data: Data) {
        reader.append(data)
        do {
            while !isOver, let frame = try reader.next() {
                onFrame?(frame)
            }
        } catch {
            end(.closed)
        }
    }

    private func end(_ end: End) {
        guard !isOver else { return }
        drop()
        onEnd?(end)
    }
}

public extension NWError {
    /// Whether the user has kept this app off the local network.
    var isNotAllowed: Bool {
        if case .dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied)) = self { true } else { false }
    }
}

private extension Data {
    var dispatchData: dispatch_data_t {
        withUnsafeBytes { DispatchData(bytes: $0) } as dispatch_data_t
    }
}
