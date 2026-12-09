import Foundation

/// The smart-socket protocol the adb client speaks to the adb server (`adb/SERVICES.TXT`).
///
/// A request is the service name prefixed by its length as four hex digits. The server answers
/// `OKAY`, or `FAIL` followed by a length-prefixed reason. Some services (`host:version`,
/// `host:track-devices-l`) then send length-prefixed payloads; others (`shell:`) switch the
/// socket to a raw byte stream.
public enum ADBWire {
    /// Four hex digits cap a request or payload at 0xFFFF bytes.
    public static let maximumPayloadBytes = 0xFFFF
    static let okay = Data("OKAY".utf8)
    static let fail = Data("FAIL".utf8)

    public static func encodeRequest(_ service: String) throws -> Data {
        let body = Data(service.utf8)
        guard !body.isEmpty, body.count <= maximumPayloadBytes else {
            throw ADBServerError.invalidRequest(service: service)
        }
        return Data(String(format: "%04x", body.count).utf8) + body
    }

    /// Parses four ASCII hex digits. `nil` when any byte is not a hex digit.
    static func decodeLength<C: Collection>(_ bytes: C) -> Int? where C.Element == UInt8 {
        guard bytes.count == 4 else { return nil }
        var value = 0
        for byte in bytes {
            let digit: Int
            switch byte {
            case UInt8(ascii: "0") ... UInt8(ascii: "9"): digit = Int(byte - UInt8(ascii: "0"))
            case UInt8(ascii: "a") ... UInt8(ascii: "f"): digit = Int(byte - UInt8(ascii: "a")) + 10
            case UInt8(ascii: "A") ... UInt8(ascii: "F"): digit = Int(byte - UInt8(ascii: "A")) + 10
            default: return nil
            }
            value = value * 16 + digit
        }
        return value
    }
}

/// Incremental decoder of length-prefixed payloads (`%04x` + bytes), as `host:track-devices-l`
/// streams them. Partial units stay buffered until complete.
public struct ADBLengthPrefixedDecoder: Sendable {
    private var buffer = Data()

    public init() {}

    public var bufferedByteCount: Int { buffer.count }

    public mutating func feed(_ bytes: Data) throws -> [Data] {
        buffer.append(bytes)
        var payloads: [Data] = []
        while buffer.count >= 4 {
            let start = buffer.startIndex
            guard let length = ADBWire.decodeLength(buffer[start ..< start + 4]) else {
                throw ADBServerError.protocolViolation(detail: "invalid length prefix")
            }
            guard buffer.count >= 4 + length else { break }
            payloads.append(Data(buffer[start + 4 ..< start + 4 + length]))
            buffer = Data(buffer[(start + 4 + length)...])
        }
        return payloads
    }
}

public enum ADBServerError: Error, Sendable, Hashable {
    /// Nothing listens on the adb server port, or the connection was refused.
    case serverUnavailable(port: Int)
    /// The server answered `FAIL` with this reason (for example `device unauthorized.`).
    case failed(service: String, reason: String)
    case protocolViolation(detail: String)
    case invalidRequest(service: String)
    case outputLimitExceeded(limit: Int)
    case timedOut(service: String)
    /// The server closed the socket before the exchange completed.
    case closed(service: String)
}

extension ADBServerError {
    /// The same error with `service` replaced by `label` wherever it names it: for a service whose
    /// request text carries a secret (`ADBServerClient.hostQuery(_:redactedAs:)`).
    func naming(service: String, as label: String) -> ADBServerError {
        switch self {
        case let .failed(failed, reason):
            .failed(service: failed == service ? label : failed, reason: reason)
        case let .invalidRequest(invalid):
            .invalidRequest(service: invalid == service ? label : invalid)
        case let .timedOut(timedOut):
            .timedOut(service: timedOut == service ? label : timedOut)
        case let .closed(closed):
            .closed(service: closed == service ? label : closed)
        case .serverUnavailable, .protocolViolation, .outputLimitExceeded:
            self
        }
    }
}
