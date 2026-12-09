import Foundation
import Synchronization
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailIOSSimulator

@Suite("R5 bounded screen stream mailbox")
struct BoundedScreenStreamMailboxTests {
    @Test("Configuration and IDR form one ordered decoder synchronization point")
    func synchronizationPointAndForwardedRequests() async throws {
        let requests = Counter()
        let mailbox = BoundedScreenStreamMailbox {
            requests.increment()
        }
        let configuration = try Self.chunk(kind: .configuration, sequence: 1, byteCount: 32)
        let keyframe = try Self.chunk(kind: .keyframe, sequence: 2, byteCount: 128)

        mailbox.offer(.chunk(configuration))
        #expect(requests.value == 1)
        // Waiting for the IDR, an explicit request still reaches the producer: a static screen
        // produces no next frame on its own (the producer coalesces captures).
        mailbox.requestKeyframe()
        #expect(requests.value == 2)

        mailbox.offer(.chunk(keyframe))
        #expect(try Self.kind(await mailbox.next()) == .configuration)
        #expect(try Self.kind(await mailbox.next()) == .keyframe)

        mailbox.requestKeyframe()
        #expect(requests.value == 3)
    }

    @Test("A subscriber that resets its decoder while the mailbox waits gets config plus IDR")
    func requestWhileAwaitingDeliversSynchronizationPoint() async throws {
        let requests = Counter()
        let mailbox = BoundedScreenStreamMailbox {
            requests.increment()
        }
        mailbox.offer(.chunk(try Self.chunk(kind: .configuration, sequence: 1, byteCount: 32)))
        mailbox.offer(.chunk(try Self.chunk(kind: .keyframe, sequence: 2, byteCount: 128)))
        #expect(try Self.kind(await mailbox.next()) == .configuration)
        #expect(try Self.kind(await mailbox.next()) == .keyframe)
        // The producer expects its next IDR (a geometry change) but the screen is static.
        mailbox.awaitNextSynchronizationPoint()
        let before = requests.value
        mailbox.requestKeyframe()
        #expect(requests.value == before + 1)
        mailbox.offer(.chunk(try Self.chunk(kind: .keyframe, sequence: 3, byteCount: 128)))
        #expect(try Self.kind(await mailbox.next()) == .configuration)
        #expect(try Self.kind(await mailbox.next()) == .keyframe)
    }

    @Test("An already synchronized subscriber still receives contiguous config plus IDR")
    func repeatedSynchronizationPointPreservesSequence() async throws {
        let mailbox = BoundedScreenStreamMailbox(onKeyframeRequest: {})
        let firstConfiguration = try Self.chunk(
            kind: .configuration,
            sequence: 1,
            byteCount: 32
        )
        let firstKeyframe = try Self.chunk(kind: .keyframe, sequence: 2, byteCount: 128)
        mailbox.offerSynchronizationPoint(
            configuration: firstConfiguration,
            keyframe: firstKeyframe
        )
        _ = try await mailbox.next()
        _ = try await mailbox.next()

        let nextConfiguration = try Self.chunk(
            kind: .configuration,
            sequence: 3,
            byteCount: 32
        )
        let nextKeyframe = try Self.chunk(kind: .keyframe, sequence: 4, byteCount: 128)
        mailbox.offerSynchronizationPoint(
            configuration: nextConfiguration,
            keyframe: nextKeyframe
        )

        let configuration = try await mailbox.next()
        let keyframe = try await mailbox.next()
        #expect(try Self.kind(configuration) == .configuration)
        #expect(try Self.sequence(configuration) == 3)
        #expect(try Self.kind(keyframe) == .keyframe)
        #expect(try Self.sequence(keyframe) == 4)
    }

    @Test("A slow consumer drops stale deltas and resumes from cached configuration plus IDR")
    func slowConsumerResynchronizes() async throws {
        let requests = Counter()
        let mailbox = BoundedScreenStreamMailbox {
            requests.increment()
        }
        let configuration = try Self.chunk(kind: .configuration, sequence: 1, byteCount: 32)
        mailbox.offer(.chunk(configuration))
        mailbox.offer(.chunk(try Self.chunk(kind: .keyframe, sequence: 2, byteCount: 128)))
        _ = try await mailbox.next()
        _ = try await mailbox.next()
        #expect(requests.value == 1)

        for sequence in 3 ... 10 {
            mailbox.offer(.chunk(try Self.chunk(
                kind: .delta,
                sequence: UInt64(sequence),
                byteCount: 16
            )))
        }
        mailbox.offer(.chunk(try Self.chunk(kind: .delta, sequence: 11, byteCount: 16)))
        mailbox.offer(.chunk(try Self.chunk(kind: .delta, sequence: 12, byteCount: 16)))
        #expect(requests.value == 2)

        mailbox.offer(.chunk(try Self.chunk(kind: .keyframe, sequence: 13, byteCount: 128)))
        let first = try await mailbox.next()
        let second = try await mailbox.next()
        #expect(try Self.kind(first) == .configuration)
        #expect(try Self.sequence(first) == configuration.sequence)
        #expect(try Self.kind(second) == .keyframe)
        #expect(try Self.sequence(second) == 13)
    }

