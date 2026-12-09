import Foundation
import Synchronization

@testable import TrailIOSDevice

/// A scripted `IOSDeviceByteTransport`: every DTX message the client writes goes to `script`, whose returned
/// byte blocks are delivered to the client. `silent` swallows writes (no answer).
final class FakeByteTransport: IOSDeviceByteTransport, @unchecked Sendable {
    typealias Script = @Sendable (DTXMessage) -> [Data]

    let incoming: AsyncThrowingStream<Data, Error>
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private let state = Mutex(State())
    private let script: Script

    private struct State {
        var decoder = DTXStreamDecoder()
        var written: [DTXMessage] = []
        var closed = false
    }

    init(script: @escaping Script = { _ in [] }) {
        (incoming, continuation) = AsyncThrowingStream.makeStream(of: Data.self)
        self.script = script
    }

    var written: [DTXMessage] { state.withLock { $0.written } }
    var isClosed: Bool { state.withLock { $0.closed } }
    var selectors: [String] { written.compactMap(\.selector) }

    func write(_ data: Data) async throws {
        let messages: [DTXMessage] = state.withLock { state in
            guard let decoded = try? state.decoder.feed(data) else { return [] }
            state.written += decoded
            return decoded
        }
        for message in messages { for block in script(message) { continuation.yield(block) } }
    }

    func push(_ data: Data) { continuation.yield(data) }
    func endFromPeer() { continuation.finish() }

    func close() async {
        state.withLock { $0.closed = true }
        continuation.finish()
    }
}

enum RemoteAXScripts {
    /// Answers the handshake the way the phone does: its own capabilities and `hostAPIVersion` question, and the
    /// `deviceAPIVersion` reply (26).
    static func handshake(_ message: DTXMessage) -> [Data]? {
        switch message.selector {
        case "deviceAPIVersion":
            return [
                DTXCodec.encode(
                    DTXMessage(
                        identifier: message.identifier, conversationIndex: 1, kind: DTXMessage.result,
                        payload: KeyedArchive.encode(.integer(26))))
            ]
        case "_notifyOfPublishedCapabilities:":
            return [DTXCodec.invoke(identifier: 100, selector: "hostAPIVersion", expectsReply: true)]
        default:
            return nil
        }
    }
}
