import Foundation
import TrailRuntime

/// One H.264 access unit emitted by the Android producer before runtime epoch/sequence assignment.
package struct AndroidScreenStreamPacket: Sendable, Hashable {
    package let kind: ScreenStreamChunkKind
    package let format: ScreenStreamFormat
    package let capturedAtMonotonicNanoseconds: UInt64
    package let geometry: ScreenGeometry
    package let payload: Data

    package init(
        kind: ScreenStreamChunkKind,
        format: ScreenStreamFormat,
        capturedAtMonotonicNanoseconds: UInt64,
        geometry: ScreenGeometry,
        payload: Data
    ) {
        self.kind = kind
        self.format = format
        self.capturedAtMonotonicNanoseconds = capturedAtMonotonicNanoseconds
        self.geometry = geometry
        self.payload = payload
    }
}

/// A bounded visual sample emitted independently from the encoded delivery path.
package struct AndroidScreenStreamVisualFrame: Sendable, Hashable {
    package let capturedAtMonotonicNanoseconds: UInt64
    package let geometry: ScreenGeometry
    package let luma: Data

    package init(capturedAtMonotonicNanoseconds: UInt64, geometry: ScreenGeometry, luma: Data) {
        self.capturedAtMonotonicNanoseconds = capturedAtMonotonicNanoseconds
        self.geometry = geometry
        self.luma = luma
    }
}

package enum AndroidScreenStreamSourceEvent: Sendable, Hashable {
    case packet(AndroidScreenStreamPacket)
    case visual(AndroidScreenStreamVisualFrame)
    case statistics(ScreenStreamProducerStatistics)
}

/// Narrow producer seam implemented by the Emulator's gRPC frame source.
///
/// The source owns capture/encoding details. The hub owns Trail epochs, subscriber isolation,
/// bounded buffering, decoder resynchronization, and visual-observation ownership.
/// Event and terminal callbacks are serialized in source order and are never invoked concurrently.
package protocol AndroidScreenStreamSourcing: Sendable {
    func start(
        declaredGeometry: ScreenGeometry,
        onEvent: @escaping @Sendable (AndroidScreenStreamSourceEvent) -> Void,
        onTerminal: @escaping @Sendable (TrailError) -> Void
    ) throws

    /// Requests SPS/PPS followed by an IDR. Implementations must coalesce concurrent requests.
    func requestKeyframe()

    /// Requests or schedules a fresh visual sample without queueing every source frame.
    func requestVisualSample()

    /// Stops every producer-owned process, reverse mapping, socket and temporary artifact, then
    /// proves their absence. Repeated calls must await the same idempotent teardown.
    func stop() async -> SessionTeardownReport

    /// Re-runs cleanup and absence probes after an inconclusive stop. It never starts, resets, or
    /// adopts a producer and must remain scoped to the resources captured by this source instance.
    func recoverAbsence(guestSerial: String?) async -> SessionTeardownReport

    /// The producer's control channel once its socket is connected and the size of the video it
    /// encodes is known, waiting at most the producer's startup deadline. Only a started source
    /// has one; the Emulator's gRPC source has none (its input goes through gRPC).
    func controlTarget() async throws -> AndroidStreamControlTarget
}

extension AndroidScreenStreamSourcing {
    package func controlTarget() async throws -> AndroidStreamControlTarget {
        throw TrailError(
            code: .capabilityUnavailable,
            message: "This Android screen stream producer has no control channel.",
            details: [.init(key: "capability", value: "streamControl")]
        )
    }
}

/// Where a producer with a control socket (scrcpy, a physical device) injects input: positional
/// events are in `videoPixelSize`, the frame the producer encodes now (scrcpy drops any other
/// size). Each element of `send` is one whole wire message, written in order.
package struct AndroidStreamControlTarget: Sendable {
    package let videoPixelSize: ScreenPixelSize
    /// The control connection, unique in the process: state the device keeps per connection (a
    /// scrcpy UHID keyboard is destroyed with its socket) is tied to it.
    package let channel: UInt64
    package let send: @Sendable ([Data]) async throws -> Void

    package init(
        videoPixelSize: ScreenPixelSize,
        channel: UInt64 = 0,
        send: @escaping @Sendable ([Data]) async throws -> Void
    ) {
        self.videoPixelSize = videoPixelSize
        self.channel = channel
        self.send = send
    }
}

/// The mirror on a host without VideoToolbox: the Emulator's frames are encoded on the Mac's
/// hardware, so elsewhere the Android adapter runs without a mirror and says so.
// periphery:ignore - used in the non-VideoToolbox (#else) branch of AndroidEmulatorDeviceProvider
package struct AndroidUnavailableScreenStreamSource: AndroidScreenStreamSourcing {
    package init() {}

    package func start(
        declaredGeometry _: ScreenGeometry,
        onEvent _: @escaping @Sendable (AndroidScreenStreamSourceEvent) -> Void,
        onTerminal _: @escaping @Sendable (TrailError) -> Void
    ) throws {
        throw TrailError(
            code: .capabilityUnavailable,
            message: "The Android mirror is encoded with VideoToolbox and needs macOS.",
            details: [.init(key: "capability", value: "screenStream")]
        )
    }

    package func requestKeyframe() {}
    package func requestVisualSample() {}
    package func stop() async -> SessionTeardownReport { SessionTeardownReport(resourceAbsenceProven: true) }
    package func recoverAbsence(guestSerial: String?) async -> SessionTeardownReport { SessionTeardownReport(resourceAbsenceProven: true) }
}
