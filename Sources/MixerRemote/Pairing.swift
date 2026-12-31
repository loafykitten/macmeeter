import CryptoKit
import Foundation

// How a phone and a Mac that have never met come to share a key, over a network anyone may be listening to or
// tampering with.
//
// Both make a one-time key pair and swap the public halves. Someone in between could swap in their own, so both also
// show six digits made from everything that was exchanged, and the user checks they match. Neither side can steer the
// digits: the Mac commits to its random number before it sees the phone's, and shows it only afterwards. So an
// impostor has one guess in a million, and the user has to say yes on the Mac. Bluetooth pairs headphones the same way.

/// Everything the two say to each other while pairing.
public enum PairingMessage: Codable, Equatable, Sendable {
    /// Phone: here is who I am and my public key.
    case request(version: Int, device: PairedName, key: Data)
    /// Mac: here is who I am, my public key, and a promise of the number I will reveal.
    case offer(mac: PairedName, key: Data, commitment: Data)
    case phoneNumber(Data)
    case macNumber(Data)
    /// Mac: the user allowed it. The proof shows that we have the same key.
    case accepted(proof: Data)
    case declined
    /// Mac: it speaks another version.
    case unsupported
}

/// A name for the user to see, and an identifier that stays the same if it changes.
public struct PairedName: Codable, Hashable, Sendable {
    /// The most characters a name has.
    public static let limit = 40

    public let id: UUID
    public var name: String

    public init(id: UUID, name: String) {
        self.id = id
        self.name = name.cleanedForDisplay
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // It comes from a stranger, and is shown next to a button that lets them in.
        try self.init(id: container.decode(UUID.self, forKey: .id), name: container.decode(String.self, forKey: .name))
    }
}

/// What the exchange produces.
public struct PairingSecret: Equatable, Sendable {
    /// Six digits, the same on both sides unless someone is in between.
    public let code: String
    public let key: Data

    static func make(ownKey: Curve25519.KeyAgreement.PrivateKey, otherKey: Data, transcript: Data, phoneNumber: Data,
                     macNumber: Data) throws -> Self {
        let other = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: otherKey)
        let shared = try ownKey.sharedSecretFromKeyAgreement(with: other)
        let numbers = phoneNumber + macNumber
        let key = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: numbers,
                                                 sharedInfo: Data("MacMeeter key".utf8) + transcript,
                                                 outputByteCount: 32)
        let digest = SHA256.hash(data: Data("MacMeeter code".utf8) + transcript + numbers)
        let number = digest.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } % 1_000_000
        return Self(code: String(format: "%06d", number), key: key.withUnsafeBytes { Data($0) })
    }

    var proof: Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data("MacMeeter accepted".utf8), using: SymmetricKey(data: key)))
    }

    /// The code in two halves, which are easier to compare.
    public var spacedCode: String {
        code.prefix(3) + " " + code.suffix(3)
    }
}

public enum PairingFailure: Error, Equatable, Sendable {
    /// The other side broke the rules, or someone is in between.
    case mismatch
    case declined
    case unsupported
}

private let numberLength = 16

/// Fixed-length digests, so no two exchanges can read the same.
private func transcript(phone: PairedName, phoneKey: Data, mac: PairedName, macKey: Data) -> Data {
    [Data("\(remoteProtocolVersion)".utf8), Data(phone.id.uuidString.utf8), Data(phone.name.utf8), phoneKey,
     Data(mac.id.uuidString.utf8), Data(mac.name.utf8), macKey]
        .reduce(Data()) { $0 + SHA256.hash(data: $1) }
}

private func commitment(to number: Data, _ transcript: Data) -> Data {
    Data(SHA256.hash(data: Data("MacMeeter commitment".utf8) + transcript + number))
}

private func randomNumber() -> Data {
    var generator = SystemRandomNumberGenerator()
    return Data((0 ..< numberLength).map { _ in UInt8.random(in: 0 ... 255, using: &generator) })
}

/// The phone's side. Feed it what the Mac says, and send what it returns.
public struct PhonePairing {
    private let phone: PairedName
    private let ownKey = Curve25519.KeyAgreement.PrivateKey()
    private let number = randomNumber()
    private var offer: Offer?
    /// Set once there is a code to compare.
    public private(set) var secret: PairingSecret?
    /// Set once the user has allowed it on the Mac.
    public private(set) var pairedMac: PairedMac?

