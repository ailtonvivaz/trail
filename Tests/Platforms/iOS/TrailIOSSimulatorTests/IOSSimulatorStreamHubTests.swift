import CoreVideo
import Foundation
import IOSurface
import Synchronization
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailIOSSimulator

@Suite("R5 iOS Simulator stream hub")
struct IOSSimulatorStreamHubTests {
    @Test("Only a fresh recording sample from the same panel and buffer layout is eligible", arguments: [
        ("main", 200, 400, UInt64(1_000), true),
        ("main", 200, 400, 999, true),
        ("main", 200, 400, 1_001, false),
        ("other", 200, 400, 1_000, false),
        ("main", 400, 200, 1_000, false),
    ])
    func recordingSample(panel: String, width: Int, height: Int, requestedAt: UInt64, accepted: Bool) throws {
        let frame = try Fixture().frame(width: 200, height: 400, seed: 1)
        let target = IOSSimulatorStreamHub.RecordingTarget(
            recorderID: UUID(), sequence: 1, descriptor: .init(identifier: panel), width: width, height: height
        )
        #expect(target.accepts(frame, requestedAt: requestedAt, current: target) == accepted)
    }

    @Test("A recording read cannot cross a newer public frame, display invalidation or recorder replacement")
    func recordingTargetChanged() throws {
        let frame = try Fixture().frame(width: 200, height: 400, seed: 1)
        let id = UUID()
        func target(_ recorder: UUID, _ sequence: UInt64) -> IOSSimulatorStreamHub.RecordingTarget {
            .init(recorderID: recorder, sequence: sequence, descriptor: frame.descriptor, width: 200, height: 400)
        }
        let request = target(id, 1)
        #expect(!request.accepts(frame, requestedAt: 1_000, current: target(id, 2)))
        #expect(!request.accepts(frame, requestedAt: 1_000, current: nil))
        #expect(!request.accepts(frame, requestedAt: 1_000, current: target(UUID(), 1)))
    }

    @Test("Source follows owners while the encoder follows video subscribers only")
    func ownerLifecycle() async throws {
        let fixture = Fixture()
        let visual = try fixture.hub.openVisualObservation(geometry: fixture.portraitGeometry)
        #expect(fixture.source.startCount == 1)
        #expect(fixture.source.currentFrameRequestCount == 1)
        #expect(fixture.factory.encoders.isEmpty)
        #expect(fixture.hub.metricsDiagnostics().producer.activeSourceCount == 1)

        fixture.emit(try fixture.frame(width: 200, height: 400, seed: 1))
        let sample = try await visual.latest()
        #expect(sample.sequence == 1)
        #expect(fixture.factory.encoders.isEmpty)

        let video = try fixture.hub.openScreenStream(geometry: fixture.portraitGeometry)
        fixture.drainQueue()
        fixture.emit(try fixture.frame(width: 200, height: 400, seed: 2))
        let encoder = try #require(fixture.factory.encoders.first)
        #expect(encoder.requests.count == 1)
        #expect(encoder.requests[0].forceKeyframe)

        video.cancel()
        fixture.drainQueue()
        #expect(encoder.invalidateCount == 1)
        #expect(fixture.source.stopCount == 0)

        visual.cancel()
        fixture.drainQueue()
        #expect(fixture.source.stopCount == 1)
        #expect(fixture.hub.metricsDiagnostics().producer.activeSourceCount == 0)
        fixture.hub.shutdown()
        #expect(fixture.source.stopCount == 1)
    }

    @Test("Cancelling a pending visual latest removes its waiter without orphaning work")
    func pendingVisualLatestIsCancellationSafe() async throws {
        let fixture = Fixture()
        let visual = try fixture.hub.openVisualObservation(geometry: fixture.portraitGeometry)
        let latest = Task {
            try await visual.latest()
        }
        for _ in 0 ..< 1_000 {
            if fixture.hub.pendingVisualWaitCount == 1 { break }
            await Task.yield()
        }
        #expect(fixture.hub.pendingVisualWaitCount == 1)

        latest.cancel()
        do {
            _ = try await latest.value
            Issue.record("A cancelled visual latest call should terminate.")
        } catch let error as TrailError {
            #expect(error.code == .cancelled)
        }
        #expect(fixture.hub.pendingVisualWaitCount == 0)

        visual.cancel()
        fixture.drainQueue()
        #expect(fixture.source.stopCount == 1)
        fixture.hub.shutdown()
    }

