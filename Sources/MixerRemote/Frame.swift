import Foundation

/// One message as it travels: its length, what kind it is, and its contents.
public enum Frame: Equatable, Sendable {
    /// A message in JSON.
    case message(Data)
    case meters(MeterFrame)

    /// No message comes close to this. Something that says it is longer isn't ours.
    public static let limit = 4 << 20
    /// Enough for pairing, where the other side may be anyone.
    public static let pairingLimit = 4 << 10
    static let headerLength = 5

    public init(_ message: some Encodable) throws {
        self = try .message(JSONEncoder().encode(message))
    }

    public var data: Data {
        var body: Data
        let kind: UInt8
        switch self {
        case let .message(json):
            kind = 1
            body = json
        case let .meters(meters):
            kind = 2
            body = Data(capacity: 4 + meters.levels.count)
            body.append(bigEndian: meters.layout)
            body.append(contentsOf: meters.levels)
        }
        var data = Data(capacity: Self.headerLength + body.count)
        data.append(bigEndian: UInt32(body.count))
        data.append(kind)
        data.append(body)
        return data
    }
}

/// Puts frames back together from whatever pieces the network delivers.
public struct FrameReader {
    public enum Failure: Error {
        case notOurs
    }

    private var buffer = Data()
    private let limit: Int

    public init(limit: Int = Frame.limit) {
        self.limit = limit
    }

    public mutating func append(_ data: Data) {
        buffer.append(data)
    }

    /// The next whole frame, or nil until more arrives. Kinds from a newer version are skipped.
    public mutating func next() throws -> Frame? {
        while buffer.count >= Frame.headerLength {
            let length = Int(buffer.bigEndian(at: 0))
            guard length <= limit else { throw Failure.notOurs }
            let end = Frame.headerLength + length
            guard buffer.count >= end else { return nil }
            let kind = buffer[buffer.startIndex + 4]
            let body = Data(buffer.dropFirst(Frame.headerLength).prefix(length))
            buffer = Data(buffer.dropFirst(end))
            switch kind {
            case 1: return .message(body)
            case 2 where length >= 4:
                return .meters(MeterFrame(layout: body.bigEndian(at: 0), levels: Array(body.dropFirst(4))))
            default: continue
            }
        }
        return nil
    }
}

private extension Data {
    mutating func append(bigEndian value: UInt32) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    func bigEndian(at offset: Int) -> UInt32 {
        dropFirst(offset).prefix(4).reduce(0) { $0 << 8 | UInt32($1) }
    }
}
