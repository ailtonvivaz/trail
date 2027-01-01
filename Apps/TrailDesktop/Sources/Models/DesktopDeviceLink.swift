import Foundation
import TrailClient
import TrailInstallation

enum DesktopDeviceLinkError: Error, Equatable, Sendable {
    case invalidDeviceID
    case invalidURL
}

struct DesktopDeviceLink: Equatable, Sendable {
    static let scheme = "trail"
    static let host = "device"

    let deviceID: String

    init(deviceID: String) throws {
        guard Self.isCanonicalDeviceID(deviceID) else {
            throw DesktopDeviceLinkError.invalidDeviceID
        }
        self.deviceID = deviceID
    }

    init(url: URL) throws {
        let (host, id) = try Self.route(in: url)
        guard host == Self.host, Self.isCanonicalDeviceID(id) else {
            throw DesktopDeviceLinkError.invalidURL
        }
        deviceID = id
    }

    fileprivate static func route(in url: URL) throws -> (host: String, id: String) {
        guard
            url.baseURL == nil,
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            components.scheme == Self.scheme,
            let host = components.host,
            components.user == nil,
            components.password == nil,
            components.port == nil,
            components.path.isEmpty,
            components.fragment == nil,
            let queryItems = components.queryItems,
            queryItems.count == 1,
            queryItems[0].name == "id",
            let id = queryItems[0].value
        else {
            throw DesktopDeviceLinkError.invalidURL
        }
        return (host, id)
    }

    var url: URL {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = Self.host
        components.queryItems = [URLQueryItem(name: "id", value: deviceID)]
        // Both constants and the canonical identifier have already been validated.
        return components.url!
    }

    private static func isCanonicalDeviceID(_ value: String) -> Bool {
        guard value.utf8.count <= 4_096,
              let separator = value.firstIndex(of: ":")
        else { return false }

        let namespace = value[..<separator]
        switch namespace {
        case "ios-instance", "android-instance":
            return AppInstance.platform(forDeviceID: value) != nil
        case "ios-simulator", "android-emulator", "ios-device", "android-device": break
        default: return false
        }

        let payloadStart = value.index(after: separator)
        let payload = value[payloadStart...]
        guard !payload.isEmpty else { return false }

        let encodedBytes = Array(payload.utf8)
        var decodedBytes: [UInt8] = []
        decodedBytes.reserveCapacity(encodedBytes.count)
        var index = 0
        while index < encodedBytes.count {
            let byte = encodedBytes[index]
            if byte == 0x25 {
                guard index + 2 < encodedBytes.count,
                      let high = hexadecimalValue(encodedBytes[index + 1]),
                      let low = hexadecimalValue(encodedBytes[index + 2])
                else { return false }
                decodedBytes.append((high << 4) | low)
                index += 3
            } else {
                guard isUnreserved(byte) else { return false }
                decodedBytes.append(byte)
                index += 1
            }
        }

        guard !decodedBytes.isEmpty,
              let decoded = String(bytes: decodedBytes, encoding: .utf8)
        else { return false }
        return percentEncode(decoded) == payload
    }

    private static func percentEncode(_ value: String) -> Substring {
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
        return Substring(String(decoding: output, as: UTF8.self))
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

enum DesktopLink: Equatable, Sendable {
    case device(DesktopDeviceLink)
    case pairing(id: String)
    /// `trail://update?install=1&token=<token>`, from `trail update --confirm`: install the
    /// latest release. The token is checked against `TrailUpdateRequestToken` before anything installs.
    case update(token: String)

    static let updateHost = "update"

    /// True for exactly the update link, without throwing: the delegate keeps the window closed for it.
    static func isUpdateRequest(_ url: URL) -> Bool {
        if case .update? = try? DesktopLink(url: url) { return true }
        return false
    }

    init(url: URL) throws {
        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           components.scheme == DesktopDeviceLink.scheme,
           components.host == Self.updateHost {
            guard url.baseURL == nil,
                  components.user == nil, components.password == nil, components.port == nil,
                  components.path.isEmpty, components.fragment == nil,
                  let items = components.queryItems, items.count == 2,
                  items[0].name == "install", items[0].value == "1",
                  items[1].name == "token", let token = items[1].value,
                  TrailUpdateRequestToken.isWellFormed(token)
            else { throw DesktopDeviceLinkError.invalidURL }
            self = .update(token: token)
            return
        }
        let (host, id) = try DesktopDeviceLink.route(in: url)
        switch host {
        case DesktopDeviceLink.host:
            self = .device(try DesktopDeviceLink(url: url))
        case "pairing" where UUID(uuidString: id)?.uuidString.lowercased() == id:
            self = .pairing(id: id)
        default:
            throw DesktopDeviceLinkError.invalidURL
        }
    }
}