    @Test("One encode in flight retains only the newest pending framebuffer")
    func newestPendingFrameWins() async throws {
        let fixture = Fixture()
        let video = try fixture.hub.openScreenStream(geometry: fixture.portraitGeometry)
        fixture.drainQueue()
        fixture.emit(try fixture.frame(width: 200, height: 400, seed: 1))
        fixture.emit(try fixture.frame(width: 200, height: 400, seed: 2))
        fixture.emit(try fixture.frame(width: 200, height: 400, seed: 3))

        let encoder = try #require(fixture.factory.encoders.first)
        #expect(encoder.requests.map(\.frame.seed) == [1])

        fixture.completeNext(
            on: encoder,
            decoderConfiguration: Data([1, 2, 3]),
            isKeyframe: true
        )
        #expect(encoder.requests.map(\.frame.seed) == [3])
        #expect(try Self.kind(await video.next()) == .configuration)
        #expect(try Self.kind(await video.next()) == .keyframe)
        let statisticsEvent = try #require(await video.next())
        guard case let .statistics(statistics) = statisticsEvent else {
            Issue.record("Expected bounded production statistics after the IDR.")
            return
        }
        #expect(statistics.producer.capturedFrameCount == 3)
        #expect(statistics.producer.encodedFrameCount == 1)
        #expect(statistics.producer.coalescedFrameCount == 2)
        #expect(statistics.producer.producerDroppedFrameCount == 1)
        #expect(statistics.producer.keyframeCount == 1)
        #expect(statistics.producer.encodedByteCount == 3)
        #expect(statistics.producer.activeSourceCount == 1)
        #expect(statistics.producer.activeEncoderCount == 1)
        #expect(statistics.producer.activeSubscriberCount == 1)
        #expect(statistics.producer.encodeInFlightCount == 0)
        #expect(statistics.producer.pendingFrameCount == 0)
        #expect(statistics.producer.captureToEncodeStartNanoseconds.sampleCount == 1)
        #expect(statistics.subscriber.bufferedChunkCount == 2)

        video.cancel()
        fixture.drainQueue()
        fixture.hub.shutdown()
    }

    @Test("An unchanged completion publishes nothing and immediately admits the pending latest frame")
    func unchangedContinuesWithPendingLatest() async throws {
        let fixture = Fixture()
        let video = try fixture.hub.openScreenStream(geometry: fixture.portraitGeometry)
        fixture.drainQueue()
        fixture.emit(try fixture.frame(width: 200, height: 400, seed: 1))
        let encoder = try #require(fixture.factory.encoders.first)
        fixture.completeNext(
            on: encoder,
            decoderConfiguration: Data([1, 2, 3]),
            isKeyframe: true
        )
        _ = try await video.next()
        _ = try await video.next()
        _ = try await video.next()
        #expect(fixture.onlySubscriberBufferedChunkCount == 0)

        fixture.emit(try fixture.frame(width: 200, height: 400, seed: 2))
        fixture.emit(try fixture.frame(width: 200, height: 400, seed: 3))
        #expect(encoder.requests.map(\.frame.seed) == [2])

        fixture.completeNextUnchanged(on: encoder)

        #expect(encoder.requests.map(\.frame.seed) == [3])
        #expect(fixture.onlySubscriberBufferedChunkCount == 0)
        let afterUnchanged = fixture.hub.metricsDiagnostics().producer
        #expect(afterUnchanged.capturedFrameCount == 3)
        #expect(afterUnchanged.encodedFrameCount == 1)
        #expect(afterUnchanged.stablePixelCopyCount == 1)
        #expect(afterUnchanged.encodeInFlightCount == 1)
        #expect(afterUnchanged.pendingFrameCount == 0)

        fixture.completeNext(on: encoder, decoderConfiguration: nil, isKeyframe: false)
        #expect(try Self.kind(await video.next()) == .delta)
        let afterPending = fixture.hub.metricsDiagnostics().producer
        #expect(afterPending.encodedFrameCount == 2)
        #expect(afterPending.stablePixelCopyCount == 2)
        #expect(afterPending.encodeInFlightCount == 0)
        #expect(afterPending.pendingFrameCount == 0)

        video.cancel()
        fixture.drainQueue()
        fixture.hub.shutdown()
    }

