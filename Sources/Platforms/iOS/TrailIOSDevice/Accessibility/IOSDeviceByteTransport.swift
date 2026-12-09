import Foundation

/// A raw duplex byte channel to one service of the phone, opened over the generation's tunnel. The FFI-backed
/// one lives in `TrailIOSDeviceIDevice`; the Swift side owns the protocol above it.
public protocol IOSDeviceByteTransport: Sendable {
    /// Blocks of bytes as the phone sends them, at arbitrary boundaries. Finishes when the peer closes and
    /// throws when the link breaks.
    var incoming: AsyncThrowingStream<Data, Error> { get }
    /// Queues bytes for the phone. Throws `IOSDeviceByteTransportFailure`.
    func write(_ data: Data) async throws
    /// Closes the channel. Idempotent.
    func close() async
}

public enum IOSDeviceByteTransportFailure: Error, Sendable, Hashable {
    /// The service is not offered by the phone (for example the developer disk image is not mounted).
    case serviceUnavailable(String)
    /// The write queue is full.
    case backpressure
    case closed(String)
}

/// Opens the `remoteAXService` channel of a generation.
public protocol IOSDeviceRemoteAXOpening: Sendable {
    /// Opens within `timeout`; callers use the same remaining budget for the following handshake.
    func openRemoteAX(timeout: Duration) async throws -> any IOSDeviceByteTransport
}

extension IOSDeviceGeneration {
    /// The generation as a remote-AX opener, when it is one.
    var remoteAXOpener: (any IOSDeviceRemoteAXOpening)? { self as? any IOSDeviceRemoteAXOpening }
}
