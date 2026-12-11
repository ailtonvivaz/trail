import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

typealias LogFollowSocketMessage = DaemonWebSocketMessage

protocol LogFollowSocket: AnyObject, Sendable {
    func send(text: String) async throws
    func receive() async throws -> LogFollowSocketMessage
    func close() async
}

protocol LogFollowSocketFactory: Sendable {
    func connect(to endpoint: DaemonEndpoint) async throws -> any LogFollowSocket
}

struct SystemLogFollowSocketFactory: LogFollowSocketFactory {
    func connect(to endpoint: DaemonEndpoint) async throws -> any LogFollowSocket {
        try await DaemonWebSocketChannel.logFollow.connect(to: endpoint)
    }
}

extension DaemonWebSocket: LogFollowSocket {}
