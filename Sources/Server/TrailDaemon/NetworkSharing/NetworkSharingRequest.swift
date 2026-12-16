import Foundation

/// The first request of a connection to the network sharing proxy. Only its head is read: what follows is
/// relayed without being looked at.
struct NetworkSharingRequest: Equatable, Sendable {
    enum Target: Equatable, Sendable {
        /// `CONNECT host:port`: an encrypted tunnel between the device and the server.
        case tunnel(host: String, port: Int)
        /// A plain HTTP request for another server; `head` is what that server receives.
        case forward(host: String, port: Int, head: [UInt8])
        /// A request for this listener itself: the automatic proxy file or the setup page.
        case local(path: String)
        /// The setup page asking, through the proxy, whether the device's Wi-Fi settings have its address.
        case check(code: String)
    }

    let method: String
    let target: Target
    /// The name or address the device reached this Mac by, without the port.
    let host: String
    let userAgent: String
    let accept: String
    let acceptLanguage: String
    /// The device this browser was added as, from the cookie the page left.
    let deviceCode: String?

    /// The model an Android device says when its system, not a browser, fetches the automatic proxy file:
    /// `Dalvik/2.1.0 (Linux; U; Android 15; Pixel 9 Build/AP4A)`. Browsers hide it.
    var androidModel: String? {
        guard userAgent.hasPrefix("Dalvik/"), let version = userAgent.range(of: "; Android "),
              let start = userAgent[version.upperBound...].range(of: "; ")
        else { return nil }
        let rest = userAgent[start.upperBound...]
        let end = rest.range(of: " Build/")?.lowerBound ?? rest.lastIndex(of: ")") ?? rest.endIndex
        let model = rest[..<end].prefix(64).trimmingCharacters(in: .whitespaces)
        return model.isEmpty ? nil : model
    }

    static let maximumHeadBytes = 64 * 1024
    /// A name that no network has: only a device whose automatic proxy file comes from here reaches it.
    static let checkHost = "network-sharing.trail.invalid"
    static let deviceCookie = "trail-device"

    /// A browser showing a page, not the system fetching the automatic proxy file (the system sends no
    /// `text/html`, or no browser's user agent).
    var isBrowser: Bool { userAgent.hasPrefix("Mozilla/") && accept.contains("text/html") }

    /// Nil when the head is not HTTP/1 or names no usable target. `head` ends before the blank line.
    init?(head: some Collection<UInt8>) {
        guard let text = String(bytes: head, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        // A stray line break or NUL would read differently on the server.
        guard !lines.contains(where: { $0.utf8.contains { ($0 < 0x20 && $0 != 0x09) || $0 == 0x7F } }) else { return nil }
        let start = lines[0].split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard start.count == 3, start[2].hasPrefix("HTTP/1."), !start[0].isEmpty else { return nil }
        let fields = lines.dropFirst().compactMap { line -> (name: String, line: String, value: String)? in
            guard let colon = line.firstIndex(of: ":") else { return nil }
            return (
                line[..<colon].trimmingCharacters(in: .whitespaces).lowercased(), line,
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            )
        }
        method = start[0]
        host = (fields.first { $0.name == "host" }?.value ?? "").lowercased().split(separator: ":").first.map(String.init) ?? ""
        userAgent = fields.first { $0.name == "user-agent" }?.value ?? ""
        accept = fields.first { $0.name == "accept" }?.value ?? ""
        acceptLanguage = fields.first { $0.name == "accept-language" }?.value ?? ""
        deviceCode = fields.filter { $0.name == "cookie" }
            .flatMap { $0.value.split(separator: ";") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.hasPrefix(Self.deviceCookie + "=") }
            .map { String($0.dropFirst(Self.deviceCookie.count + 1)) }

        if method == "CONNECT" {
            guard let authority = Self.authority(start[1], defaultPort: 443) else { return nil }
            target = .tunnel(host: authority.host, port: authority.port)
        } else if start[1].hasPrefix("/") {
            target = .local(path: String(start[1].prefix { $0 != "?" && $0 != "#" }))
        } else if start[1].lowercased().hasPrefix("http://") {
            let rest = start[1].dropFirst("http://".count)
            let name = rest.prefix { $0 != "/" && $0 != "?" }
            guard let authority = Self.authority(String(name), defaultPort: 80) else { return nil }
            var path = String(rest.dropFirst(name.count))
            if !path.hasPrefix("/") { path = "/" + path }
            if authority.host == Self.checkHost {
                target = .check(code: String(path.dropFirst()))
                return
            }
            // One request per connection: the next one may be for another server. The server is the URL's, which
            // was checked, not what the Host field says.
            let replaced: Set<String> = ["host", "connection", "proxy-connection", "proxy-authorization", "keep-alive"]
            let kept = fields.filter { !replaced.contains($0.name) }.map(\.line)
            let lines = ["\(method) \(path) \(start[2])", "Host: \(name)"] + kept + ["Connection: close", "", ""]
            target = .forward(host: authority.host, port: authority.port, head: Array(lines.joined(separator: "\r\n").utf8))
        } else {
            return nil
        }
    }

    /// `host` or `host:port`. An IPv6 literal is not a name in anyone's domain list: nil.
    private static func authority(_ text: String, defaultPort: Int) -> (host: String, port: Int)? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        let host = parts[0].lowercased()
        guard (1 ... 2).contains(parts.count), NetworkSharingDomains.isHostName(host) else { return nil }
        guard parts.count == 2 else { return (host, defaultPort) }
        guard let port = Int(parts[1]), (1 ... 65535).contains(port) else { return nil }
        return (host, port)
    }
}

/// What the listener does with a connection.
enum NetworkSharingAnswer: Equatable, Sendable {
    /// Write these bytes and close.
    case respond([UInt8])
    /// Connect to the server and relay. `preface` goes to the server first (plain HTTP); without it the
    /// device is told the tunnel is open.
    case relay(deviceID: String, host: String, port: Int, preface: [UInt8]?)
}
