import Foundation

/// Deep links the Trail Desktop handles (`trail://...`). Producers (CLI, MCP) open them
/// with the system `open`; the Desktop reads the id and shows the matching screen.
///
/// A link never carries a secret: the pairing link holds only the attempt id, and the Desktop reads
/// the QR payload from the daemon, as the CLI and MCP do.
public enum TrailDesktopLink {
    public static let scheme = "trail"

    /// `trail://pairing?id=<id>`: the Desktop shows the QR of an attempt that waits for the scan.
    public static func pairing(id: String) -> URL {
        link(host: "pairing", id: id)
    }

    /// `trail://device?id=<deviceId>`.
    public static func device(id: String) -> URL {
        link(host: "device", id: id)
    }

    /// `trail://update?install=1&token=<token>`: the Desktop installs the newest release
    /// (Sparkle) and relaunches. Opened by `trail update --confirm` in the app that holds the running
    /// CLI. The token is the one-time `TrailUpdateRequestToken` the CLI wrote to the data folder: a
    /// link from anywhere else cannot carry it, so a web page cannot trigger the install.
    public static func updateInstall(token: String) -> URL {
        var components = URLComponents()
        components.scheme = scheme
        components.host = "update"
        components.queryItems = [
            URLQueryItem(name: "install", value: "1"),
            URLQueryItem(name: "token", value: token),
        ]
        guard let url = components.url else {
            preconditionFailure("A \(scheme) update link is always a valid URL.")
        }
        return url
    }

    /// Opens the link with `/usr/bin/open` (macOS), in `application` when given (`open -a`), so a
    /// machine with several Trail builds hands the link to the one the caller runs from. Throws
    /// `TrailClientError(.capabilityUnavailable)` elsewhere and when `open` exits non-zero.
    public static func open(_ url: URL, application: URL? = nil) throws {
        #if os(macOS)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = (application.map { ["-a", $0.path] } ?? []) + [url.absoluteString]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw openFailure()
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw openFailure() }
        #else
        throw TrailClientError(
            code: .capabilityUnavailable,
            message: "Trail Desktop is available on macOS only."
        )
        #endif
    }

    private static func openFailure() -> TrailClientError {
        TrailClientError(code: .capabilityUnavailable, message: "Trail Desktop could not be opened.")
    }

    private static func link(host: String, id: String) -> URL {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.queryItems = [URLQueryItem(name: "id", value: id)]
        guard let url = components.url else {
            preconditionFailure("A \(scheme) link with host \(host) is always a valid URL.")
        }
        return url
    }
}
