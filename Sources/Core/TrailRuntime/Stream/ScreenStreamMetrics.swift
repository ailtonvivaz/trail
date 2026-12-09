import Foundation
import Synchronization

public struct ScreenStreamDurationHistogram: Codable, Sendable, Hashable {
    public static let upperBoundNanoseconds: [UInt64] = [
        1_000_000,
        2_000_000,
        4_000_000,
        8_000_000,
        16_000_000,
        33_000_000,
        50_000_000,
        100_000_000,
        150_000_000,
        250_000_000,
        500_000_000,
        1_000_000_000,
        3_000_000_000,
        10_000_000_000,
        .max,
    ]

    public static let zero = ScreenStreamDurationHistogram(
        sampleCount: 0,
        totalNanoseconds: 0,
        maximumNanoseconds: 0,
        cumulativeBucketCounts: Array(repeating: 0, count: upperBoundNanoseconds.count),
        validated: ()
    )

    public let sampleCount: UInt64
    public let totalNanoseconds: UInt64
    public let maximumNanoseconds: UInt64
    public let cumulativeBucketCounts: [UInt64]

    public init(
        sampleCount: UInt64,
        totalNanoseconds: UInt64,
        maximumNanoseconds: UInt64,
        cumulativeBucketCounts: [UInt64]
    ) throws {
        try Self.validate(
            sampleCount: sampleCount,
            cumulativeBucketCounts: cumulativeBucketCounts
        )
        self.init(
            sampleCount: sampleCount,
            totalNanoseconds: totalNanoseconds,
            maximumNanoseconds: maximumNanoseconds,
            cumulativeBucketCounts: cumulativeBucketCounts,
            validated: ()
        )
    }

    public func adding(_ other: Self) -> Self {
        let counts = zip(cumulativeBucketCounts, other.cumulativeBucketCounts).map {
            ScreenStreamSaturating.add($0, $1)
        }
        return Self(
            sampleCount: ScreenStreamSaturating.add(sampleCount, other.sampleCount),
            totalNanoseconds: ScreenStreamSaturating.add(
                totalNanoseconds,
                other.totalNanoseconds
            ),
            maximumNanoseconds: max(maximumNanoseconds, other.maximumNanoseconds),
            cumulativeBucketCounts: counts,
            validated: ()
        )
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let sampleCount = try container.decode(UInt64.self, forKey: .sampleCount)
        let totalNanoseconds = try container.decode(UInt64.self, forKey: .totalNanoseconds)
        let maximumNanoseconds = try container.decode(UInt64.self, forKey: .maximumNanoseconds)
        let cumulativeBucketCounts = try container.decode(
            [UInt64].self,
            forKey: .cumulativeBucketCounts
        )
        try Self.validate(
            sampleCount: sampleCount,
            cumulativeBucketCounts: cumulativeBucketCounts
        )
        self.init(
            sampleCount: sampleCount,
            totalNanoseconds: totalNanoseconds,
            maximumNanoseconds: maximumNanoseconds,
            cumulativeBucketCounts: cumulativeBucketCounts,
            validated: ()
        )
    }

    fileprivate init(
        sampleCount: UInt64,
        totalNanoseconds: UInt64,
        maximumNanoseconds: UInt64,
        cumulativeBucketCounts: [UInt64],
        validated: Void
    ) {
        self.sampleCount = sampleCount
        self.totalNanoseconds = totalNanoseconds
        self.maximumNanoseconds = maximumNanoseconds
        self.cumulativeBucketCounts = cumulativeBucketCounts
    }

    private static func validate(
        sampleCount: UInt64,
        cumulativeBucketCounts: [UInt64]
    ) throws {
        guard cumulativeBucketCounts.count == upperBoundNanoseconds.count,
              cumulativeBucketCounts.last == sampleCount,
              zip(cumulativeBucketCounts, cumulativeBucketCounts.dropFirst())
              .allSatisfy({ $0 <= $1 })
        else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: [],
                debugDescription: "A screen-stream histogram requires 15 cumulative buckets whose final count equals sampleCount."
            ))
        }
    }
}

