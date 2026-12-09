/// One device variant. Each namespace names exactly one platform and environment, and the Runtime
/// routes every device to the single adapter registered for its namespace.
public enum DeviceNamespace: String, Codable, Sendable, CaseIterable {
    case iOSSimulator = "ios-simulator"
    case androidEmulator = "android-emulator"
    /// A real iPhone or iPad. The native identifier is the hardware UDID.
    case iOSDevice = "ios-device"
    /// A real Android device. The native identifier is `ro.serialno`, never a transport address.
    case androidDevice = "android-device"

    public var platform: DevicePlatform {
        switch self {
        case .iOSSimulator, .iOSDevice: .iOS
        case .androidEmulator, .androidDevice: .android
        }
    }

    public var environment: DeviceEnvironment {
        switch self {
        case .iOSSimulator: .simulator
        case .androidEmulator: .emulator
        case .iOSDevice, .androidDevice: .physical
        }
    }
}

/// Stable, namespaced identity for a device.
///
/// The native identifier is encoded using the RFC 3986 unreserved set. Parsing accepts only the
/// canonical spelling, which makes equality and persistence independent of platform URL APIs.
public struct DeviceID: RawRepresentable, Codable, Sendable, Hashable, Comparable,
    CustomStringConvertible
{
    public let namespace: DeviceNamespace
    public let nativeIdentifier: String
    public let rawValue: String

    public init(namespace: DeviceNamespace, nativeIdentifier: String) throws {
        guard !nativeIdentifier.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "Device native identifier must not be empty.",
                details: [.init(key: "field", value: "nativeIdentifier")]
            )
        }

        self.namespace = namespace
        self.nativeIdentifier = nativeIdentifier
        self.rawValue = "\(namespace.rawValue):\(Self.percentEncode(nativeIdentifier))"
    }

    public init?(rawValue: String) {
        guard let parsed = try? Self.parse(rawValue) else {
            return nil
        }
        self = parsed
    }

    public init(validating rawValue: String) throws {
        self = try Self.parse(rawValue)
    }

    public var description: String { rawValue }

    public static func < (lhs: DeviceID, rhs: DeviceID) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)
        do {
            self = try Self.parse(rawValue)
        } catch let error as TrailError {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: error.message
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    private static func parse(_ rawValue: String) throws -> DeviceID {
        guard let separator = rawValue.firstIndex(of: ":") else {
            throw invalid(rawValue, reason: "missing namespace separator")
        }

        let namespaceText = String(rawValue[..<separator])
        let payloadStart = rawValue.index(after: separator)
        let encodedIdentifier = String(rawValue[payloadStart...])

        guard let namespace = DeviceNamespace(rawValue: namespaceText) else {
            throw invalid(rawValue, reason: "unknown namespace")
        }
        guard !encodedIdentifier.isEmpty else {
            throw invalid(rawValue, reason: "empty native identifier")
        }
        let nativeIdentifier = try percentDecode(encodedIdentifier, original: rawValue)
        guard !nativeIdentifier.isEmpty,
              percentEncode(nativeIdentifier) == encodedIdentifier
        else {
            throw invalid(rawValue, reason: "non-canonical percent encoding")
        }

        return try DeviceID(namespace: namespace, nativeIdentifier: nativeIdentifier)
    }

    private static func invalid(_ value: String, reason: String) -> TrailError {
        TrailError(
            code: .invalidArgument,
            message: "Device ID is invalid.",
            details: [
                .init(key: "field", value: "deviceId"),
                .init(key: "value", value: value),
                .init(key: "reason", value: reason),
            ]
        )
    }

    private static func percentEncode(_ value: String) -> String {
        let hexadecimal = Array("0123456789ABCDEF".utf8)
        var output: [UInt8] = []
        output.reserveCapacity(value.utf8.count)

        for byte in value.utf8 {
            if isUnreserved(byte) {
                output.append(byte)
            } else {
                output.append(0x25)
                output.append(hexadecimal[Int(byte >> 4)])
                output.append(hexadecimal[Int(byte & 0x0F)])
            }
        }
        return String(decoding: output, as: UTF8.self)
    }

    private static func percentDecode(_ value: String, original: String) throws -> String {
        let input = Array(value.utf8)
        var output: [UInt8] = []
        output.reserveCapacity(input.count)
        var index = 0

        while index < input.count {
            let byte = input[index]
            if byte == 0x25 {
                guard index + 2 < input.count,
                      let high = hexadecimalValue(input[index + 1]),
                      let low = hexadecimalValue(input[index + 2])
                else {
                    throw invalid(original, reason: "malformed percent escape")
                }
                output.append((high << 4) | low)
                index += 3
            } else {
                guard isUnreserved(byte) else {
                    throw invalid(original, reason: "native identifier is not percent encoded")
                }
                output.append(byte)
                index += 1
            }
        }

        let decoded = String(decoding: output, as: UTF8.self)
        guard Array(decoded.utf8) == output else {
            throw invalid(original, reason: "native identifier is not valid UTF-8")
        }
        return decoded
    }

    private static func isUnreserved(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2D, 0x2E, 0x5F, 0x7E:
            true
        default:
            false
        }
    }

    private static func hexadecimalValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: byte - 0x30
        case 0x41...0x46: byte - 0x41 + 10
        default: nil
        }
    }
}
