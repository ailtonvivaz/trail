import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

typealias SessionHoldSocketMessage = DaemonWebSocketMessage

protocol SessionHoldSocket: Sendable {
    func send(text: String) async throws
    func receive() async throws -> SessionHoldSocketMessage
    func close() async
}

protocol SessionHoldSocketFactory: Sendable {
    func connect(to endpoint: DaemonEndpoint) async throws -> any SessionHoldSocket
}

struct SystemSessionHoldSocketFactory: SessionHoldSocketFactory {
    func connect(to endpoint: DaemonEndpoint) async throws -> any SessionHoldSocket {
        try await DaemonWebSocketChannel.sessionHold.connect(to: endpoint)
    }
}

extension DaemonWebSocket: SessionHoldSocket {}