public struct ScreenStreamProducerStatistics: Codable, Sendable, Hashable {
    public let capturedFrameCount: UInt64
    public let coalescedFrameCount: UInt64
    public let producerDroppedFrameCount: UInt64
    public let encodedFrameCount: UInt64
    public let keyframeCount: UInt64
    public let encodedByteCount: UInt64
    public let stablePixelCopyCount: UInt64
    public let stablePixelCopiedByteCount: UInt64
    public let encodedPayloadMaterializationCount: UInt64
    public let encodedPayloadMaterializedByteCount: UInt64
    public let activeSourceCount: UInt64
    public let activeEncoderCount: UInt64
    public let activeSubscriberCount: UInt64
    public let registeredFramebufferCallbackCount: UInt64
    public let encodeInFlightCount: UInt64
    public let pendingFrameCount: UInt64
    public let captureToEncodeStartNanoseconds: ScreenStreamDurationHistogram
    public let encodeNanoseconds: ScreenStreamDurationHistogram

    public init(
        capturedFrameCount: UInt64 = 0,
        coalescedFrameCount: UInt64 = 0,
        producerDroppedFrameCount: UInt64 = 0,
        encodedFrameCount: UInt64 = 0,
        keyframeCount: UInt64 = 0,
        encodedByteCount: UInt64 = 0,
        stablePixelCopyCount: UInt64 = 0,
        stablePixelCopiedByteCount: UInt64 = 0,
        encodedPayloadMaterializationCount: UInt64 = 0,
        encodedPayloadMaterializedByteCount: UInt64 = 0,
        activeSourceCount: UInt64 = 0,
        activeEncoderCount: UInt64 = 0,
        activeSubscriberCount: UInt64 = 0,
        registeredFramebufferCallbackCount: UInt64 = 0,
        encodeInFlightCount: UInt64 = 0,
        pendingFrameCount: UInt64 = 0,
        captureToEncodeStartNanoseconds: ScreenStreamDurationHistogram = .zero,
        encodeNanoseconds: ScreenStreamDurationHistogram = .zero
    ) {
        self.capturedFrameCount = capturedFrameCount
        self.coalescedFrameCount = coalescedFrameCount
        self.producerDroppedFrameCount = producerDroppedFrameCount
        self.encodedFrameCount = encodedFrameCount
        self.keyframeCount = keyframeCount
        self.encodedByteCount = encodedByteCount
        self.stablePixelCopyCount = stablePixelCopyCount
        self.stablePixelCopiedByteCount = stablePixelCopiedByteCount
        self.encodedPayloadMaterializationCount = encodedPayloadMaterializationCount
        self.encodedPayloadMaterializedByteCount = encodedPayloadMaterializedByteCount
        self.activeSourceCount = activeSourceCount
        self.activeEncoderCount = activeEncoderCount
        self.activeSubscriberCount = activeSubscriberCount
        self.registeredFramebufferCallbackCount = registeredFramebufferCallbackCount
        self.encodeInFlightCount = encodeInFlightCount
        self.pendingFrameCount = pendingFrameCount
        self.captureToEncodeStartNanoseconds = captureToEncodeStartNanoseconds
        self.encodeNanoseconds = encodeNanoseconds
    }
}

public struct ScreenStreamSubscriberStatistics: Codable, Sendable, Hashable {
    public let droppedFrameCount: UInt64
    public let resynchronizationCount: UInt64
    public let bufferedChunkCount: UInt64
    public let bufferedByteCount: UInt64
    public let awaitingKeyframeCount: UInt64
    public let queueNanoseconds: ScreenStreamDurationHistogram
    public let firstSynchronizationPointNanoseconds: ScreenStreamDurationHistogram

    public init(
        droppedFrameCount: UInt64 = 0,
        resynchronizationCount: UInt64 = 0,
        bufferedChunkCount: UInt64 = 0,
        bufferedByteCount: UInt64 = 0,
        awaitingKeyframeCount: UInt64 = 0,
        queueNanoseconds: ScreenStreamDurationHistogram = .zero,
        firstSynchronizationPointNanoseconds: ScreenStreamDurationHistogram = .zero
    ) {
        self.droppedFrameCount = droppedFrameCount
        self.resynchronizationCount = resynchronizationCount
        self.bufferedChunkCount = bufferedChunkCount
        self.bufferedByteCount = bufferedByteCount
        self.awaitingKeyframeCount = awaitingKeyframeCount
        self.queueNanoseconds = queueNanoseconds
        self.firstSynchronizationPointNanoseconds = firstSynchronizationPointNanoseconds
    }