    @Test("Late subscribers and resolution changes receive cached configuration plus a fresh IDR")
    func fanoutLateJoinAndResize() async throws {
        let fixture = Fixture()
        let first = try fixture.hub.openScreenStream(geometry: fixture.portraitGeometry)
        fixture.drainQueue()
        fixture.emit(try fixture.frame(width: 200, height: 400, seed: 1))
        let portraitEncoder = try #require(fixture.factory.encoders.first)
        fixture.completeNext(
            on: portraitEncoder,
            decoderConfiguration: Data([1, 2, 3]),
            isKeyframe: true
        )
        #expect(try Self.kind(await first.next()) == .configuration)
        #expect(try Self.kind(await first.next()) == .keyframe)

        let late = try fixture.hub.openScreenStream(geometry: fixture.portraitGeometry)
        fixture.drainQueue()
        fixture.emit(try fixture.frame(width: 200, height: 400, seed: 2))
        #expect(portraitEncoder.requests.first?.forceKeyframe == true)
        fixture.completeNext(on: portraitEncoder, decoderConfiguration: nil, isKeyframe: true)
        #expect(try Self.kind(await late.next()) == .configuration)
        #expect(try Self.kind(await late.next()) == .keyframe)

        let requestsBeforeResize = fixture.source.currentFrameRequestCount
        fixture.emit(try fixture.frame(width: 400, height: 200, seed: 3))
        fixture.drainQueue()
        #expect(fixture.source.currentFrameRequestCount == requestsBeforeResize)
        let landscapeEncoder = try #require(fixture.factory.encoders.last)
        #expect(landscapeEncoder !== portraitEncoder)
        #expect(landscapeEncoder.requests.first?.epoch.rawValue == 2)
        #expect(landscapeEncoder.requests.first?.forceKeyframe == true)
        fixture.completeNext(
            on: landscapeEncoder,
            decoderConfiguration: Data([4, 5, 6]),
            isKeyframe: true
        )

        for subscription in [first, late] {
            let configuration = try await subscription.next()
            let keyframe = try await subscription.next()
            #expect(try Self.kind(configuration) == .configuration)
            #expect(try Self.epoch(configuration).rawValue == 2)
            #expect(try Self.kind(keyframe) == .keyframe)
            #expect(try Self.epoch(keyframe).rawValue == 2)
        }

        first.cancel()
        late.cancel()
        fixture.drainQueue()
        fixture.hub.shutdown()
    }

    @Test("A requested synchronization emits exactly one bounded confirmation IDR")
    func synchronizationConfirmationIsBounded() throws {
        let fixture = Fixture()
        let video = try fixture.hub.openScreenStream(geometry: fixture.portraitGeometry)
        fixture.drainQueue()
        let initialRequests = fixture.source.currentFrameRequestCount

        fixture.emit(try fixture.frame(width: 200, height: 400, seed: 1))
        let encoder = try #require(fixture.factory.encoders.first)
        #expect(encoder.requests.first?.forceKeyframe == true)
        fixture.completeNext(
            on: encoder,
            decoderConfiguration: Data([1, 2, 3]),
            isKeyframe: true
        )
        #expect(fixture.source.currentFrameRequestCount == initialRequests + 1)

        fixture.emit(try fixture.frame(width: 200, height: 400, seed: 2))
        #expect(encoder.requests.first?.forceKeyframe == true)
        fixture.completeNext(on: encoder, decoderConfiguration: nil, isKeyframe: true)
        #expect(fixture.source.currentFrameRequestCount == initialRequests + 1)

        video.cancel()
        fixture.drainQueue()
        fixture.hub.shutdown()
    }

    @Test("Any geometry change starts a new epoch with configuration and IDR")
    func geometryChangeWithoutResizeStartsEpoch() async throws {
        let fixture = Fixture()
        let first = try fixture.hub.openScreenStream(geometry: fixture.portraitGeometry)
        fixture.drainQueue()
        fixture.emit(try fixture.frame(width: 200, height: 400, seed: 1))
        let firstEncoder = try #require(fixture.factory.encoders.first)
        fixture.completeNext(
            on: firstEncoder,
            decoderConfiguration: Data([1, 2, 3]),
            isKeyframe: true
        )
        _ = try await first.next()
        _ = try await first.next()
        _ = try await first.next()

        let upsideDownGeometry = try ScreenGeometry(
            viewportInScreenPoints: fixture.portraitGeometry.viewportInScreenPoints,
            pixelSize: fixture.portraitGeometry.pixelSize,
            scale: fixture.portraitGeometry.scale,
            devicePhysicalOrientation: .portraitUpsideDown
        )
        let late = try fixture.hub.openScreenStream(geometry: upsideDownGeometry)
        fixture.drainQueue()
        fixture.emit(try fixture.frame(width: 200, height: 400, seed: 2))

        let secondEncoder = try #require(fixture.factory.encoders.last)
        #expect(secondEncoder !== firstEncoder)
        #expect(firstEncoder.invalidateCount == 1)
        #expect(secondEncoder.requests.first?.epoch.rawValue == 2)
        #expect(secondEncoder.requests.first?.geometry == upsideDownGeometry)
        #expect(secondEncoder.requests.first?.forceKeyframe == true)
        fixture.completeNext(
            on: secondEncoder,
            decoderConfiguration: Data([4, 5, 6]),
            isKeyframe: true
        )

        for subscription in [first, late] {
            let configuration = try await subscription.next()
            let keyframe = try await subscription.next()
            #expect(try Self.kind(configuration) == .configuration)
            #expect(try Self.epoch(configuration).rawValue == 2)
            #expect(try Self.kind(keyframe) == .keyframe)
            #expect(try Self.epoch(keyframe).rawValue == 2)
        }

        first.cancel()
        late.cancel()
        fixture.drainQueue()
        fixture.hub.shutdown()
    }

