import Foundation

/// A pairing password or code. The value never appears in a description, a dump, a log line or an
/// encoded payload: it can only be read through `withValue`, at the one place that sends it.
public struct ADBPairingSecret: Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    private let value: String

    /// A QR password (12 hex digits) or the 6-digit code of the phone's pairing screen. Only
    /// ASCII letters and digits, at most 64 of them, because the value travels inside the
    /// `host:pair:<secret>:<address>` service name where `:` separates the fields.
    public init?(_ value: String) {
        guard !value.isEmpty, value.utf8.count <= 64,
              value.utf8.allSatisfy({
                  ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A)
              })
        else { return nil }
        self.value = value
    }

    public func withValue<Result>(_ body: (String) throws -> Result) rethrows -> Result {
        try body(value)
    }

    public var description: String { "<redacted>" }
    public var debugDescription: String { "<redacted>" }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// Where a phone listens for adb over Wi‑Fi: a literal IPv4 address or an IPv6 address in
/// brackets, and a port. Validated before it goes into an adb service name, so a stray `:` or
/// space cannot change which service is asked for.
public struct ADBHostAddress: Sendable, Hashable, CustomStringConvertible {
    /// The address without brackets.
    public let host: String
    public let port: Int

    public init?(host: String, port: Int) {
        guard (1 ... 65535).contains(port), Self.isIPv4(host) || Self.isIPv6(host) else { return nil }
        self.host = host
        self.port = port
    }

    /// `192.168.0.7:41789` or `[fe80::1]:41789`; nil for anything else.
    public init?(_ text: String) {
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return nil }
            let host = String(text[text.index(after: text.startIndex) ..< close])
            let rest = text[text.index(after: close)...]
            guard rest.hasPrefix(":"), let port = Int(rest.dropFirst()), Self.isIPv6(host) else { return nil }
            self.init(host: host, port: port)
        } else {
            let parts = text.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, let port = Int(parts[1]) else { return nil }
            self.init(host: String(parts[0]), port: port)
        }
    }

    /// The form adb takes after `connect:`, `disconnect:` and `pair:<secret>:`.
    public var description: String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    private static func isIPv4(_ text: String) -> Bool {
        let octets = text.split(separator: ".", omittingEmptySubsequences: false)
        return octets.count == 4 && octets.allSatisfy {
            !$0.isEmpty && $0.count <= 3 && $0.allSatisfy(\.isASCIINumber) && Int($0).map { $0 <= 255 } == true
        }
    }

    private static func isIPv6(_ text: String) -> Bool {
        guard text.count >= 2, text.count <= 45, text.filter({ $0 == ":" }).count >= 2 else { return false }
        return text.allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." }
    }
}

private extension Character {
    var isASCIINumber: Bool { ("0" ... "9").contains(self) }
}

/// The answer to `host:pair:`.
public enum ADBPairOutcome: Sendable, Hashable {
    /// `Successfully paired to <address> [guid=adb-<serial>-<suffix>]`.
    case paired(guid: String?, serialNumber: String?)
    /// `Failed: …` (wrong or expired code, no such pairing service). The reason is adb's own text.
    case rejected(reason: String)

    /// Pure parse of the server's answer.
    public static func parse(_ text: String) -> ADBPairOutcome {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("Successfully paired") else {
            let reason = trimmed.hasPrefix("Failed:")
                ? trimmed.dropFirst("Failed:".count).trimmingCharacters(in: .whitespaces)
                : trimmed
            return .rejected(reason: String(reason.prefix(200)))
        }
        guard let open = trimmed.range(of: "[guid="),
              let close = trimmed[open.upperBound...].firstIndex(of: "]")
        else { return .paired(guid: nil, serialNumber: nil) }
        let guid = String(trimmed[open.upperBound ..< close])
        return .paired(guid: guid, serialNumber: ADBMDNSInstanceName.serialNumber(of: guid))
    }
}

/// The answer to `host:connect:`.
public enum ADBConnectOutcome: Sendable, Hashable {
    /// `connected to <address>` or `already connected to <address>`.
    case connected(alreadyConnected: Bool)
    /// `failed to connect to '<address>': <reason>` (or an authentication failure).
    case failed(reason: String)

    public static func parse(_ text: String) -> ADBConnectOutcome {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("already connected") { return .connected(alreadyConnected: true) }
        if trimmed.hasPrefix("connected to") { return .connected(alreadyConnected: false) }
        return .failed(reason: String(trimmed.prefix(200)))
    }

    /// macOS refused the connection for lack of Local Network permission (`EHOSTUNREACH`): the same
    /// host answers a ping from another process. Also the plain case of a phone off the network, so
    /// callers say "check Local Network", never "denied".
    public var isNoRouteToHost: Bool {
        guard case let .failed(reason) = self else { return false }
        let lowered = reason.lowercased()
        return lowered.contains("no route to host") || lowered.contains("ehostunreach")
    }
}

/// The answer to `host:disconnect:`.
public enum ADBDisconnectOutcome: Sendable, Hashable {
    case disconnected
    /// `error: no such device '<address>'`, or any other text that is not `disconnected …`.
    case notConnected(reason: String)