    public func adding(_ other: Self) -> Self {
        Self(
            droppedFrameCount: ScreenStreamSaturating.add(
                droppedFrameCount,
                other.droppedFrameCount
            ),
            resynchronizationCount: ScreenStreamSaturating.add(
                resynchronizationCount,
                other.resynchronizationCount
            ),
            bufferedChunkCount: ScreenStreamSaturating.add(
                bufferedChunkCount,
                other.bufferedChunkCount
            ),
            bufferedByteCount: ScreenStreamSaturating.add(bufferedByteCount, other.bufferedByteCount),
            awaitingKeyframeCount: ScreenStreamSaturating.add(
                awaitingKeyframeCount,
                other.awaitingKeyframeCount
            ),
            queueNanoseconds: queueNanoseconds.adding(other.queueNanoseconds),
            firstSynchronizationPointNanoseconds: firstSynchronizationPointNanoseconds.adding(
                other.firstSynchronizationPointNanoseconds
            )
        )
    }
}

public struct ScreenStreamTransportStatistics: Codable, Sendable, Hashable {
    public static let zero = Self()

    public let writtenMediaCount: UInt64
    public let writtenMediaByteCount: UInt64
    public let wirePayloadMaterializationCount: UInt64
    public let wirePayloadMaterializedByteCount: UInt64
    public let bufferedElementCount: UInt64
    public let bufferedByteCount: UInt64
    public let writeInFlightCount: UInt64
    public let pendingSendCount: UInt64
    public let activeStreamTaskCount: UInt64
    public let queueNanoseconds: ScreenStreamDurationHistogram
    public let writeNanoseconds: ScreenStreamDurationHistogram

    public init(
        writtenMediaCount: UInt64 = 0,
        writtenMediaByteCount: UInt64 = 0,
        wirePayloadMaterializationCount: UInt64 = 0,
        wirePayloadMaterializedByteCount: UInt64 = 0,
        bufferedElementCount: UInt64 = 0,
        bufferedByteCount: UInt64 = 0,
        writeInFlightCount: UInt64 = 0,
        pendingSendCount: UInt64 = 0,
        activeStreamTaskCount: UInt64 = 0,
        queueNanoseconds: ScreenStreamDurationHistogram = .zero,
        writeNanoseconds: ScreenStreamDurationHistogram = .zero
    ) {
        self.writtenMediaCount = writtenMediaCount
        self.writtenMediaByteCount = writtenMediaByteCount
        self.wirePayloadMaterializationCount = wirePayloadMaterializationCount
        self.wirePayloadMaterializedByteCount = wirePayloadMaterializedByteCount
        self.bufferedElementCount = bufferedElementCount
        self.bufferedByteCount = bufferedByteCount
        self.writeInFlightCount = writeInFlightCount
        self.pendingSendCount = pendingSendCount
        self.activeStreamTaskCount = activeStreamTaskCount
        self.queueNanoseconds = queueNanoseconds
        self.writeNanoseconds = writeNanoseconds
    }
}

package struct ScreenStreamDurationHistogramAccumulator: Sendable {
    private var sampleCount: UInt64 = 0
    private var totalNanoseconds: UInt64 = 0
    private var maximumNanoseconds: UInt64 = 0
    private var cumulativeBucketCounts = Array(
        repeating: UInt64(0),
        count: ScreenStreamDurationHistogram.upperBoundNanoseconds.count
    )

    package init() {}

    package mutating func record(_ durationNanoseconds: UInt64) {
        sampleCount = ScreenStreamSaturating.increment(sampleCount)
        totalNanoseconds = ScreenStreamSaturating.add(totalNanoseconds, durationNanoseconds)
        maximumNanoseconds = max(maximumNanoseconds, durationNanoseconds)
        for index in cumulativeBucketCounts.indices
        where durationNanoseconds <= ScreenStreamDurationHistogram.upperBoundNanoseconds[index] {
            cumulativeBucketCounts[index] = ScreenStreamSaturating.increment(
                cumulativeBucketCounts[index]
            )
        }
    }

    package var snapshot: ScreenStreamDurationHistogram {
        // The accumulator owns unique bounded storage; snapshots happen only at the bounded
        // statistics cadence, never for every frame.
        ScreenStreamDurationHistogram(
            sampleCount: sampleCount,
            totalNanoseconds: totalNanoseconds,
            maximumNanoseconds: maximumNanoseconds,
            cumulativeBucketCounts: cumulativeBucketCounts,
            validated: ()
        )
    }
}

