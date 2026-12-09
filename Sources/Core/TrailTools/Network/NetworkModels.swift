import Foundation
import TrailRuntime

public enum NetworkToolLimits {
    public static let maximumHostBytes = 255
    public static let maximumIdentifierBytes = 255
    public static let maximumPathBytes = 4096
}

public struct NetworkProxyConfiguration: Codable, Hashable, Sendable {
    public let host: String
    public let port: Int
    public let caCertificatePath: String?
    public let trafficID: String
    public let applicationID: String

    public init(
        host: String = "127.0.0.1",
        port: Int,
        caCertificatePath: String? = nil,
        trafficID: String,
        applicationID: String,
    ) throws {
        guard Self.isProxyHost(host) else {
            throw Self.invalid("host")
        }
        guard (1 ... 65535).contains(port) else { throw Self.invalid("port") }
        guard Self.isBoundedToken(trafficID, maximumBytes: NetworkToolLimits.maximumIdentifierBytes)
        else { throw Self.invalid("trafficId") }
        guard Self.isBundleID(applicationID) else { throw Self.invalid("applicationId") }
        if let caCertificatePath,
           !Self.isBoundedToken(
               caCertificatePath,
               maximumBytes: NetworkToolLimits.maximumPathBytes,
           )
        {
            throw Self.invalid("caCertificatePath")
        }
        self.host = host
        self.port = port
        self.caCertificatePath = caCertificatePath
        self.trafficID = trafficID
        self.applicationID = applicationID
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            host: values.decodeIfPresent(String.self, forKey: .host) ?? "127.0.0.1",
            port: values.decode(Int.self, forKey: .port),
            caCertificatePath: values.decodeIfPresent(String.self, forKey: .caCertificatePath),
            trafficID: values.decode(String.self, forKey: .trafficID),
            applicationID: values.decode(String.self, forKey: .applicationID),
        )
    }

    private enum CodingKeys: String, CodingKey {
        case host, port, caCertificatePath
        case trafficID = "trafficId"
        case applicationID = "applicationId"
    }

    private static func isBoundedToken(_ value: String, maximumBytes: Int) -> Bool {
        !value.isEmpty
            && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            && value.lengthOfBytes(using: .utf8) <= maximumBytes
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    /// Accepts only an unambiguous DNS name, canonical IPv4 address, or bracketed IPv6 literal.
    /// The ASCII-only grammar is also safe when ADB's `shell` service flattens argv boundaries.
    private static func isProxyHost(_ value: String) -> Bool {
        guard isBoundedToken(value, maximumBytes: NetworkToolLimits.maximumHostBytes) else {
            return false
        }
        if value.first == "[", value.last == "]" {
            return isIPv6Address(String(value.dropFirst().dropLast()))
        }
        guard !value.contains(":") else { return false }

        let isDottedNumeric =
            value.contains(".")
                && value.utf8.allSatisfy { byte in
                    (0x30 ... 0x39).contains(byte) || byte == 0x2E
                }
        if isDottedNumeric { return isIPv4Address(value) }
        return isDNSName(value)
    }

    private static func isDNSName(_ value: String) -> Bool {
        guard value.utf8.count <= 253 else { return false }
        return value.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            guard !label.isEmpty, label.utf8.count <= 63,
                  let first = label.utf8.first, let last = label.utf8.last,
                  isASCIIAlphaNumeric(first), isASCIIAlphaNumeric(last)
            else { return false }
            return label.utf8.allSatisfy { isASCIIAlphaNumeric($0) || $0 == 0x2D }
        }
    }

    private static func isIPv4Address(_ value: String) -> Bool {
        let octets = value.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return false }
        return octets.allSatisfy { octet in
            guard !octet.isEmpty, octet.utf8.count <= 3,
                  octet.utf8.allSatisfy({ (0x30 ... 0x39).contains($0) }),
                  octet == "0" || octet.first != "0",
                  let number = Int(octet), number <= 255
            else { return false }
            return true
        }
    }

    private static func isIPv6Address(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        let compressed = value.components(separatedBy: "::")
        guard compressed.count <= 2 else { return false }
        let hasCompression = compressed.count == 2

        guard
            let leftUnits = ipv6UnitCount(
                compressed[0],
                allowsIPv4Tail: !hasCompression,
            )
        else { return false }
        let rightUnits: Int
        if hasCompression {
            guard let count = ipv6UnitCount(compressed[1], allowsIPv4Tail: true) else {
                return false
            }
            rightUnits = count
        } else {
            rightUnits = 0
        }
        let totalUnits = leftUnits + rightUnits
        return hasCompression ? totalUnits < 8 : totalUnits == 8
    }

    private static func ipv6UnitCount(_ value: String, allowsIPv4Tail: Bool) -> Int? {
        if value.isEmpty { return 0 }
        let components = value.split(separator: ":", omittingEmptySubsequences: false)
        guard components.allSatisfy({ !$0.isEmpty }) else { return nil }

        var units = 0
        for (index, component) in components.enumerated() {
            if component.contains(".") {
                guard allowsIPv4Tail, index == components.index(before: components.endIndex),
                      isIPv4Address(String(component))
                else { return nil }
                units += 2
            } else {
                guard (1 ... 4).contains(component.utf8.count),
                      component.utf8.allSatisfy({ byte in
                          (0x30 ... 0x39).contains(byte)
                              || (0x41 ... 0x46).contains(byte)
                              || (0x61 ... 0x66).contains(byte)
                      })
                else { return nil }
                units += 1
            }
        }
        return units
    }

    private static func isASCIIAlphaNumeric(_ byte: UInt8) -> Bool {
        (0x30 ... 0x39).contains(byte) || (0x41 ... 0x5A).contains(byte)
            || (0x61 ... 0x7A).contains(byte)
    }

    private static func isBundleID(_ value: String) -> Bool {
        isBoundedToken(value, maximumBytes: NetworkToolLimits.maximumIdentifierBytes)
            && value.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
                guard let first = label.utf8.first, let last = label.utf8.last else { return false }
                return isASCIIAlphaNumeric(first) && isASCIIAlphaNumeric(last)
                    && label.utf8.allSatisfy { isASCIIAlphaNumeric($0) || $0 == 0x2D }
            }
    }

    private static func invalid(_ field: String) -> TrailError {
        TrailError(
            code: .invalidArgument,
            message: "Network proxy configuration is invalid.",
            details: [.init(key: "field", value: field)],
        )
    }
}

