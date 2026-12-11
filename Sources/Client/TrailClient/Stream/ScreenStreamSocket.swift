import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

typealias ScreenStreamSocketMessage = DaemonWebSocketMessage

protocol ScreenStreamSocket: AnyObject, Sendable {
    func send(text: String) async throws
    func receive() async throws -> ScreenStreamSocketMessage
    func close() async
}

protocol ScreenStreamSocketFactory: Sendable {
    func connect(
        to endpoint: DaemonEndpoint,
        timeoutNanoseconds: UInt64
    ) async throws -> any ScreenStreamSocket
}

struct SystemScreenStreamSocketFactory: ScreenStreamSocketFactory {
    func connect(
        to endpoint: DaemonEndpoint,
        timeoutNanoseconds: UInt64
    ) async throws -> any ScreenStreamSocket {
        try await DaemonWebSocketChannel.screenStream.connect(
            to: endpoint,
            timeout: max(0.001, min(3, Double(timeoutNanoseconds) / 1_000_000_000))
        )
    }
}

extension DaemonWebSocket: ScreenStreamSocket {}