/// Thread-safe, package-scoped producer accumulator consumed by the iOS adapter. Cumulative
/// counters and histograms belong to one stream epoch; instantaneous resource gauges describe the
/// live producer and therefore survive an epoch transition.
package final class ScreenStreamProducerMetricsRecorder: Sendable {
    private struct State: Sendable {
        var epochRawValue: UInt64 = 0
        var capturedFrameCount: UInt64 = 0
        var coalescedFrameCount: UInt64 = 0
        var producerDroppedFrameCount: UInt64 = 0
        var encodedFrameCount: UInt64 = 0
        var keyframeCount: UInt64 = 0
        var encodedByteCount: UInt64 = 0
        var stablePixelCopyCount: UInt64 = 0
        var stablePixelCopiedByteCount: UInt64 = 0
        var encodedPayloadMaterializationCount: UInt64 = 0
        var encodedPayloadMaterializedByteCount: UInt64 = 0
        var activeSourceCount: UInt64 = 0
        var activeEncoderCount: UInt64 = 0
        var activeSubscriberCount: UInt64 = 0
        var registeredFramebufferCallbackCount: UInt64 = 0
        var encodeInFlightCount: UInt64 = 0
        var pendingFrameCount: UInt64 = 0
        var captureToEncodeStartNanoseconds = ScreenStreamDurationHistogramAccumulator()
        var encodeNanoseconds = ScreenStreamDurationHistogramAccumulator()
    }

    private let state = Mutex(State())

    package init() {}

    /// Advances the metrics epoch and resets its cumulative values. Repeated or stale epochs are
    /// ignored so a delayed callback cannot rewind the accumulator. Physical gauges remain live
    /// because the source and its registered callbacks can span geometry epochs.
    package func beginEpoch(_ epoch: ScreenStreamEpoch) {
        state.withLock { state in
            guard epoch.rawValue > state.epochRawValue else { return }
            let gauges = (
                state.activeSourceCount,
                state.activeEncoderCount,
                state.activeSubscriberCount,
                state.registeredFramebufferCallbackCount,
                state.encodeInFlightCount,
                state.pendingFrameCount
            )
            state = State()
            state.epochRawValue = epoch.rawValue
            state.activeSourceCount = gauges.0
            state.activeEncoderCount = gauges.1
            state.activeSubscriberCount = gauges.2
            state.registeredFramebufferCallbackCount = gauges.3
            state.encodeInFlightCount = gauges.4
            state.pendingFrameCount = gauges.5
        }
    }

    package func recordCapturedFrame(epoch: ScreenStreamEpoch) {
        mutate(epoch: epoch) { $0.capturedFrameCount = ScreenStreamSaturating.increment($0.capturedFrameCount) }
    }

    package func recordCoalescedFrame(epoch: ScreenStreamEpoch, replacedPendingFrame: Bool) {
        mutate(epoch: epoch) { state in
            state.coalescedFrameCount = ScreenStreamSaturating.increment(state.coalescedFrameCount)
            if replacedPendingFrame {
                state.producerDroppedFrameCount = ScreenStreamSaturating.increment(
                    state.producerDroppedFrameCount
                )
            }
        }
    }

    package func recordProducerDroppedFrame(epoch: ScreenStreamEpoch) {
        mutate(epoch: epoch) { state in
            state.producerDroppedFrameCount = ScreenStreamSaturating.increment(
                state.producerDroppedFrameCount
            )
        }
    }

    package func recordEncodedFrame(
        epoch: ScreenStreamEpoch,
        byteCount: Int,
        isKeyframe: Bool
    ) {
        mutate(epoch: epoch) { state in
            state.encodedFrameCount = ScreenStreamSaturating.increment(state.encodedFrameCount)
            state.encodedByteCount = ScreenStreamSaturating.add(
                state.encodedByteCount,
                UInt64(clamping: byteCount)
            )
            if isKeyframe {
                state.keyframeCount = ScreenStreamSaturating.increment(state.keyframeCount)
            }
        }
    }

    package func recordStablePixelCopy(epoch: ScreenStreamEpoch, byteCount: Int) {
        mutate(epoch: epoch) { state in
            state.stablePixelCopyCount = ScreenStreamSaturating.increment(state.stablePixelCopyCount)
            state.stablePixelCopiedByteCount = ScreenStreamSaturating.add(
                state.stablePixelCopiedByteCount,
                UInt64(clamping: byteCount)
            )
        }
    }

    package func recordEncodedPayloadMaterialization(
        epochRawValue: UInt64,
        byteCount: Int
    ) {
        mutate(epochRawValue: epochRawValue) { state in
            state.encodedPayloadMaterializationCount = ScreenStreamSaturating.increment(
                state.encodedPayloadMaterializationCount
            )
            state.encodedPayloadMaterializedByteCount = ScreenStreamSaturating.add(
                state.encodedPayloadMaterializedByteCount,
                UInt64(clamping: byteCount)
            )
        }
    }

    package func recordCaptureToEncodeStart(
        epoch: ScreenStreamEpoch,
        durationNanoseconds: UInt64
    ) {
        mutate(epoch: epoch) { $0.captureToEncodeStartNanoseconds.record(durationNanoseconds) }
    }

    package func recordEncode(epochRawValue: UInt64, durationNanoseconds: UInt64) {
        mutate(epochRawValue: epochRawValue) { $0.encodeNanoseconds.record(durationNanoseconds) }
    }

    package func setActiveSource(_ active: Bool) {
        state.withLock { $0.activeSourceCount = active ? 1 : 0 }
    }

    package func setActiveEncoder(_ active: Bool) {
        state.withLock { $0.activeEncoderCount = active ? 1 : 0 }
    }

    package func setActiveSubscriberCount(_ count: Int) {
        state.withLock { $0.activeSubscriberCount = UInt64(clamping: max(0, count)) }
    }

    package func setRegisteredFramebufferCallbackCount(_ count: Int) {
        state.withLock { $0.registeredFramebufferCallbackCount = UInt64(clamping: max(0, count)) }
    }

    package func setEncodeInFlight(_ active: Bool) {
        state.withLock { $0.encodeInFlightCount = active ? 1 : 0 }
    }

    package func setPendingFrame(_ pending: Bool) {
        state.withLock { $0.pendingFrameCount = pending ? 1 : 0 }
    }

    package func snapshot(epoch: ScreenStreamEpoch) -> ScreenStreamProducerStatistics {
        state.withLock { state in
            guard state.epochRawValue == epoch.rawValue else {
                return ScreenStreamProducerStatistics(
                    activeSourceCount: state.activeSourceCount,
                    activeEncoderCount: state.activeEncoderCount,
                    activeSubscriberCount: state.activeSubscriberCount,
                    registeredFramebufferCallbackCount: state.registeredFramebufferCallbackCount,
                    encodeInFlightCount: state.encodeInFlightCount,
                    pendingFrameCount: state.pendingFrameCount
                )
            }
            return ScreenStreamProducerStatistics(
                capturedFrameCount: state.capturedFrameCount,
                coalescedFrameCount: state.coalescedFrameCount,
                producerDroppedFrameCount: state.producerDroppedFrameCount,
                encodedFrameCount: state.encodedFrameCount,
                keyframeCount: state.keyframeCount,
                encodedByteCount: state.encodedByteCount,
                stablePixelCopyCount: state.stablePixelCopyCount,
                stablePixelCopiedByteCount: state.stablePixelCopiedByteCount,
                encodedPayloadMaterializationCount: state.encodedPayloadMaterializationCount,
                encodedPayloadMaterializedByteCount: state.encodedPayloadMaterializedByteCount,
                activeSourceCount: state.activeSourceCount,
                activeEncoderCount: state.activeEncoderCount,
                activeSubscriberCount: state.activeSubscriberCount,
                registeredFramebufferCallbackCount: state.registeredFramebufferCallbackCount,
                encodeInFlightCount: state.encodeInFlightCount,
                pendingFrameCount: state.pendingFrameCount,
                captureToEncodeStartNanoseconds: state.captureToEncodeStartNanoseconds.snapshot,
                encodeNanoseconds: state.encodeNanoseconds.snapshot
            )
        }
    }

    private func mutate(
        epoch: ScreenStreamEpoch,
        _ body: (inout State) -> Void
    ) {
        mutate(epochRawValue: epoch.rawValue, body)
    }

    private func mutate(
        epochRawValue: UInt64,
        _ body: (inout State) -> Void
    ) {
        state.withLock { state in
            guard state.epochRawValue == epochRawValue else { return }
            body(&state)
        }
    }
}

package enum ScreenStreamSaturating {
    @inline(__always)
    package static func increment(_ value: UInt64) -> UInt64 {
        value == .max ? .max : value + 1
    }

    @inline(__always)
    package static func add(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let result = lhs.addingReportingOverflow(rhs)
        return result.overflow ? .max : result.partialValue
    }

    @inline(__always)
    package static func elapsed(from start: UInt64, to end: UInt64) -> UInt64 {
        end >= start ? end - start : 0
    }
}
