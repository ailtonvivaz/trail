import Foundation

/// The adb server's state for one transport, as `devices -l` and `track-devices-l` print it.
public enum ADBConnectionState: Sendable, Hashable {
    case device
    case offline
    /// The device has not accepted this computer's key; it asks the user on its screen.
    case unauthorized
    /// The key exchange is in progress (lasts milliseconds on a trusted host).
    case authorizing
    case connecting
    case bootloader
    case recovery
    case rescue
    case sideload
    case host
    /// The host cannot open the USB device (`no permissions (…)`).
    case noPermissions(String)
    case other(String)

    init(_ raw: String) {
        switch raw {
        case "device": self = .device
        case "offline": self = .offline
        case "unauthorized": self = .unauthorized
        case "authorizing": self = .authorizing
        case "connecting": self = .connecting
        case "bootloader": self = .bootloader
        case "recovery": self = .recovery
        case "rescue": self = .rescue
        case "sideload": self = .sideload
        case "host": self = .host
        default:
            self = raw.hasPrefix("no permissions") ? .noPermissions(raw) : .other(raw)
        }
    }
}

/// How the adb server reaches a transport, read from its serial and attributes.
public enum ADBTransportKind: Sendable, Hashable {
    /// `emulator-<console port>`: an Android Emulator, never a physical device.
    case emulator
    case usb
    /// adb over Wi‑Fi found by mDNS (`adb-<serial>-<id>._adb-tls-connect._tcp`).
    case networkMDNS
    /// adb over the network by address (`host:port`), after `adb connect`.
    case networkAddress
    case unknown
}

/// One row of the adb server's device list. `serial` is the adb transport name: an address or
/// mDNS instance for network transports, so it is never a device identity on its own.
public struct ADBDeviceEntry: Sendable, Hashable {
    public let serial: String
    public let state: ADBConnectionState
    public let attributes: [String: String]

    public init(serial: String, state: ADBConnectionState, attributes: [String: String] = [:]) {
        self.serial = serial
        self.state = state
        self.attributes = attributes
    }

    public var transportID: String? { attributes["transport_id"] }
    public var model: String? { attributes["model"].map { $0.replacingOccurrences(of: "_", with: " ") } }
    public var product: String? { attributes["product"] }

    public var transportKind: ADBTransportKind {
        if serial.hasPrefix("emulator-"), Int(serial.dropFirst("emulator-".count)) != nil {
            return .emulator
        }
        if attributes["usb"] != nil { return .usb }
        if serial.hasSuffix("._adb-tls-connect._tcp") || serial.hasSuffix("._adb._tcp") {
            return .networkMDNS
        }
        if let colon = serial.lastIndex(of: ":"), Int(serial[serial.index(after: colon)...]) != nil {
            return .networkAddress
        }
        return .unknown
    }
}

/// Parses the long device list (`devices -l` / one `track-devices-l` payload).
///
/// Format per line: `<serial> <state> [key:value …]`, where the state may span several words
/// (`no permissions (…); see […]`). Attribute keys are the ones adb prints.
public enum ADBDeviceListParser {
    static let attributeKeys: Set<String> = ["usb", "product", "model", "device", "transport_id"]
    static let mdnsServiceSuffixes = ["._adb-tls-connect._tcp", "._adb._tcp"]

    public static func parse(_ text: String) -> [ADBDeviceEntry] {
        text.split(whereSeparator: \.isNewline).compactMap { parseLine(String($0)) }
    }

    static func parseLine(_ line: String) -> ADBDeviceEntry? {
        var tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard tokens.count >= 2, tokens[0] != "List", tokens[0] != "*" else { return nil }
        // An mDNS instance renamed after a name conflict has a space in it
        // (`adb-<serial>-<id> (2)._adb-tls-connect._tcp`): the serial runs up to the service type.
        if !tokens[0].contains("._adb"),
           let end = tokens.indices.dropFirst().first(where: { index in
               mdnsServiceSuffixes.contains { tokens[index].hasSuffix($0) }
           })
        {
            tokens.replaceSubrange(0 ... end, with: [tokens[0 ... end].joined(separator: " ")])
            guard tokens.count >= 2 else { return nil }
        }
        var stateTokens: [String] = []
        var attributes: [String: String] = [:]
        for token in tokens.dropFirst() {
            if let colon = token.firstIndex(of: ":"),
               attributeKeys.contains(String(token[..<colon]))
            {
                attributes[String(token[..<colon])] = String(token[token.index(after: colon)...])
            } else if attributes.isEmpty {
                stateTokens.append(token)
            }
        }
        guard !stateTokens.isEmpty else { return nil }
        return ADBDeviceEntry(
            serial: tokens[0],
            state: ADBConnectionState(stateTokens.joined(separator: " ")),
            attributes: attributes
        )
    }
}
