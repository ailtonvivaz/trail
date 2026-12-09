import Foundation
import Testing
@testable import TrailRuntime

@Suite("Screen stream metrics")
struct ScreenStreamMetricsTests {
    @Test("Histogram uses the fixed inclusive cumulative buckets")
    func fixedCumulativeBuckets() {
        let expectedUpperBounds: [UInt64] = [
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
        #expect(ScreenStreamDurationHistogram.upperBoundNanoseconds == expectedUpperBounds)

        var accumulator = ScreenStreamDurationHistogramAccumulator()
        for upperBound in expectedUpperBounds {
            accumulator.record(upperBound)
        }
        let snapshot = accumulator.snapshot

        #expect(snapshot.sampleCount == 15)
        #expect(snapshot.cumulativeBucketCounts == Array(1...15).map { UInt64($0) })
        #expect(snapshot.cumulativeBucketCounts.last == snapshot.sampleCount)
        #expect(snapshot.totalNanoseconds == .max)
        #expect(snapshot.maximumNanoseconds == .max)
    }

    @Test("Histogram and scalar counters saturate without wrapping")
    func saturation() throws {
        let saturated = try ScreenStreamDurationHistogram(
            sampleCount: .max,
            totalNanoseconds: .max,
            maximumNanoseconds: .max,
            cumulativeBucketCounts: Array(repeating: .max, count: 15)
        )
        let one = try ScreenStreamDurationHistogram(
            sampleCount: 1,
            totalNanoseconds: 1,
            maximumNanoseconds: 1,
            cumulativeBucketCounts: Array(repeating: 1, count: 15)
        )

        let combined = saturated.adding(one)

        #expect(combined.sampleCount == .max)
        #expect(combined.totalNanoseconds == .max)
        #expect(combined.maximumNanoseconds == .max)
        #expect(combined.cumulativeBucketCounts == Array(repeating: .max, count: 15))
        #expect(ScreenStreamSaturating.increment(.max) == .max)
        #expect(ScreenStreamSaturating.add(.max, 1) == .max)
        #expect(ScreenStreamSaturating.elapsed(from: 2, to: 1) == 0)
    }

    @Test("Histogram requires exactly fifteen cumulative buckets ending at sampleCount")
    func histogramInvariant() {
        #expect(throws: DecodingError.self) {
            _ = try ScreenStreamDurationHistogram(
                sampleCount: 1,
                totalNanoseconds: 1,
                maximumNanoseconds: 1,
                cumulativeBucketCounts: Array(repeating: 0, count: 15)
            )
        }
        #expect(throws: DecodingError.self) {
            _ = try ScreenStreamDurationHistogram(
                sampleCount: 1,
                totalNanoseconds: 1,
                maximumNanoseconds: 1,
                cumulativeBucketCounts: Array(repeating: 1, count: 14)
            )
        }
    }

    @Test("Producer metrics are monotonic within an epoch and reset only when epoch advances")
    func producerEpochLifecycle() throws {
        let firstEpoch = try ScreenStreamEpoch(rawValue: 1)
        let secondEpoch = try ScreenStreamEpoch(rawValue: 2)
        let recorder = ScreenStreamProducerMetricsRecorder()
        recorder.beginEpoch(firstEpoch)
        recorder.setActiveSource(true)
        recorder.setActiveEncoder(true)
        recorder.setActiveSubscriberCount(2)
        recorder.setRegisteredFramebufferCallbackCount(1)
        recorder.setEncodeInFlight(true)
        recorder.setPendingFrame(true)
        recorder.recordCapturedFrame(epoch: firstEpoch)
        recorder.recordEncodedFrame(epoch: firstEpoch, byteCount: 10, isKeyframe: true)
        recorder.recordCaptureToEncodeStart(epoch: firstEpoch, durationNanoseconds: 4_000_000)

        let first = recorder.snapshot(epoch: firstEpoch)
        recorder.recordCapturedFrame(epoch: firstEpoch)
        recorder.recordCoalescedFrame(epoch: firstEpoch, replacedPendingFrame: true)
        let advanced = recorder.snapshot(epoch: firstEpoch)

        #expect(advanced.capturedFrameCount >= first.capturedFrameCount)
        #expect(advanced.encodedFrameCount >= first.encodedFrameCount)
        #expect(advanced.encodedByteCount >= first.encodedByteCount)
        #expect(advanced.coalescedFrameCount == 1)
        #expect(advanced.producerDroppedFrameCount == 1)
        #expect(advanced.captureToEncodeStartNanoseconds.sampleCount == 1)

        recorder.beginEpoch(secondEpoch)
        let reset = recorder.snapshot(epoch: secondEpoch)

        #expect(reset.capturedFrameCount == 0)
        #expect(reset.encodedFrameCount == 0)
        #expect(reset.encodedByteCount == 0)
        #expect(reset.coalescedFrameCount == 0)
        #expect(reset.producerDroppedFrameCount == 0)
        #expect(reset.captureToEncodeStartNanoseconds == .zero)
        #expect(reset.activeSourceCount == 1)
        #expect(reset.activeEncoderCount == 1)
        #expect(reset.activeSubscriberCount == 2)
        #expect(reset.registeredFramebufferCallbackCount == 1)
        #expect(reset.encodeInFlightCount == 1)
        #expect(reset.pendingFrameCount == 1)

        recorder.beginEpoch(firstEpoch)
        recorder.recordCapturedFrame(epoch: firstEpoch)
        #expect(recorder.snapshot(epoch: secondEpoch) == reset)

        recorder.recordCapturedFrame(epoch: secondEpoch)
        #expect(recorder.snapshot(epoch: secondEpoch).capturedFrameCount == 1)
    }

    @Test("Subscriber aggregates saturate and transport composes over a zero runtime snapshot")
    func composition() throws {
        let histogram = try ScreenStreamDurationHistogram(
            sampleCount: 1,
            totalNanoseconds: 8,
            maximumNanoseconds: 8,
            cumulativeBucketCounts: Array(repeating: 1, count: 15)
        )
        let aggregate = ScreenStreamStatistics.Subscriber(
            droppedFrameCount: .max,
            resynchronizationCount: 1,
            bufferedChunkCount: 2,
            bufferedByteCount: 3,
            awaitingKeyframeCount: 1,
            queueNanoseconds: histogram,
            firstSynchronizationPointNanoseconds: histogram
        ).adding(ScreenStreamStatistics.Subscriber(
            droppedFrameCount: 1,
            resynchronizationCount: 2,
            bufferedChunkCount: 3,
            bufferedByteCount: 4,
            awaitingKeyframeCount: 1,
            queueNanoseconds: histogram,
            firstSynchronizationPointNanoseconds: histogram
        ))

        #expect(aggregate.droppedFrameCount == .max)
        #expect(aggregate.resynchronizationCount == 3)
        #expect(aggregate.bufferedChunkCount == 5)
        #expect(aggregate.bufferedByteCount == 7)
        #expect(aggregate.awaitingKeyframeCount == 2)
        #expect(aggregate.queueNanoseconds.sampleCount == 2)
        #expect(aggregate.queueNanoseconds.cumulativeBucketCounts.last == 2)

        let epoch = try ScreenStreamEpoch(rawValue: 4)
        let producer = ScreenStreamStatistics.Producer(encodedFrameCount: 3)
        let runtime = ScreenStreamStatistics(
            sampledAtMonotonicNanoseconds: 42,
            epoch: epoch,
            producer: producer,
            subscriber: aggregate
        )
        #expect(runtime.transport == .zero)

        let transport = ScreenStreamStatistics.Transport(
            writtenMediaCount: 2,
            writtenMediaByteCount: 100,
            activeStreamTaskCount: 1,
            writeNanoseconds: histogram
        )
        let composed = runtime.withTransport(transport)

        #expect(composed.sampledAtMonotonicNanoseconds == runtime.sampledAtMonotonicNanoseconds)
        #expect(composed.epoch == runtime.epoch)
        #expect(composed.producer == runtime.producer)
        #expect(composed.subscriber == runtime.subscriber)
        #expect(composed.transport == transport)
        #expect(runtime.transport == .zero)
    }
}
