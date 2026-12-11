import Foundation
import TrailHost
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import TrailLogging

/// Minimal HTTP seam so the Metro client can be tested without a server.
public protocol MetroHTTPFetching: Sendable {
    /// GET without an `Origin`; returns body and status, throws on transport failure.
    func get(_ url: URL) async throws -> (Data, Int)
}

/// Reads Metro's inspector endpoints. Stateless and cheap: no debugger session is opened, so
/// detection never takes a debugger slot from the developer.
public struct MetroInspectorClient: Sendable {
    private let http: any MetroHTTPFetching

    public init(http: any MetroHTTPFetching = URLSessionMetroHTTP()) {
        self.http = http
    }

    /// The targets Metro lists, or nil when nothing Metro-like answers at this endpoint.
    public func targets(at endpoint: MetroEndpoint) async -> [MetroTarget]? {
        do {
            let (status, statusCode) = try await http.get(endpoint.baseURL.appending(path: "status"))
            guard statusCode == 200, String(decoding: status, as: UTF8.self).contains("packager-status:running") else {
                return nil
            }
            let (list, listCode) = try await http.get(endpoint.baseURL.appending(path: "json/list"))
            guard listCode == 200 else { return nil }
            return try JSONDecoder().decode([MetroTarget].self, from: list)
        } catch {
            // Expected when no Metro is running; the caller reports `noMetro`.
            ReactNativeLog.inspector.debug(
                "Metro not reachable at \(endpoint.description, privacy: .private): \(error: error)"
            )
            return nil
        }
    }
}

/// `URLSession` transport: ephemeral, short timeout, and never through a system proxy (Trail's
/// own MITM proxy must not see its traffic to Metro).
///
/// No `Origin`: the React Native CLI's Metro answers 500 "Unauthorized request" to an origin it
/// does not expect (`http://127.0.0.1:<port>` included), while a request without one — a
/// non-browser client — passes on both Metro and Expo. Only the debugger WebSocket sends an
/// origin, the one Expo requires (``CDPConnection/open(target:origin:)``).
public struct URLSessionMetroHTTP: MetroHTTPFetching {
    private let session: URLSession

    public init(timeout: TimeInterval = 0.5) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = URLSessionTimeout.host(timeout)
        configuration.timeoutIntervalForResource = URLSessionTimeout.host(timeout * 2)
        configuration.connectionProxyDictionary = [:]
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: configuration)
    }

    public func get(_ url: URL) async throws -> (Data, Int) {
        let request = URLRequest(url: url)
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}

enum ReactNativeLog {
    static let inspector = TrailLogger(.tools, "react-native")
}