    @Test("The other panel's frames reach subscribers as a companion sequence")
    func companionPanelReachesSubscribers() async throws {
        let fixture = Fixture()
        let video = try fixture.hub.openScreenStream(geometry: try fixture.foldedGeometry())
        fixture.drainQueue()
        #expect(fixture.source.selectedNativeSize == (try ScreenPixelSize(width: 200, height: 400)))
        #expect(fixture.source.observesUnselectedFrames)

        fixture.emitUnselected(try fixture.frame(width: 600, height: 300, seed: 1))
        let encoder = try #require(fixture.factory.encoders.first)
        #expect(encoder.requests.first?.forceKeyframe == true)
        #expect(encoder.requests.first?.geometry.pixelSize == (try ScreenPixelSize(width: 600, height: 300)))
        fixture.completeNext(on: encoder, decoderConfiguration: Data([1]), isKeyframe: true)

        guard case let .companion(configuration) = try #require(await video.next()),
              case let .companion(keyframe) = try #require(await video.next())
        else {
            Issue.record("Expected the companion configuration and keyframe.")
            return
        }
        #expect(configuration.kind == .configuration)
        #expect(keyframe.kind == .keyframe)
        #expect(keyframe.sequence == configuration.sequence + 1)

        fixture.emitUnselected(try fixture.frame(width: 600, height: 300, seed: 2))
        fixture.completeNext(on: encoder, decoderConfiguration: nil, isKeyframe: false)
        guard case let .companion(delta) = try #require(await video.next()) else {
            Issue.record("Expected a companion delta.")
            return
        }
        #expect(delta.kind == .delta)
        #expect(delta.epoch == keyframe.epoch)

