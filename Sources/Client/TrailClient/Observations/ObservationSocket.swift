import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

typealias ObservationSocketMessage = DaemonWebSocketMessage

protocol ObservationSocket: AnyObject, Sendable {
    func send(text: String) async throws
    func receive() async throws -> ObservationSocketMessage
    func close() async
}

protocol ObservationSocketFactory: Sendable {
    func connect(to endpoint: DaemonEndpoint, path: String) async throws -> any ObservationSocket
}

struct SystemObservationSocketFactory: ObservationSocketFactory {
    func connect(to endpoint: DaemonEndpoint, path: String) async throws -> any ObservationSocket {
        try await DaemonWebSocketChannel.observation.connect(to: endpoint, path: path)
    }
}

extension DaemonWebSocket: ObservationSocket {}
