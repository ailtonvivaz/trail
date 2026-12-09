import CTrailIDevice
import Foundation
import Synchronization
import TrailIOSDevice
import TrailLogging

/// The generation as the opener of the phone's `remoteAXService` byte channel (ABI 12). The Swift side
/// owns the protocol above the bytes (DTX, NSKeyedArchive, AXP).
extension IDeviceGeneration: IOSDeviceRemoteAXOpening {
    func openRemoteAX(timeout: Duration) async throws -> any IOSDeviceByteTransport {
        let timeoutMilliseconds = UInt64(max(1, min(timeout.components.seconds * 1_000 + timeout.components.attoseconds / 1_000_000_000_000_000, 60_000)))
        let sink = IDeviceByteEventSink()
        // Rust cancels the service connection attempt at this budget; close waits for this call on the queue.
        let opened = await onTools { handle -> (IDeviceByteChannelHandle?, Data?) in
            let context = sink.retainForLibrary()
            var out: UnsafeMutablePointer<CChar>?
            let channel = trail_idevice_generation_remote_ax_open(handle.pointer, idevice_byte_event, context, timeoutMilliseconds, &out)
            return (channel.map(IDeviceByteChannelHandle.init(pointer:)), Self.string(out))
        }
        guard let opened else {
            sink.finish(throwing: nil)
            throw IOSDeviceByteTransportFailure.closed("The physical device session is closed.")
        }
        guard let handle = opened.0 else {
            sink.release()
            throw IDeviceRemoteAXTransport.failure(fromOpenJSON: opened.1)
        }
        return IDeviceRemoteAXTransport(handle: handle, sink: sink, queue: toolsQueue)
    }
}

/// A library byte-channel handle; whoever holds one serializes its use (`IDeviceRemoteAXTransport` keeps it
/// under a lock and a queue).
struct IDeviceByteChannelHandle: @unchecked Sendable {
    let pointer: OpaquePointer
}

/// Receives what the library's callback delivers (on its generation thread) and feeds the `incoming` stream.
/// Retained (and passed as the C context) from open until close returns, or until a failed open returns.
final class IDeviceByteEventSink: Sendable {
    private static let logger = TrailLogger(.ios, "idevice-remote-ax")

    let incoming: AsyncThrowingStream<Data, Error>
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private let retained = Mutex<Unmanaged<IDeviceByteEventSink>?>(nil)

    init() {
        (incoming, continuation) = AsyncThrowingStream<Data, Error>.makeStream(bufferingPolicy: .unbounded)
    }

    func retainForLibrary() -> UnsafeMutableRawPointer {
        let unmanaged = Unmanaged.passRetained(self)
        retained.withLock { $0 = unmanaged }
        return unmanaged.toOpaque()
    }

    /// Drops the library's reference; only after the library can no longer call back.
    func release() {
        retained.withLock { retained in
            retained?.release()
            retained = nil
        }
    }

    func deliver(kind: Int32, bytes: Data) {
        switch kind {
        case 1:
            continuation.yield(bytes)
        case 2:
            continuation.finish()
        case 3:
            // The library's own words (an error cause), never payload.
            Self.logger.debug("remote AX channel issue", ["detail": .private(String(decoding: bytes, as: UTF8.self))])
        default:
            Self.logger.debug("remote AX channel event of unknown kind", ["kind": .public(Int(kind))])
        }
    }

    func finish(throwing error: Error?) {
        if let error {
            continuation.finish(throwing: error)
        } else {
            continuation.finish()
        }
    }
}

/// An open `remoteAXService` byte channel over the FFI. Writes and the close run on the generation's `toolsQueue`
/// (concurrent), so the generation's close waits for them; the handle is taken under the lock by `close` and freed
/// outside it, because the library's close waits for the pump whose callback must never wait on this lock.
final class IDeviceRemoteAXTransport: IOSDeviceByteTransport, Sendable {
    private static let logger = TrailLogger(.ios, "idevice-remote-ax")

    let incoming: AsyncThrowingStream<Data, Error>
    private let state: Mutex<IDeviceByteChannelHandle?>
    private let queue: DispatchQueue
    private let sink: IDeviceByteEventSink

    init(handle: IDeviceByteChannelHandle, sink: IDeviceByteEventSink, queue: DispatchQueue) {
        state = Mutex(handle)
        incoming = sink.incoming
        self.sink = sink
        self.queue = queue
    }

    func write(_ data: Data) async throws {
        let outcome: Data?? = await withCheckedContinuation { continuation in
            queue.async {
                // Read under the lock, called outside it: `close` runs as a barrier on this queue, so it
                // cannot free the handle under a write in flight.
                guard let handle = self.state.withLock({ $0 }) else {
                    continuation.resume(returning: .none)
                    return
                }
                var out: UnsafeMutablePointer<CChar>?
                let queued = data.withUnsafeBytes { raw in
                    trail_idevice_byte_channel_write(
                        handle.pointer, raw.bindMemory(to: UInt8.self).baseAddress, raw.count, &out
                    )
                }
                let json = IDeviceGeneration.string(out)
                continuation.resume(returning: .some(queued ? nil : (json ?? Data())))
            }
        }
        guard let outcome else { throw IOSDeviceByteTransportFailure.closed("The channel is closed.") }
        if let json = outcome { throw Self.failure(fromJSON: json) }
    }

    func close() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async(flags: .barrier) {
                // `barrier` waits for the writes in flight before the handle is freed.
                if let handle = self.state.withLock({ handle in
                    defer { handle = nil }
                    return handle
                }) {
                    trail_idevice_byte_channel_close(handle.pointer)
                    self.sink.release()
                }
                self.sink.finish(throwing: nil)
                continuation.resume()
            }
        }
    }

    deinit {
        // A channel dropped without close (a bug): end it rather than leave the service connected. The library
        // close blocks, and this may run on any thread, the generation thread included: hop to the queue.
        if let handle = state.withLock({ $0 }) {
            Self.logger.warning("remote AX channel dropped without close")
            let sink = sink
            queue.async(flags: .barrier) {
                trail_idevice_byte_channel_close(handle.pointer)
                sink.release()
            }
        }
    }

    /// The failure a `{"code","message"}` reply stands for.
    static func failure(fromJSON json: Data) -> IOSDeviceByteTransportFailure {
        let object = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any]
        let code = object?["code"] as? String ?? "unknown"
        let message = object?["message"] as? String ?? ""
        switch code {
        case "service_unavailable": return .serviceUnavailable(message)
        case "backpressure": return .backpressure
        default: return .closed(message.isEmpty ? code : "\(code): \(message)")
        }
    }

    static func failure(fromOpenJSON json: Data?) -> IOSDeviceByteTransportFailure {
        guard let json else { return .closed("The physical device library returned nothing.") }
        return failure(fromJSON: json)
    }
}

/// The C callback the library calls on its generation thread for a byte channel.
func idevice_byte_event(context: UnsafeMutableRawPointer?, kind: Int32, bytes: UnsafePointer<UInt8>?, length: Int) {
    guard let context else { return }
    // Copied here: the pointer is valid only during the call.
    let data = (bytes != nil && length > 0) ? Data(bytes: bytes!, count: length) : Data()
    Unmanaged<IDeviceByteEventSink>.fromOpaque(context).takeUnretainedValue().deliver(kind: kind, bytes: data)
}