    public static func parse(_ text: String) -> ADBDisconnectOutcome {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("disconnected") { return .disconnected }
        return .notConnected(reason: String(trimmed.prefix(200)))
    }
}

/// One service the adb server's mDNS found: `<instance>\t<type>\t<address>` per line of
/// `host:mdns:services`.
public struct ADBMDNSService: Sendable, Hashable {
    public static let pairingType = "_adb-tls-pairing._tcp"
    public static let connectType = "_adb-tls-connect._tcp"

    /// The instance name: `trail-1a2b3c4d` for a QR pairing, `adb-<serial>-<suffix>` for a phone.
    public let instance: String
    public let type: String
    public let address: ADBHostAddress

    public init(instance: String, type: String, address: ADBHostAddress) {
        self.instance = instance
        self.type = type
        self.address = address
    }

    public var isPairing: Bool { type.hasPrefix(Self.pairingType) }
    public var isConnect: Bool { type.hasPrefix(Self.connectType) }

    /// Lines that are not a three-field service row (the header, blanks) are skipped.
    public static func parse(_ text: String) -> [ADBMDNSService] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count >= 3,
                  let address = ADBHostAddress(fields[2].trimmingCharacters(in: .whitespaces))
            else { return nil }
            let instance = fields[0].trimmingCharacters(in: .whitespaces)
            guard !instance.isEmpty else { return nil }
            return ADBMDNSService(
                instance: instance,
                type: fields[1].trimmingCharacters(in: .whitespaces),
                address: address
            )
        }
    }

    /// Whether `host:mdns:check` answers that the server's mDNS runs
    /// (`mdns daemon version [Openscreen discovery 0.0.0]`).
    public static func isRunning(checkAnswer text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("mdns daemon version")
    }
}

/// The instance names adb publishes for a phone: `adb-<serial>-<suffix>`, with or without the
/// `._adb-tls-connect._tcp` type after it.
public enum ADBMDNSInstanceName {
    /// The serial between `adb-` and the last `-`, nil when the name is not that shape.
    public static func serialNumber(of name: String) -> String? {
        guard let instance = name.split(separator: ".").first,
              instance.hasPrefix("adb-"),
              let lastDash = instance.lastIndex(of: "-"),
              lastDash > instance.index(instance.startIndex, offsetBy: 3)
        else { return nil }
        let serial = instance[instance.index(instance.startIndex, offsetBy: 4) ..< lastDash]
        return serial.isEmpty ? nil : String(serial)
    }
}

/// What pairing and Wi‑Fi connection need from the adb server. `ADBServerClient` is the real
/// one; tests script it.
public protocol ADBPairingControlling: Sendable {
    func pair(address: ADBHostAddress, secret: ADBPairingSecret) async throws -> ADBPairOutcome
    func connect(address: ADBHostAddress) async throws -> ADBConnectOutcome
    func disconnect(address: ADBHostAddress) async throws -> ADBDisconnectOutcome
    /// `host:disconnect:<target>` with a raw target: an `ip:port` or an mDNS service name.
    func disconnect(target: String) async throws -> ADBDisconnectOutcome
    func isMDNSRunning() async throws -> Bool
    func mdnsServices() async throws -> [ADBMDNSService]
}

extension ADBServerClient: ADBPairingControlling {
    public static let pairTimeoutNanoseconds: UInt64 = 30_000_000_000
    public static let connectTimeoutNanoseconds: UInt64 = 10_000_000_000

    /// `host:pair:<secret>:<address>`. Errors name the service `host:pair`, never the secret.
    public func pair(address: ADBHostAddress, secret: ADBPairingSecret) async throws -> ADBPairOutcome {
        let service = secret.withValue { "host:pair:\($0):\(address)" }
        let payload = try await hostQuery(
            service,
            redactedAs: "host:pair",
            timeoutNanoseconds: Self.pairTimeoutNanoseconds
        )
        return ADBPairOutcome.parse(String(decoding: payload, as: UTF8.self))
    }

    public func connect(address: ADBHostAddress) async throws -> ADBConnectOutcome {
        let payload = try await hostQuery(
            "host:connect:\(address)",
            timeoutNanoseconds: Self.connectTimeoutNanoseconds
        )
        return ADBConnectOutcome.parse(String(decoding: payload, as: UTF8.self))
    }

    public func disconnect(address: ADBHostAddress) async throws -> ADBDisconnectOutcome {
        try await disconnect(target: address.description)
    }

    public func disconnect(target: String) async throws -> ADBDisconnectOutcome {
        let payload = try await hostQuery("host:disconnect:\(target)")
        return ADBDisconnectOutcome.parse(String(decoding: payload, as: UTF8.self))
    }

    public func isMDNSRunning() async throws -> Bool {
        ADBMDNSService.isRunning(
            checkAnswer: String(decoding: try await hostQuery("host:mdns:check"), as: UTF8.self)
        )
    }

    public func mdnsServices() async throws -> [ADBMDNSService] {
        ADBMDNSService.parse(String(decoding: try await hostQuery("host:mdns:services"), as: UTF8.self))
    }
}
