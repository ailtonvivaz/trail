import Crypto
import Foundation

public enum VisualObservationLimits {
    public static let sampleWidth = 32
    public static let sampleHeight = 32
    public static let sampleByteCount = sampleWidth * sampleHeight
    public static let maximumDifferencePermille: UInt16 = 1_000
}

public struct PlatformVisualSample: Sendable, Hashable {
    public let epoch: ScreenStreamEpoch
    public let sequence: UInt64
    public let capturedAtMonotonicNanoseconds: UInt64
    public let geometry: ScreenGeometry
    public let luma: Data

    public init(
        epoch: ScreenStreamEpoch,
        sequence: UInt64,
        capturedAtMonotonicNanoseconds: UInt64,
        geometry: ScreenGeometry,
        luma: Data
    ) throws {
        guard sequence > 0 else {
            throw TrailError(
                code: .invalidArgument,
                message: "A visual observation sequence must be positive."
            )
        }
        guard luma.count == VisualObservationLimits.sampleByteCount else {
            throw TrailError(
                code: .invalidArgument,
                message: "A visual observation must contain exactly 1024 luma bytes."
            )
        }
        self.epoch = epoch
        self.sequence = sequence
        self.capturedAtMonotonicNanoseconds = capturedAtMonotonicNanoseconds
        self.geometry = geometry
        self.luma = luma
    }

    public func differencePermille(from other: PlatformVisualSample) -> UInt16 {
        guard geometry == other.geometry else {
            return VisualObservationLimits.maximumDifferencePermille
        }
        var total: UInt64 = 0
        luma.withUnsafeBytes { lhs in
            other.luma.withUnsafeBytes { rhs in
                for index in 0 ..< VisualObservationLimits.sampleByteCount {
                    total += UInt64(abs(Int(lhs[index]) - Int(rhs[index])))
                }
            }
        }
        let maximum = UInt64(255 * VisualObservationLimits.sampleByteCount)
        return UInt16(min(UInt64(1_000), (total * 1_000 + maximum / 2) / maximum))
    }
}

public struct VisualObservationReference: Codable, Sendable, Hashable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let mutationSequence: UInt64
    public let epoch: ScreenStreamEpoch
    public let sequence: UInt64
    public let fingerprint: String

    public init(
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        mutationSequence: UInt64,
        epoch: ScreenStreamEpoch,
        sequence: UInt64,
        fingerprint: String
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.mutationSequence = mutationSequence
        self.epoch = epoch
        self.sequence = sequence
        self.fingerprint = fingerprint
    }
}

public struct VisualObservation: Sendable, Hashable {
    public let reference: VisualObservationReference
    public let capturedAtMonotonicNanoseconds: UInt64
    public let geometry: ScreenGeometry
    package let sample: PlatformVisualSample

    public var epoch: ScreenStreamEpoch { reference.epoch }
    public var sequence: UInt64 { reference.sequence }
    public var fingerprint: String { reference.fingerprint }

    package init(
        sample: PlatformVisualSample,
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        mutationSequence: UInt64
    ) {
        self.sample = sample
        self.reference = VisualObservationReference(
            deviceID: deviceID,
            sessionID: sessionID,
            generation: generation,
            mutationSequence: mutationSequence,
            epoch: sample.epoch,
            sequence: sample.sequence,
            fingerprint: SHA256.hash(data: sample.luma)
                .map { String(format: "%02x", $0) }
                .joined()
        )
        self.capturedAtMonotonicNanoseconds = sample.capturedAtMonotonicNanoseconds
        self.geometry = sample.geometry
    }

    public func differencePermille(from other: VisualObservation) -> UInt16 {
        sample.differencePermille(from: other.sample)
    }
}

public protocol PlatformVisualObservationSubscription: Sendable {
    /// Returns the newest bounded sample. It does not dequeue every framebuffer callback.
    ///
    /// It returns promptly, throwing, when its task is cancelled: the synchronization deadline
    /// races this call and cannot end before the loser does, so a sample that takes seconds
    /// (a screenshot over USB) must not hold a cancelled caller.
    func latest() async throws -> PlatformVisualSample

    /// Synchronously releases the source observation owner. Repeated calls are idempotent.
    func cancel()
}

public protocol VisualOutputConnection: DeviceSessionConnection {
    func openVisualObservation() async throws -> any PlatformVisualObservationSubscription
}