public struct NetworkProxyConfigurationPayload: Hashable, Sendable {
    public let proxy: String
    public let mechanism: String
    public let caInstalled: Bool
    public let requiresRelaunch: Bool

    public init(proxy: String, mechanism: String, caInstalled: Bool, requiresRelaunch: Bool) {
        self.proxy = proxy
        self.mechanism = mechanism
        self.caInstalled = caInstalled
        self.requiresRelaunch = requiresRelaunch
    }
}

public struct NetworkProxyConfigurationResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let proxy: String
    public let mechanism: String
    public let caInstalled: Bool
    public let requiresRelaunch: Bool

    private enum CodingKeys: String, CodingKey {
        case generation, proxy, mechanism, caInstalled, requiresRelaunch
        case deviceID = "deviceId"
        case sessionID = "sessionId"
    }
}

public struct NetworkProxyProbeRequest: Codable, Hashable, Sendable {
    public let trafficID: String
    public let applicationID: String

    public init(trafficID: String, applicationID: String) throws {
        let validated = try NetworkProxyConfiguration(
            port: 1,
            trafficID: trafficID,
            applicationID: applicationID,
        )
        self.trafficID = validated.trafficID
        self.applicationID = validated.applicationID
    }

    private enum CodingKeys: String, CodingKey {
        case trafficID = "trafficId"
        case applicationID = "applicationId"
    }
}

public struct NetworkProxyProbePayload: Hashable, Sendable {
    public let verified: Bool
    public let trafficID: String?
    public let processID: Int?
    public let reason: String?

    public init(verified: Bool, trafficID: String? = nil, processID: Int? = nil, reason: String? = nil) {
        self.verified = verified
        self.trafficID = trafficID
        self.processID = processID
        self.reason = reason
    }
}

public struct NetworkProxyProbeResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let verified: Bool
    public let trafficID: String?
    public let processID: Int?
    public let reason: String?

    private enum CodingKeys: String, CodingKey {
        case generation, verified, reason
        case deviceID = "deviceId"
        case sessionID = "sessionId"
        case trafficID = "trafficId"
        case processID = "processId"
    }
}

public struct NetworkProxyClearResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let cleared: Bool

    private enum CodingKeys: String, CodingKey {
        case generation, cleared
        case deviceID = "deviceId"
        case sessionID = "sessionId"
    }
}