    private struct Offer {
        let mac: PairedName
        let key: Data
        let commitment: Data
        let transcript: Data
    }

    public init(phone: PairedName) {
        self.phone = phone
    }

    public var request: PairingMessage {
        .request(version: remoteProtocolVersion, device: phone, key: ownKey.publicKey.rawRepresentation)
    }

    public var macName: String? {
        offer?.mac.name
    }

    public mutating func receive(_ message: PairingMessage) throws -> PairingMessage? {
        switch message {
        case let .offer(mac, key, commitment) where offer == nil:
            let transcript = transcript(
                phone: phone,
                phoneKey: ownKey.publicKey.rawRepresentation,
                mac: mac,
                macKey: key
            )
            offer = Offer(mac: mac, key: key, commitment: commitment, transcript: transcript)
            return .phoneNumber(number)
        case let .macNumber(macNumber):
            guard let offer, secret == nil, macNumber.count == numberLength,
                  commitment(to: macNumber, offer.transcript) == offer.commitment else { throw PairingFailure.mismatch }
            secret = try .make(ownKey: ownKey, otherKey: offer.key, transcript: offer.transcript, phoneNumber: number,
                               macNumber: macNumber)
            return nil
        case let .accepted(proof):
            guard let offer, let secret, secret.proof == proof else { throw PairingFailure.mismatch }
            pairedMac = PairedMac(mac: offer.mac, phone: phone.id, key: secret.key)
            return nil
        case .declined: throw PairingFailure.declined
        case .unsupported: throw PairingFailure.unsupported
        default: throw PairingFailure.mismatch
        }
    }
}

/// The Mac's side.
public struct MacPairing {
    private let mac: PairedName
    private let ownKey = Curve25519.KeyAgreement.PrivateKey()
    private let number = randomNumber()
    private var request: Request?
    /// Set once there is a code to compare.
    public private(set) var secret: PairingSecret?

    private struct Request {
        let phone: PairedName
        let key: Data
        let transcript: Data
    }

    public init(mac: PairedName) {
        self.mac = mac
    }

    public var phone: PairedName? {
        request?.phone
    }

    public mutating func receive(_ message: PairingMessage) throws -> PairingMessage? {
        switch message {
        case let .request(version, phone, key) where request == nil:
            guard version == remoteProtocolVersion else { throw PairingFailure.unsupported }
            let transcript = transcript(
                phone: phone,
                phoneKey: key,
                mac: mac,
                macKey: ownKey.publicKey.rawRepresentation
            )
            request = Request(phone: phone, key: key, transcript: transcript)
            return .offer(
                mac: mac,
                key: ownKey.publicKey.rawRepresentation,
                commitment: commitment(to: number, transcript)
            )
        case let .phoneNumber(phoneNumber):
            guard let request, secret == nil, phoneNumber.count == numberLength else { throw PairingFailure.mismatch }
            secret = try .make(ownKey: ownKey, otherKey: request.key, transcript: request.transcript,
                               phoneNumber: phoneNumber, macNumber: number)
            return .macNumber(number)
        default: throw PairingFailure.mismatch
        }
    }

    /// The user has compared the codes and said yes.
    public func accept() -> (device: PairedDevice, reply: PairingMessage)? {
        guard let request, let secret else { return nil }
        return (PairedDevice(name: request.phone, key: secret.key), .accepted(proof: secret.proof))
    }
}

/// A Mac this device may control.
public struct PairedMac: Codable, Equatable, Identifiable, Sendable {
    public var mac: PairedName
    /// What the Mac calls this device. New each time they pair.
    public let phone: UUID
    public let key: Data

    public var id: UUID {
        mac.id
    }
}

/// A device that may control this Mac.
public struct PairedDevice: Codable, Equatable, Identifiable, Sendable {
    public let name: PairedName
    public let key: Data

    public init(name: PairedName, key: Data) {
        self.name = name
        self.key = key
    }

    public var id: UUID {
        name.id
    }
}

private extension String {
    /// Without anything that could disguise it, and no longer than fits.
    var cleanedForDisplay: String {
        let hidden: Set<Unicode.GeneralCategory> = [.control, .format, .lineSeparator, .paragraphSeparator, .surrogate,
                                                    .privateUse, .unassigned]
        // Emoji are joined by a character of the format kind.
        let kept = unicodeScalars.filter { $0 == "\u{200D}" || !hidden.contains($0.properties.generalCategory) }
        return String(String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(PairedName.limit))
    }
}
