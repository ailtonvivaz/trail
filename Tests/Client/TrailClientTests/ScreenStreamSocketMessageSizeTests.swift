#if canImport(Network)
import Foundation
import Network
import Testing
@testable import TrailClient

/// A loopback WebSocket server that sends one binary message of each requested size to the
/// first client that connects.
private final class LoopbackBinaryServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "loopback-binary-server")
    private let sizes: [Int]
    private var connection: NWConnection?

    init(sizes: [Int]) throws {
        self.sizes = sizes
        let parameters = NWParameters.tcp
        let websocket = NWProtocolWebSocket.Options()
        websocket.maximumMessageSize = 0
        parameters.defaultProtocolStack.applicationProtocols.insert(websocket, at: 0)
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters, on: .any)
    }

    func start() async throws -> UInt16 {
        let sizes = sizes
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.connection = connection
            connection.start(queue: self.queue)
            for (index, size) in sizes.enumerated() {
                var bytes = Data(count: size)
                for offset in stride(from: 0, to: size, by: 4_099) {
                    bytes[offset] = UInt8(truncatingIfNeeded: offset &+ index)
                }
                let metadata = NWProtocolWebSocket.Metadata(opcode: .binary)
                let context = NWConnection.ContentContext(identifier: "m\(index)", metadata: [metadata])
                connection.send(content: bytes, contentContext: context, isComplete: true, completion: .idempotent)
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            let gate = ResumeOnce(continuation)
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: gate.resume(.success(listener.port?.rawValue ?? 0))
                case let .failed(error): gate.resume(.failure(error))
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        connection?.cancel()
        listener.cancel()
    }

    static func expected(size: Int, index: Int) -> Data {
        var bytes = Data(count: size)
        for offset in stride(from: 0, to: size, by: 4_099) {
            bytes[offset] = UInt8(truncatingIfNeeded: offset &+ index)
        }
        return bytes
    }
}

private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<UInt16, any Error>?
    init(_ continuation: CheckedContinuation<UInt16, any Error>) { self.continuation = continuation }
    func resume(_ result: Result<UInt16, any Error>) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

@Suite("Screen stream socket message size")
struct ScreenStreamSocketMessageSizeTests {
    private func connect(port: UInt16) -> FoundationScreenStreamSocket {
        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/")!)
        request.timeoutInterval = 5
        return FoundationScreenStreamSocket(request: request, session: URLSession(configuration: .ephemeral))
    }

    @Test(
        "binary messages up to the largest valid TRS1 message arrive intact",
        .timeLimit(.minutes(1))
    )
    func acceptsEveryValidSize() async throws {
        let largest = ScreenStreamBinaryLimits.maximumMessageBytes
        #expect(largest == 8_388_652)
        let sizes = [1_048_576, 1_048_577, largest]
        let server = try LoopbackBinaryServer(sizes: sizes)
        let port = try await server.start()
        defer { server.stop() }
        let socket = connect(port: port)

        for (index, size) in sizes.enumerated() {
            guard case let .binary(data) = try await socket.receive() else {
                Issue.record("expected a binary message for \(size) bytes")
                continue
            }
            #expect(data.count == size)
            #expect(data == LoopbackBinaryServer.expected(size: size, index: index))
        }
        await socket.close()
    }

    @Test("a message above the codec ceiling is a non-retryable protocol error", .timeLimit(.minutes(1)))
    func refusesOversizedMessage() async throws {
        let server = try LoopbackBinaryServer(sizes: [ScreenStreamBinaryLimits.maximumMessageBytes + 1])
        let port = try await server.start()
        defer { server.stop() }
        let socket = connect(port: port)

        do {
            _ = try await socket.receive()
            Issue.record("the oversized message was delivered")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
            #expect(!error.retryable)
        }
        await socket.close()
    }
}
#endif