        video.cancel()
        fixture.drainQueue()
        #expect(encoder.invalidateCount == 1)
        fixture.hub.shutdown()
    }

    @Test("A typed source terminal resumes pending video and visual consumers")
    func typedTerminal() async throws {
        let fixture = Fixture()
        let video = try fixture.hub.openScreenStream(geometry: fixture.portraitGeometry)
        let visual = try fixture.hub.openVisualObservation(geometry: fixture.portraitGeometry)
        let terminal = TrailError(
            code: .deviceChanged,
            message: "Framebuffer generation changed."
        )

        async let videoEvent = video.next()
        async let visualSample = visual.latest()
        fixture.failSource(with: terminal)

        do {
            _ = try await videoEvent
            Issue.record("Expected the video subscription to fail.")
        } catch let streamTerminal as ScreenStreamTerminal {
            #expect(streamTerminal.disposition == .producerFailure)
            #expect(streamTerminal.error.code == .deviceChanged)
        }
        do {
            _ = try await visualSample
            Issue.record("Expected the visual subscription to fail.")
        } catch let error as TrailError {
            #expect(error.code == .deviceChanged)
        }

        fixture.hub.shutdown()
        fixture.hub.shutdown()
        #expect(fixture.source.stopCount == 1)
    }

    @Test("Three subscribers fan out while one slow consumer recovers at a fresh IDR")
    func threeSubscriberBackpressure() async throws {
        let fixture = Fixture()
        let fastA = try fixture.hub.openScreenStream(geometry: fixture.portraitGeometry)
        let fastB = try fixture.hub.openScreenStream(geometry: fixture.portraitGeometry)
        let slow = try fixture.hub.openScreenStream(geometry: fixture.portraitGeometry)
        fixture.drainQueue()
        fixture.emit(try fixture.frame(width: 200, height: 400, seed: 1))
        let encoder = try #require(fixture.factory.encoders.first)
        fixture.completeNext(
            on: encoder,
            decoderConfiguration: Data([1, 2, 3]),
            isKeyframe: true
        )
        let singleProducer = fixture.hub.metricsDiagnostics().producer
        #expect(singleProducer.stablePixelCopyCount == 1)
        #expect(singleProducer.encodedPayloadMaterializationCount == 1)
        for subscription in [fastA, fastB] {
            _ = try await subscription.next()
            _ = try await subscription.next()
            guard let event = try await subscription.next(), case .statistics = event else {
                Issue.record("Expected initial stream statistics.")
                continue
            }
        }

        let requestsBeforePressure = fixture.source.currentFrameRequestCount
        var lastConsumedFastSequence: UInt64 = 0
        var slowSubscriberRequestedResynchronization = false
        for seed in UInt32(2) ... 12 {
            fixture.emit(try fixture.frame(width: 200, height: 400, seed: seed))
            fixture.completeNext(on: encoder, decoderConfiguration: nil, isKeyframe: false)
            fixture.drainQueue()
            if fixture.source.currentFrameRequestCount > requestsBeforePressure {
                slowSubscriberRequestedResynchronization = true
                break
            }
            lastConsumedFastSequence = try Self.sequence(await fastA.next())
            #expect(try Self.sequence(await fastB.next()) == lastConsumedFastSequence)
        }
        #expect(slowSubscriberRequestedResynchronization)

        fixture.emit(try fixture.frame(width: 200, height: 400, seed: 13))
        #expect(encoder.requests.first?.forceKeyframe == true)
        fixture.completeNext(on: encoder, decoderConfiguration: nil, isKeyframe: true)

        var preservedDelta: UInt64?
        var sharedConfiguration: UInt64?
        for subscription in [fastA, fastB] {
            let delta = try await subscription.next()
            let configuration = try await subscription.next()
            let keyframe = try await subscription.next()
            #expect(try Self.kind(delta) == .delta)
            #expect(try Self.kind(configuration) == .configuration)
            #expect(try Self.kind(keyframe) == .keyframe)
            let deltaSequence = try Self.sequence(delta)
            let configurationSequence = try Self.sequence(configuration)
            #expect(deltaSequence > lastConsumedFastSequence)
            #expect(preservedDelta == nil || preservedDelta == deltaSequence)
            preservedDelta = deltaSequence
            #expect(configurationSequence > deltaSequence)
            #expect(sharedConfiguration == nil || sharedConfiguration == configurationSequence)
            sharedConfiguration = configurationSequence
            #expect(try Self.sequence(keyframe) == configurationSequence + 1)
        }
        let preservedDeltaSequence = try #require(preservedDelta)
        let slowConfiguration = try await slow.next()
        let slowKeyframe = try await slow.next()
        #expect(try Self.kind(slowConfiguration) == .configuration)
        #expect(try Self.kind(slowKeyframe) == .keyframe)
        #expect(try Self.sequence(slowConfiguration) < Self.sequence(slowKeyframe))
        #expect(try Self.sequence(slowConfiguration) > preservedDeltaSequence)
        #expect(try Self.sequence(slowConfiguration) == sharedConfiguration)

        fastA.cancel()
        fastB.cancel()
        slow.cancel()
        fixture.drainQueue()
        fixture.hub.shutdown()
    }

    @Test("Statistics cadence requires both thirty encoded frames and five hundred milliseconds")
    func boundedStatisticsCadence() async throws {
        let fixture = Fixture()
        let video = try fixture.hub.openScreenStream(geometry: fixture.portraitGeometry)
        fixture.drainQueue()
        fixture.emit(try fixture.frame(width: 200, height: 400, seed: 1))
        let encoder = try #require(fixture.factory.encoders.first)
        fixture.completeNext(
            on: encoder,
            decoderConfiguration: Data([1, 2, 3]),
            isKeyframe: true
        )
        _ = try await video.next()
        _ = try await video.next()
        let initialStatistics = try Self.statistics(await video.next())
        #expect(initialStatistics.producer.encodedFrameCount == 1)

        fixture.clock.advance(by: 500_000_000)
        for seed in UInt32(2) ... 30 {
            try await fixture.publishDelta(seed: seed, encoder: encoder, to: video)
            #expect(fixture.onlySubscriberBufferedChunkCount == 0)
        }
        try await fixture.publishDelta(seed: 31, encoder: encoder, to: video)
        let frameBounded = try Self.statistics(await video.next())
        #expect(frameBounded.producer.encodedFrameCount == 31)

        for seed in UInt32(32) ... 61 {
            try await fixture.publishDelta(seed: seed, encoder: encoder, to: video)
            #expect(fixture.onlySubscriberBufferedChunkCount == 0)
        }
        fixture.clock.advance(by: 500_000_000)
        try await fixture.publishDelta(seed: 62, encoder: encoder, to: video)
        let timeBounded = try Self.statistics(await video.next())
        #expect(timeBounded.producer.encodedFrameCount == 62)
        #expect(
            timeBounded.sampledAtMonotonicNanoseconds
                - frameBounded.sampledAtMonotonicNanoseconds == 500_000_000
        )

        video.cancel()
        fixture.drainQueue()
        fixture.hub.shutdown()
    }

    @Test("One thousand open-frame-close cycles leave every producer gauge at zero")
    func thousandCycleResourceStress() throws {
        let sharedQueue = DispatchQueue(label: "stream-hub-stress-test")

        for cycle in 0 ..< 1_000 {
            let fixture = Fixture(
                queue: sharedQueue,
                initialClockNanoseconds: UInt64(cycle + 1) * 1_000
            )
            let video = try fixture.hub.openScreenStream(geometry: fixture.portraitGeometry)
            fixture.drainQueue()
            fixture.emit(try fixture.frame(width: 1, height: 1, seed: UInt32(cycle + 1)))
            let encoder = try #require(fixture.factory.encoders.first)
            fixture.completeNext(
                on: encoder,
                decoderConfiguration: Data([1]),
                isKeyframe: true
            )

            let live = fixture.hub.metricsDiagnostics().producer
            #expect(live.capturedFrameCount == 1)
            #expect(live.encodedFrameCount == 1)
            #expect(live.encodedPayloadMaterializationCount == 1)
            #expect(live.stablePixelCopyCount == 1)
            #expect(live.activeSourceCount == 1)
            #expect(live.activeEncoderCount == 1)
            #expect(live.activeSubscriberCount == 1)
            #expect(live.encodeInFlightCount == 0)
            #expect(live.pendingFrameCount == 0)
            let subscriber = try #require(
                fixture.hub.metricsDiagnostics().subscribers.first
            )
            #expect(
                subscriber.maximumBufferedChunkCount
                    <= UInt64(ScreenStreamLimits.maximumMailboxChunks)
            )
            #expect(
                subscriber.maximumBufferedByteCount
                    <= UInt64(ScreenStreamLimits.maximumMailboxBytes)
            )
            #expect(fixture.hub.statisticsSnapshots().count == 1)

            video.cancel()
            fixture.drainQueue()
            fixture.hub.shutdown()
            let closed = fixture.hub.metricsDiagnostics().producer
            #expect(closed.activeSourceCount == 0)
            #expect(closed.activeEncoderCount == 0)
            #expect(closed.activeSubscriberCount == 0)
            #expect(closed.registeredFramebufferCallbackCount == 0)
            #expect(closed.encodeInFlightCount == 0)
            #expect(closed.pendingFrameCount == 0)
            #expect(closed.encodedPayloadMaterializationCount == 1)
            #expect(closed.stablePixelCopyCount == 1)
            #expect(fixture.source.stopCount == 1)
            #expect(encoder.invalidateCount == 1)
        }
    }

    private static func kind(_ event: ScreenStreamEvent?) throws -> ScreenStreamChunkKind {
        guard case let .chunk(chunk) = try #require(event) else {
            Issue.record("Expected an encoded screen chunk.")
            return .delta
        }
        return chunk.kind
    }

    private static func epoch(_ event: ScreenStreamEvent?) throws -> ScreenStreamEpoch {
        guard case let .chunk(chunk) = try #require(event) else {
            Issue.record("Expected an encoded screen chunk.")
            return try ScreenStreamEpoch(rawValue: 1)
        }
        return chunk.epoch
    }

    private static func sequence(_ event: ScreenStreamEvent?) throws -> UInt64 {
        guard case let .chunk(chunk) = try #require(event) else {
            Issue.record("Expected an encoded screen chunk.")
            return 0
        }
        return chunk.sequence
    }

    private static func statistics(_ event: ScreenStreamEvent?) throws -> ScreenStreamStatistics {
        guard case let .statistics(statistics) = try #require(event) else {
            Issue.record("Expected screen stream statistics.")
            return ScreenStreamStatistics(
                sampledAtMonotonicNanoseconds: 0,
                epoch: try ScreenStreamEpoch(rawValue: 1),
                producer: .init(),
                subscriber: .init()
            )
        }
        return statistics
    }
}

