import Foundation
import Synchronization
import Testing
import TrailRuntime
@testable import TrailAndroidShared

@Suite("R6-G Android bounded stream mailbox", .timeLimit(.minutes(1)))
struct AndroidBoundedScreenStreamMailboxTests {
    @Test("Slow subscriber is bounded and recovers from configuration plus IDR")
    func slowSubscriberResynchronizes() async throws {
        let requests = LockedCounter()
        let mailbox = AndroidBoundedScreenStreamMailbox {
            requests.increment()
        }
        let configuration = try Self.chunk(kind: .configuration, sequence: 1, bytes: 16)
        mailbox.requestKeyframe()
        mailbox.offerSynchronizationPoint(
            configuration: configuration,
            keyframe: try Self.chunk(kind: .keyframe, sequence: 2, bytes: 64)
        )
        _ = try await mailbox.next()
        _ = try await mailbox.next()
        #expect(requests.value == 1)

        for sequence in 3 ... 11 {
            mailbox.offer(.chunk(try Self.chunk(
                kind: .delta,
                sequence: UInt64(sequence),
                bytes: 8
            )))
        }
        #expect(requests.value == 2)

        let nextConfiguration = try Self.chunk(kind: .configuration, sequence: 12, bytes: 16)
        mailbox.offerSynchronizationPoint(
            configuration: nextConfiguration,
            keyframe: try Self.chunk(kind: .keyframe, sequence: 13, bytes: 64)
        )
        let deliveredConfiguration = try Self.chunk(await mailbox.next())
        let deliveredKeyframe = try Self.chunk(await mailbox.next())
        #expect(deliveredConfiguration == nextConfiguration)
        #expect(deliveredKeyframe.kind == .keyframe)
        #expect(deliveredKeyframe.sequence == 13)
        #expect(deliveredConfiguration.sequence + 1 == deliveredKeyframe.sequence)
        let statistics = mailbox.statisticsSnapshot()
        #expect(statistics.bufferedChunkCount == 0)
        #expect(statistics.resynchronizationCount == 2)
        #expect(statistics.droppedFrameCount == 9)
    }

    @Test("A keyframe whose configuration already left survives the next synchronization point")
    func deliveredConfigurationKeepsItsKeyframe() async throws {
        let mailbox = AndroidBoundedScreenStreamMailbox(onKeyframeRequest: {})
        // Two encoder restarts back to back (a fold that also turns the display): the consumer
        // takes the first configuration, then the second restart begins before it reads the IDR.
        mailbox.offerSynchronizationPoint(
            configuration: try Self.chunk(kind: .configuration, sequence: 1, bytes: 16),
            keyframe: try Self.chunk(kind: .keyframe, sequence: 2, bytes: 64)
        )
        #expect(try Self.chunk(await mailbox.next()).sequence == 1)
        mailbox.awaitNextSynchronizationPoint()
        mailbox.offerSynchronizationPoint(
            configuration: try Self.chunk(kind: .configuration, sequence: 3, bytes: 16),
            keyframe: try Self.chunk(kind: .keyframe, sequence: 4, bytes: 64)
        )
        // Checked before reading, so a lost keyframe fails here instead of waiting forever.
        try #require(mailbox.statisticsSnapshot().bufferedChunkCount == 3)
        let order = try await [mailbox.next(), mailbox.next(), mailbox.next()].map { try Self.chunk($0) }
        #expect(order.map(\.kind) == [.keyframe, .configuration, .keyframe])
        #expect(order.map(\.sequence) == [2, 3, 4])
    }

    @Test("A pending consumer handed the configuration still gets its keyframe across a resync")
    func waiterConfigurationKeepsItsKeyframe() async throws {
        let mailbox = AndroidBoundedScreenStreamMailbox(onKeyframeRequest: {})
        async let first = mailbox.next()
        while !mailbox.hasPendingConsumerForTesting() {
            try await Task.sleep(for: .milliseconds(1))
        }
        mailbox.offerSynchronizationPoint(
            configuration: try Self.chunk(kind: .configuration, sequence: 1, bytes: 16),
            keyframe: try Self.chunk(kind: .keyframe, sequence: 2, bytes: 64)
        )
        #expect(try Self.chunk(await first).sequence == 1)
        mailbox.requestKeyframe()
        try #require(mailbox.statisticsSnapshot().bufferedChunkCount == 1)
        #expect(try Self.chunk(await mailbox.next()).sequence == 2)
    }

    @Test("Cancellation resumes a pending consumer exactly once")
    func cancellationIsIdempotent() async throws {
        let mailbox = AndroidBoundedScreenStreamMailbox(onKeyframeRequest: {})
        async let pending = mailbox.next()
        mailbox.cancel()
        mailbox.cancel()
        #expect(try await pending == nil)
        #expect(try await mailbox.next() == nil)
    }

    private static func chunk(
        kind: ScreenStreamChunkKind,
        sequence: UInt64,
        bytes: Int
    ) throws -> EncodedScreenChunk {
        try EncodedScreenChunk(
            kind: kind,
            codec: .h264,
            format: .annexB,
            epoch: ScreenStreamEpoch(rawValue: 1),
            sequence: sequence,
            capturedAtMonotonicNanoseconds: sequence,
            geometry: try androidStreamTestGeometry(width: 100, height: 200),
            payload: Data(repeating: UInt8(truncatingIfNeeded: sequence), count: bytes)
        )
    }

    private static func chunk(_ event: ScreenStreamEvent?) throws -> EncodedScreenChunk {
        guard case let .chunk(chunk) = event else {
            throw TrailError(code: .internal, message: "Expected an encoded chunk.")
        }
        return chunk
    }
}

private final class LockedCounter: Sendable {
    private let count = Mutex(0)
    var value: Int { count.withLock { $0 } }
    func increment() { count.withLock { $0 += 1 } }
}

func androidStreamTestGeometry(
    width: Int,
    height: Int,
    scale: Double = 1
) throws -> ScreenGeometry {
    try ScreenGeometry(
        viewportInScreenPoints: ScreenRect(
            x: 0,
            y: 0,
            width: Double(width),
            height: Double(height)
        ),
        pixelSize: ScreenPixelSize(
            width: Int(Double(width) * scale),
            height: Int(Double(height) * scale)
        ),
        scale: scale
    )
}
