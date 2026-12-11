import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

typealias NetworkEventSocketMessage = DaemonWebSocketMessage

protocol NetworkEventSocket: Sendable {
    func send(text: String) async throws
    func receive() async throws -> NetworkEventSocketMessage
    func close() async
}

protocol NetworkEventSocketFactory: Sendable {
    func connect(to endpoint: DaemonEndpoint) async throws -> any NetworkEventSocket
}

struct SystemNetworkEventSocketFactory: NetworkEventSocketFactory {
    func connect(to endpoint: DaemonEndpoint) async throws -> any NetworkEventSocket {
        try await DaemonWebSocketChannel.networkEvents.connect(to: endpoint)
    }
}

extension DaemonWebSocket: NetworkEventSocket {}