private final class Fixture: Sendable {
    let queue: DispatchQueue
    let source = FakeHubFramebufferSource()
    let factory = FakeHubEncoderFactory()
    let clock: FakeRuntimeClock
    let metricsRecorder = ScreenStreamProducerMetricsRecorder()
    let hub: IOSSimulatorStreamHub
    let portraitGeometry: ScreenGeometry

    init(
        queue: DispatchQueue = DispatchQueue(label: "stream-hub-test"),
        initialClockNanoseconds: UInt64 = 1_000
    ) {
        self.queue = queue
        clock = FakeRuntimeClock(now: initialClockNanoseconds)
        hub = IOSSimulatorStreamHub(
            mediaQueue: queue,
            source: source,
            encoderFactory: factory,
            metricsRecorder: metricsRecorder,
            clock: clock
        )
        portraitGeometry = try! ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
            pixelSize: ScreenPixelSize(width: 200, height: 400),
            scale: 2,
            devicePhysicalOrientation: .portrait
        )
    }

    func frame(width: Int, height: Int, seed: UInt32) throws -> IOSSimulatorFramebuffer {
        let properties: [CFString: Any] = [
            kIOSurfaceWidth: width,
            kIOSurfaceHeight: height,
            kIOSurfaceBytesPerElement: 4,
            kIOSurfaceBytesPerRow: width * 4,
            kIOSurfaceAllocSize: width * height * 4,
            kIOSurfacePixelFormat: kCVPixelFormatType_32BGRA,
        ]
        let surface = try #require(IOSurfaceCreate(properties as CFDictionary))
        return IOSSimulatorFramebuffer(
            descriptor: IOSSimulatorFramebufferDescriptor(identifier: "main"),
            surface: surface,
            width: width,
            height: height,
            seed: seed,
            capturedAtMonotonicNanoseconds: clock.now()
        )
    }

    func emit(_ frame: IOSSimulatorFramebuffer) {
        queue.sync { source.emit(frame) }
    }

    func emitUnselected(_ frame: IOSSimulatorFramebuffer) {
        queue.sync { source.emitUnselected(frame) }
    }

    /// A two-panel device whose lit panel is the 200×400 one.
    func foldedGeometry() throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: portraitGeometry.viewportInScreenPoints,
            pixelSize: portraitGeometry.pixelSize,
            scale: portraitGeometry.scale,
            devicePhysicalOrientation: .portrait,
            display: ScreenDisplay(
                identifier: 1,
                panelCount: 2,
                posture: .folded,
                nativePixelSize: ScreenPixelSize(width: 200, height: 400),
                contentRotation: 0
            )
        )
    }

    func failSource(with error: TrailError) {
        queue.sync { source.fail(with: error) }
    }

    func completeNext(
        on encoder: FakeHubEncoder,
        decoderConfiguration: Data?,
        isKeyframe: Bool
    ) {
        queue.sync {
            encoder.completeNext(
                decoderConfiguration: decoderConfiguration,
                isKeyframe: isKeyframe
            )
        }
    }

    func completeNextUnchanged(on encoder: FakeHubEncoder) {
        queue.sync {
            encoder.completeNextUnchanged()
        }
    }

    func drainQueue() {
        queue.sync {}
    }

    var onlySubscriberBufferedChunkCount: UInt64? {
        hub.metricsDiagnostics().subscribers.first?.statistics.bufferedChunkCount
    }

    func publishDelta(
        seed: UInt32,
        encoder: FakeHubEncoder,
        to subscription: any PlatformScreenStreamSubscription
    ) async throws {
        emit(try frame(width: 200, height: 400, seed: seed))
        completeNext(on: encoder, decoderConfiguration: nil, isKeyframe: false)
        guard case let .chunk(chunk) = try #require(await subscription.next()) else {
            Issue.record("Expected an encoded delta chunk.")
            return
        }
        #expect(chunk.kind == .delta)
    }
}