    @Test("Payload byte pressure uses the same keyframe recovery without exceeding one MiB")
    func payloadPressureResynchronizes() async throws {
        let requests = Counter()
        let mailbox = BoundedScreenStreamMailbox {
            requests.increment()
        }
        mailbox.offer(.chunk(try Self.chunk(kind: .configuration, sequence: 1, byteCount: 32)))
        mailbox.offer(.chunk(try Self.chunk(kind: .keyframe, sequence: 2, byteCount: 128)))
        _ = try await mailbox.next()
        _ = try await mailbox.next()

        for sequence in 3 ... 6 {
            mailbox.offer(.chunk(try Self.chunk(
                kind: .delta,
                sequence: UInt64(sequence),
                byteCount: 220_000
            )))
        }
        mailbox.offer(.chunk(try Self.chunk(kind: .delta, sequence: 7, byteCount: 220_000)))
        #expect(requests.value == 2)

        mailbox.offer(.chunk(try Self.chunk(kind: .keyframe, sequence: 8, byteCount: 128)))
        #expect(try Self.kind(await mailbox.next()) == .configuration)
        #expect(try Self.kind(await mailbox.next()) == .keyframe)
    }

    @Test("Cancellation terminates a pending or future next exactly once")
    func cancellationIsIdempotent() async throws {
        let mailbox = BoundedScreenStreamMailbox(onKeyframeRequest: {})

        async let terminal = mailbox.next()
        mailbox.cancel()
        mailbox.cancel()

        #expect(try await terminal == nil)
        #expect(try await mailbox.next() == nil)
        mailbox.offer(.chunk(try Self.chunk(kind: .delta, sequence: 1, byteCount: 16)))
        #expect(try await mailbox.next() == nil)
    }

    @Test("A waiting consumer receives an offered event without producer suspension")
    func directHandoff() async throws {
        let mailbox = BoundedScreenStreamMailbox(onKeyframeRequest: {})
        let statistics = ScreenStreamStatistics(
            sampledAtMonotonicNanoseconds: 10,
            epoch: try ScreenStreamEpoch(rawValue: 1),
            producer: ScreenStreamProducerStatistics(
                capturedFrameCount: 1,
                encodedFrameCount: 1,
                keyframeCount: 1,
                encodedByteCount: 128
            ),
            subscriber: ScreenStreamSubscriberStatistics()
        )

        async let received = mailbox.next()
        mailbox.offer(.statistics(statistics))

        #expect(try await received == .statistics(statistics))
        mailbox.cancel()
    }

