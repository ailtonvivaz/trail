import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import HTTPTypes
import OpenAPIRuntime

struct DaemonEndpoint: Sendable, Hashable {
    let baseURL: URL
    let canonicalHost: String
    /// The loopback listener's credential; empty on the remote listener, which authenticates by
    /// the client certificate in `transport`.
    let bearerToken: String
    let daemonBootID: String
    let processID: Int32
    let protocolVersion: TrailProtocolVersion
/// URL sessions that carry TLS pinning and the client identity (Trail Mobile); nil uses the
    /// system sessions, as on loopback.
    var transport: DaemonTransport? = nil
    /// The client's display name (`TrailClientIdentity.name`), sent as `X-Trail-Client-Name` on
    /// every request and upgrade made with this endpoint. Nil sends no header.
    var clientName: String? = nil

    /// The session REST calls and WebSockets go through.
    var urlSession: URLSession { transport?.standard ?? Self.loopbackSession }

    /// A screen reader command keeps its connection until the phrase it caused is heard. With the
    /// system's six per host, quick commands would hold back every other request to the daemon.
    private static let loopbackSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.httpMaximumConnectionsPerHost = 32
        return URLSession(configuration: configuration)
    }()

    /// Adds the loopback bearer token, when there is one.
    func authorize(_ request: inout URLRequest) {
        guard !bearerToken.isEmpty else { return }
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
    }

    var authorizationMiddlewares: [any ClientMiddleware] {
        bearerToken.isEmpty ? [] : [BearerAuthorizationMiddleware(token: bearerToken)]
    }

    /// This endpoint for a client that goes by `name`.
    func naming(_ name: String?) -> DaemonEndpoint {
        var copy = self
        copy.clientName = name
        return copy
    }
}

/// `X-Trail-Client-Name`: the client's display name, UTF-8 percent-encoded (RFC 3986 unreserved
/// characters stay as they are), at most `TrailClientIdentity.maximumNameBytes` bytes before encoding.
enum TrailClientNameHeader {
    static let name = "X-Trail-Client-Name"

    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    static func value(for clientName: String?) -> String? {
        guard let clientName, let sanitized = TrailClientIdentity.sanitizedName(clientName) else { return nil }
        return sanitized.addingPercentEncoding(withAllowedCharacters: unreserved)
    }

    /// Adds the header to a WebSocket upgrade (or any URLRequest) when the endpoint has a name.
    static func apply(_ endpoint: DaemonEndpoint, to request: inout URLRequest) {
        guard let value = value(for: endpoint.clientName) else { return }
        request.setValue(value, forHTTPHeaderField: name)
    }
}

extension DaemonEndpoint {
    /// The middlewares every REST client of this endpoint carries: loopback bearer token, client name,
    /// and the call confirmation header.
    var clientMiddlewares: [any ClientMiddleware] {
        authorizationMiddlewares
            + (ClientNameMiddleware(endpoint: self).map { [$0] } ?? [])
            + [CallConfirmationMiddleware()]
    }
}

struct BearerAuthorizationMiddleware: ClientMiddleware {
    let token: String

    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        var authorized = request
        authorized.headerFields[.authorization] = "Bearer \(token)"
        return try await next(authorized, body, baseURL)
    }
}

/// Sends `X-Trail-Client-Name` on every REST request of one endpoint.
struct ClientNameMiddleware: ClientMiddleware {
    let value: String

    init?(endpoint: DaemonEndpoint) {
        guard let value = TrailClientNameHeader.value(for: endpoint.clientName) else { return nil }
        self.value = value
    }

    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        var named = request
        if let field = HTTPField.Name(TrailClientNameHeader.name) {
            named.headerFields[field] = value
        }
        return try await next(named, body, baseURL)
    }
}

/// Sends `Trail-Confirm: true` on a REST request made while `TrailCallConfirmation.isConfirmed` is set.
/// Reads the TaskLocal at interception time, so only the calls made inside `withValue(true)` carry it.
struct CallConfirmationMiddleware: ClientMiddleware {
    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        guard TrailCallConfirmation.isConfirmed,
              let field = HTTPField.Name(TrailCallConfirmation.headerName)
        else {
            return try await next(request, body, baseURL)
        }
        var confirmed = request
        confirmed.headerFields[field] = "true"
        return try await next(confirmed, body, baseURL)
    }
}