private final class FakeHubFramebufferSource: IOSSimulatorFramebufferSourcing, Sendable {
    private struct State {
        var onFrame: (@Sendable (IOSSimulatorFramebuffer) -> Void)?
        var onTerminal: (@Sendable (TrailError) -> Void)?
        var startCount = 0
        var stopCount = 0
        var currentFrameRequestCount = 0
        var selectedNativeSize: ScreenPixelSize?
        var onUnselectedFrame: (@Sendable (IOSSimulatorFramebuffer) -> Void)?
    }

    private let state = Mutex(State())

    var selectedNativeSize: ScreenPixelSize? { state.withLock { $0.selectedNativeSize } }
    var observesUnselectedFrames: Bool { state.withLock { $0.onUnselectedFrame != nil } }

    func select(
        nativePixelSize: ScreenPixelSize?,
        onUnselectedDamage: (@Sendable () -> Void)?
    ) {
        state.withLock { $0.selectedNativeSize = nativePixelSize }
    }

    func observeUnselectedFrames(_ handler: (@Sendable (IOSSimulatorFramebuffer) -> Void)?) {
        state.withLock { $0.onUnselectedFrame = handler }
    }

    func emitUnselected(_ frame: IOSSimulatorFramebuffer) {
        state.withLock { $0.onUnselectedFrame }?(frame)
    }