    @Test("Metrics stay bounded, measure queue/synchronization, and zero gauges on close")
    func boundedMetricsAndCloseGauges() async throws {
        let clock = FakeRuntimeClock(now: 100)
        let requests = Counter()
        let mailbox = BoundedScreenStreamMailbox(clock: clock) {
            requests.increment()
        }

        mailbox.offer(.chunk(try Self.chunk(kind: .configuration, sequence: 1, byteCount: 32)))
        clock.advance(by: 20)
        mailbox.offer(.chunk(try Self.chunk(kind: .keyframe, sequence: 2, byteCount: 128)))
        clock.advance(by: 10)
        _ = try await mailbox.next()
        clock.advance(by: 10)
        _ = try await mailbox.next()

        for sequence in 3 ... 10 {
            mailbox.offer(.chunk(try Self.chunk(
                kind: .delta,
                sequence: UInt64(sequence),
                byteCount: 16
            )))
        }
        mailbox.offer(.chunk(try Self.chunk(kind: .delta, sequence: 11, byteCount: 16)))
        mailbox.offer(.chunk(try Self.chunk(kind: .delta, sequence: 12, byteCount: 16)))
        #expect(requests.value == 2)

        mailbox.offer(.chunk(try Self.chunk(kind: .keyframe, sequence: 13, byteCount: 128)))
        let live = mailbox.metricsDiagnostics()
        #expect(live.statistics.droppedFrameCount == 10)
        #expect(live.statistics.resynchronizationCount == 1)
        #expect(live.statistics.bufferedChunkCount == 2)
        #expect(live.statistics.bufferedByteCount == 160)
        #expect(live.statistics.awaitingKeyframeCount == 0)
        #expect(live.statistics.queueNanoseconds.sampleCount == 2)
        #expect(live.statistics.queueNanoseconds.maximumNanoseconds == 20)
        #expect(live.statistics.firstSynchronizationPointNanoseconds.sampleCount == 1)
        #expect(live.statistics.firstSynchronizationPointNanoseconds.maximumNanoseconds == 20)
        #expect(live.maximumBufferedChunkCount <= UInt64(ScreenStreamLimits.maximumMailboxChunks))
        #expect(live.maximumBufferedByteCount <= UInt64(ScreenStreamLimits.maximumMailboxBytes))

        mailbox.cancel()
        let closed = mailbox.metricsDiagnostics()
        #expect(closed.statistics.bufferedChunkCount == 0)
        #expect(closed.statistics.bufferedByteCount == 0)
        #expect(closed.statistics.awaitingKeyframeCount == 0)
        #expect(closed.maximumBufferedChunkCount == live.maximumBufferedChunkCount)
        #expect(closed.maximumBufferedByteCount == live.maximumBufferedByteCount)
    }

    @Test("An oversized IDR terminates instead of leaving the consumer waiting")
    func oversizedSynchronizationPointTerminates() async throws {
        let mailbox = BoundedScreenStreamMailbox(onKeyframeRequest: {})
        mailbox.offer(.chunk(try Self.chunk(kind: .configuration, sequence: 1, byteCount: 32)))
        mailbox.offer(.chunk(try Self.chunk(
            kind: .keyframe,
            sequence: 2,
            byteCount: ScreenStreamLimits.maximumMailboxBytes + 1
        )))

        do {
            _ = try await mailbox.next()
            Issue.record("Expected an oversized synchronization point to terminate.")
        } catch let terminal {
            #expect(terminal.disposition == .subscriberFailure)
            #expect(terminal.error.code == .hostTransportUnavailable)
        }
    }

    @Test("A keyframe without epoch configuration terminates with a typed error")
    func missingConfigurationTerminates() async throws {
        let mailbox = BoundedScreenStreamMailbox(onKeyframeRequest: {})
        mailbox.offer(.chunk(try Self.chunk(kind: .keyframe, sequence: 1, byteCount: 64)))

        do {
            _ = try await mailbox.next()
            Issue.record("Expected a keyframe without configuration to terminate.")
        } catch let terminal {
            #expect(terminal.disposition == .subscriberFailure)
            #expect(terminal.error.code == .hostTransportUnavailable)
        }
    }

    private static func chunk(
        kind: ScreenStreamChunkKind,
        sequence: UInt64,
        byteCount: Int
    ) throws -> EncodedScreenChunk {
        try EncodedScreenChunk(
            kind: kind,
            codec: .h264,
            format: .avcc,
            epoch: ScreenStreamEpoch(rawValue: 1),
            sequence: sequence,
            capturedAtMonotonicNanoseconds: sequence,
            geometry: ScreenGeometry(
                viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
                pixelSize: ScreenPixelSize(width: 200, height: 400),
                scale: 2,
                devicePhysicalOrientation: .portrait
            ),
            payload: Data(repeating: UInt8(truncatingIfNeeded: sequence), count: byteCount)
        )
    }

    private static func kind(_ event: ScreenStreamEvent?) throws -> ScreenStreamChunkKind {
        let event = try #require(event)
        guard case let .chunk(chunk) = event else {
            Issue.record("Expected an encoded screen chunk.")
            return .delta
        }
        return chunk.kind
    }

    private static func sequence(_ event: ScreenStreamEvent?) throws -> UInt64 {
        let event = try #require(event)
        guard case let .chunk(chunk) = event else {
            Issue.record("Expected an encoded screen chunk.")
            return 0
        }
        return chunk.sequence
    }
}

private final class Counter: Sendable {
    private let count = Mutex<Int>(0)

    var value: Int { count.withLock { $0 } }

    func increment() {
        count.withLock { $0 += 1 }
    }
}
