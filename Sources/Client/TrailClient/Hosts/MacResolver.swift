#if canImport(Network) && canImport(Security)
import Foundation
import Network
import TrailLogging

/// Turns a Bonjour service into the host and port `TrailClient` connects to. A browse result only
/// names the service; the address comes from a TCP connection to it, whose path reports the
/// resolved remote endpoint (the system does the DNS-SD resolve and the Local Network check).
/// The remote listener accepts local IPv4 addresses. The resolver closes the TCP
/// connection after reading the endpoint. The caller uses the resolved route for TLS and HTTP.
public enum MacResolver {
    public struct Resolved: Sendable {
        public let host: String
        public let port: Int
    }

    private static let log = TrailLogger(.client, "bonjour")

    public static func resolve(_ endpoint: NWEndpoint, timeout: Duration = .seconds(8)) async throws -> Resolved {
        let parameters = NWParameters.tcp
        if let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4
        }
        let connection = NWConnection(to: endpoint, using: parameters)
        let box = ResolveBox()
        let deadline = Task {
            try await Task.sleep(for: timeout)
            box.finish(.failure(TrailClientError(code: .daemonUnavailable, message: "The computer did not answer in time.")))
        }
        // The connection closes however the wait ends.
        defer {
            deadline.cancel()
            connection.stateUpdateHandler = nil
            connection.cancel()
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.install(continuation)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if case let .hostPort(host, port)? = connection.currentPath?.remoteEndpoint {
                            box.finish(.success(Resolved(host: Self.text(host), port: Int(port.rawValue))))
                        } else {
                            box.finish(.failure(TrailClientError(code: .daemonUnavailable, message: "The computer's address did not resolve.")))
                        }
                    case let .failed(error), let .waiting(error):
                        Self.log.debug("Resolving the computer's address failed.", ["error": .error(error)])
                        box.finish(.failure(error))
                    default:
                        break
                    }
                }
                connection.start(queue: .main)
            }
        } onCancel: {
            box.finish(.failure(CancellationError()))
        }
    }

    /// `192.168.1.5%en0` -> `192.168.1.5`: the interface scope is not part of the host.
    private static func text(_ host: NWEndpoint.Host) -> String {
        let description = "\(host)"
        return String(description.prefix { $0 != "%" })
    }
}

/// Resumes the resolve exactly once, whichever of ready, failure, timeout or cancel comes first.
private final class ResolveBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<MacResolver.Resolved, any Error>?
    private var result: Result<MacResolver.Resolved, any Error>?

    func install(_ continuation: CheckedContinuation<MacResolver.Resolved, any Error>) {
        lock.lock()
        let result = self.result
        if result == nil { self.continuation = continuation }
        lock.unlock()
        if let result { continuation.resume(with: result) }
    }

    func finish(_ result: Result<MacResolver.Resolved, any Error>) {
        lock.lock()
        guard self.result == nil else {
            lock.unlock()
            return
        }
        self.result = result
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}
#endif