    var startCount: Int { state.withLock { $0.startCount } }
    var stopCount: Int { state.withLock { $0.stopCount } }
    var currentFrameRequestCount: Int { state.withLock { $0.currentFrameRequestCount } }

    func start(
        onFrame: @escaping @Sendable (IOSSimulatorFramebuffer) -> Void,
        onTerminal: @escaping @Sendable (TrailError) -> Void
    ) throws {
        state.withLock {
            $0.onFrame = onFrame
            $0.onTerminal = onTerminal
            $0.startCount += 1
        }
    }

    func requestCurrentFrame() {
        state.withLock { $0.currentFrameRequestCount += 1 }
    }

    func stop() {
        state.withLock {
            guard $0.onFrame != nil || $0.onTerminal != nil else { return }
            $0.onFrame = nil
            $0.onTerminal = nil
            $0.stopCount += 1
        }
    }

    func emit(_ frame: IOSSimulatorFramebuffer) {
        state.withLock { $0.onFrame }?(frame)
    }

    func fail(with error: TrailError) {
        state.withLock { $0.onTerminal }?(error)
    }
}

private final class FakeHubEncoderFactory: IOSSimulatorH264EncoderFactory, Sendable {
    private let state = Mutex<[FakeHubEncoder]>([])
    var encoders: [FakeHubEncoder] { state.withLock { $0 } }

    func makeEncoder(
        mediaQueue: DispatchQueue,
        width: Int,
        height: Int,
        quarterTurns: Int,
        metricsRecorder: ScreenStreamProducerMetricsRecorder,
        clock: any RuntimeClock
    ) throws -> any IOSSimulatorH264Encoding {
        let encoder = FakeHubEncoder(metricsRecorder: metricsRecorder)
        state.withLock { $0.append(encoder) }
        return encoder
    }
}

private final class FakeHubEncoder: IOSSimulatorH264Encoding, Sendable {
    struct Request: Sendable {
        let frame: IOSSimulatorFramebuffer
        let geometry: ScreenGeometry
        let epoch: ScreenStreamEpoch
        let sequence: UInt64
        let forceKeyframe: Bool
        let completion: @Sendable (
            Result<IOSSimulatorH264EncodingOutcome, TrailError>
        ) -> Void
    }

    private struct State {
        var requests: [Request] = []
        var invalidateCount = 0
    }

    private let state = Mutex(State())
    private let metricsRecorder: ScreenStreamProducerMetricsRecorder
    var requests: [Request] { state.withLock { $0.requests } }
    var invalidateCount: Int { state.withLock { $0.invalidateCount } }

    init(metricsRecorder: ScreenStreamProducerMetricsRecorder) {
        self.metricsRecorder = metricsRecorder
    }

    func encode(
        frame: IOSSimulatorFramebuffer,
        geometry: ScreenGeometry,
        epoch: ScreenStreamEpoch,
        sequence: UInt64,
        forceKeyframe: Bool,
        completion: @escaping @Sendable (
            Result<IOSSimulatorH264EncodingOutcome, TrailError>
        ) -> Void
    ) {
        state.withLock {
            $0.requests.append(Request(
                frame: frame,
                geometry: geometry,
                epoch: epoch,
                sequence: sequence,
                forceKeyframe: forceKeyframe,
                completion: completion
            ))
        }
    }

    func invalidate() {
        state.withLock { $0.invalidateCount += 1 }
    }

    func completeNext(decoderConfiguration: Data?, isKeyframe: Bool) {
        let request = state.withLock { $0.requests.removeFirst() }
        let payload = Data([9, 8, 7])
        let pixelCount = request.frame.width
            .multipliedReportingOverflow(by: request.frame.height)
        let byteCount = pixelCount.partialValue.multipliedReportingOverflow(by: 4)
        let stableByteCount = pixelCount.overflow || byteCount.overflow
            ? Int.max
            : byteCount.partialValue
        metricsRecorder.recordStablePixelCopy(
            epoch: request.epoch,
            byteCount: stableByteCount
        )
        metricsRecorder.recordEncodedPayloadMaterialization(
            epochRawValue: request.epoch.rawValue,
            byteCount: payload.count
        )
        request.completion(.success(.encoded(IOSSimulatorH264EncodedFrame(
            epoch: request.epoch,
            sequence: request.sequence,
            capturedAtMonotonicNanoseconds: request.frame.capturedAtMonotonicNanoseconds,
            geometry: request.geometry,
            isKeyframe: isKeyframe,
            decoderConfiguration: decoderConfiguration,
            payload: payload
        ))))
    }

    func completeNextUnchanged() {
        let request = state.withLock { $0.requests.removeFirst() }
        request.completion(.success(.unchanged))
    }
}
