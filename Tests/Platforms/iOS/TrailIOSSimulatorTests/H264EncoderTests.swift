import CoreMedia
import CoreVideo
import Foundation
import IOSurface
import Synchronization
import Testing
import TrailRuntime
import VideoToolbox
import TrailH264Encoding
@testable import TrailIOSSimulator

@Suite("R5 iOS Simulator H.264 encoder")
struct H264EncoderTests {
    @Test("Copies IOSurface pixels into stable pooled storage before asynchronous encode")
    func stableCopyAndLowLatencyDefaults() throws {
        let mediaQueue = DispatchQueue(label: "h264-stable-copy-test")
        let session = FakeH264CompressionSession()
        let factory = FakeH264CompressionSessionFactory(session: session)
        let frame = try Self.frame(width: 4, height: 3, bgra: [7, 11, 19, 255])
        let epoch = try ScreenStreamEpoch(rawValue: 1)
        let metricsRecorder = ScreenStreamProducerMetricsRecorder()
        metricsRecorder.beginEpoch(epoch)
        let encoder = try IOSSimulatorH264Encoder(
            mediaQueue: mediaQueue,
            width: 4,
            height: 3,
            metricsRecorder: metricsRecorder,
            sessionFactory: factory
        )
        let results = Mutex<[Result<IOSSimulatorH264EncodingOutcome, TrailError>]>([])

        mediaQueue.sync {
            encoder.encode(
                frame: frame,
                geometry: Self.geometry(width: 4, height: 3),
                epoch: epoch,
                sequence: 1,
                forceKeyframe: true
            ) { result in
                results.withLock { $0.append(result) }
            }
        }
        #expect(session.pendingCount == 1)
        #expect(session.firstPixelBGRA == [7, 11, 19, 255])
        let copyStatistics = metricsRecorder.snapshot(epoch: epoch)
        #expect(copyStatistics.stablePixelCopyCount == 1)
        #expect(copyStatistics.stablePixelCopiedByteCount == 48)

        try Self.fill(frame.surface, width: 4, height: 3, bgra: [31, 37, 41, 255])
        #expect(session.firstPixelBGRA == [7, 11, 19, 255])

        mediaQueue.sync {
            #expect(session.completeNext(.success(.encoded(.init(
                isKeyframe: true,
                decoderConfiguration: Data([1, 100, 0, 31]),
                payload: Data([0, 0, 0, 2, 0x65, 0x80])
            )))))
            encoder.invalidate()
            encoder.invalidate()
        }

        let result = try #require(results.withLock { $0.first })
        guard case let .encoded(encoded) = try result.get() else {
            Issue.record("A forced frame must be encoded.")
            return
        }
        #expect(encoded.decoderConfiguration == Data([1, 100, 0, 31]))
        #expect(encoded.isKeyframe)
        #expect(session.invalidateCount == 1)
        let configuration = try #require(factory.configuration)
        #expect(configuration.targetFrameRate == 60)
        #expect(configuration.averageBitRate == 6_000_000)
        #expect(configuration.maximumKeyFrameInterval == 600)
        #expect(session.forceKeyframeValues == [true])
        #expect(session.presentationTimes == [CMTime(value: 1, timescale: 60)])
    }

    @Test("A VideoToolbox backpressure drop is non-terminal and counted")
    func compressionDropIsNonTerminal() throws {
        let mediaQueue = DispatchQueue(label: "h264-compression-drop-test")
        let session = FakeH264CompressionSession()
        let epoch = try ScreenStreamEpoch(rawValue: 1)
        let metricsRecorder = ScreenStreamProducerMetricsRecorder()
        metricsRecorder.beginEpoch(epoch)
        let encoder = try IOSSimulatorH264Encoder(
            mediaQueue: mediaQueue,
            width: 2,
            height: 2,
            metricsRecorder: metricsRecorder,
            sessionFactory: FakeH264CompressionSessionFactory(session: session)
        )
        let frame = try Self.frame(width: 2, height: 2, bgra: [1, 2, 3, 255])
        let result = Mutex<Result<IOSSimulatorH264EncodingOutcome, TrailError>?>(nil)

        mediaQueue.sync {
            encoder.encode(
                frame: frame,
                geometry: Self.geometry(width: 2, height: 2),
                epoch: epoch,
                sequence: 1,
                forceKeyframe: true
            ) { outcome in
                result.withLock { $0 = outcome }
            }
            #expect(session.completeNext(.success(.dropped)))
        }

        guard case .success(.dropped)? = result.withLock({ $0 }) else {
            Issue.record("A hardware backpressure drop must remain a typed non-terminal outcome.")
            return
        }
        let statistics = metricsRecorder.snapshot(epoch: epoch)
        #expect(statistics.producerDroppedFrameCount == 1)
        #expect(statistics.encodedFrameCount == 0)
    }

    @Test("Emits avcC exactly once per epoch and preserves frame metadata")
    func configurationPerEpoch() throws {
        let mediaQueue = DispatchQueue(label: "h264-epoch-test")
        let session = FakeH264CompressionSession()
        let encoder = try IOSSimulatorH264Encoder(
            mediaQueue: mediaQueue,
            width: 2,
            height: 2,
            sessionFactory: FakeH264CompressionSessionFactory(session: session)
        )
        let frame = try Self.frame(width: 2, height: 2, bgra: [1, 2, 3, 255])
        let geometry = Self.geometry(width: 2, height: 2)
        let firstEpoch = try ScreenStreamEpoch(rawValue: 1)
        let secondEpoch = try ScreenStreamEpoch(rawValue: 2)
        let results = Mutex<[Result<IOSSimulatorH264EncodingOutcome, TrailError>]>([])
        let configuration = Data([1, 66, 0, 31])

        mediaQueue.sync {
            for (sequence, epoch) in [(UInt64(1), firstEpoch), (2, firstEpoch), (3, secondEpoch)] {
                encoder.encode(
                    frame: frame,
                    geometry: geometry,
                    epoch: epoch,
                    sequence: sequence,
                    forceKeyframe: true
                ) { result in
                    results.withLock { $0.append(result) }
                }
                #expect(session.completeNext(.success(.encoded(.init(
                    isKeyframe: true,
                    decoderConfiguration: configuration,
                    payload: Data([0, 0, 0, 1, UInt8(sequence)])
                )))))
            }
            encoder.invalidate()
        }

        let encoded = try results.withLock { results in
            try results.map { result -> IOSSimulatorH264EncodedFrame in
                guard case let .encoded(frame) = try result.get() else {
                    throw TrailError(
                        code: .hostTransportUnavailable,
                        message: "A forced frame was unexpectedly deduplicated."
                    )
                }
                return frame
            }
        }
        #expect(encoded.map(\.sequence) == [1, 2, 3])
        #expect(encoded.map(\.epoch) == [firstEpoch, firstEpoch, secondEpoch])
        #expect(encoded.map(\.decoderConfiguration) == [configuration, nil, configuration])
        #expect(encoded.allSatisfy { $0.geometry == geometry })
        #expect(session.forceKeyframeValues == [true, true, true])
    }

    @Test("Skips an identical non-forced framebuffer without copying or encoding")
    func identicalContentIsUnchanged() throws {
        let mediaQueue = DispatchQueue(label: "h264-identical-content-test")
        let session = FakeH264CompressionSession()
        let metricsRecorder = ScreenStreamProducerMetricsRecorder()
        let epoch = try ScreenStreamEpoch(rawValue: 1)
        metricsRecorder.beginEpoch(epoch)
        let encoder = try IOSSimulatorH264Encoder(
            mediaQueue: mediaQueue,
            width: 3,
            height: 2,
            metricsRecorder: metricsRecorder,
            sessionFactory: FakeH264CompressionSessionFactory(session: session)
        )
        let frame = try Self.frame(width: 3, height: 2, bgra: [1, 2, 3, 255])
        let geometry = Self.geometry(width: 3, height: 2)
        let outcomes = Mutex<[IOSSimulatorH264EncodingOutcome]>([])

        mediaQueue.sync {
            encoder.encode(
                frame: frame,
                geometry: geometry,
                epoch: epoch,
                sequence: 1,
                forceKeyframe: true
            ) { result in
                if case let .success(outcome) = result {
                    outcomes.withLock { $0.append(outcome) }
                }
            }
            #expect(session.completeNext(.success(.encoded(.init(
                isKeyframe: true,
                decoderConfiguration: Data([1, 66, 0, 31]),
                payload: Data([0, 0, 0, 1, 0x65])
            )))))
            encoder.encode(
                frame: frame,
                geometry: geometry,
                epoch: epoch,
                sequence: 2,
                forceKeyframe: false
            ) { result in
                if case let .success(outcome) = result {
                    outcomes.withLock { $0.append(outcome) }
                }
            }
        }

        #expect(session.pendingCount == 0)
        #expect(session.forceKeyframeValues == [true])
        #expect(outcomes.withLock { $0.count } == 2)
        #expect(outcomes.withLock { $0.last } == .unchanged)
        let statistics = metricsRecorder.snapshot(epoch: epoch)
        #expect(statistics.stablePixelCopyCount == 1)
        #expect(statistics.stablePixelCopiedByteCount == 24)
    }

    @Test("Encodes when one BGRA byte changes despite an unchanged surface identity and seed")
    func oneByteChangeIsEncoded() throws {
        let mediaQueue = DispatchQueue(label: "h264-one-byte-change-test")
        let session = FakeH264CompressionSession()
        let metricsRecorder = ScreenStreamProducerMetricsRecorder()
        let epoch = try ScreenStreamEpoch(rawValue: 1)
        metricsRecorder.beginEpoch(epoch)
        let encoder = try IOSSimulatorH264Encoder(
            mediaQueue: mediaQueue,
            width: 3,
            height: 2,
            metricsRecorder: metricsRecorder,
            sessionFactory: FakeH264CompressionSessionFactory(session: session)
        )
        let frame = try Self.frame(width: 3, height: 2, bgra: [1, 2, 3, 255])
        let geometry = Self.geometry(width: 3, height: 2)
        let outcomes = Mutex<[IOSSimulatorH264EncodingOutcome]>([])

        mediaQueue.sync {
            encoder.encode(
                frame: frame,
                geometry: geometry,
                epoch: epoch,
                sequence: 1,
                forceKeyframe: true
            ) { _ in }
            #expect(session.completeNext(.success(.encoded(.init(
                isKeyframe: true,
                decoderConfiguration: Data([1, 66, 0, 31]),
                payload: Data([0, 0, 0, 1, 0x65])
            )))))
        }
        try Self.mutateByte(frame.surface, row: 1, column: 2, component: 3)
        mediaQueue.sync {
            encoder.encode(
                frame: frame,
                geometry: geometry,
                epoch: epoch,
                sequence: 2,
                forceKeyframe: false
            ) { result in
                if case let .success(outcome) = result {
                    outcomes.withLock { $0.append(outcome) }
                }
            }
        }

        #expect(session.pendingCount == 1)
        #expect(session.forceKeyframeValues == [true, false])
        #expect(metricsRecorder.snapshot(epoch: epoch).stablePixelCopyCount == 2)
        mediaQueue.sync {
            #expect(session.completeNext(.success(.encoded(.init(
                isKeyframe: false,
                decoderConfiguration: nil,
                payload: Data([0, 0, 0, 1, 0x41])
            )))))
        }
        #expect(outcomes.withLock { outcomes in
            guard case .encoded = outcomes.first else { return false }
            return true
        })
    }

    @Test("A forced keyframe bypasses exact-content deduplication")
    func forceKeyframeBypassesDeduplication() throws {
        let mediaQueue = DispatchQueue(label: "h264-forced-identical-test")
        let session = FakeH264CompressionSession()
        let metricsRecorder = ScreenStreamProducerMetricsRecorder()
        let epoch = try ScreenStreamEpoch(rawValue: 1)
        metricsRecorder.beginEpoch(epoch)
        let encoder = try IOSSimulatorH264Encoder(
            mediaQueue: mediaQueue,
            width: 2,
            height: 2,
            metricsRecorder: metricsRecorder,
            sessionFactory: FakeH264CompressionSessionFactory(session: session)
        )
        let frame = try Self.frame(width: 2, height: 2, bgra: [4, 5, 6, 255])
        let geometry = Self.geometry(width: 2, height: 2)

        mediaQueue.sync {
            for sequence in UInt64(1) ... 2 {
                encoder.encode(
                    frame: frame,
                    geometry: geometry,
                    epoch: epoch,
                    sequence: sequence,
                    forceKeyframe: true
                ) { _ in }
                #expect(session.pendingCount == 1)
                #expect(session.completeNext(.success(.encoded(.init(
                    isKeyframe: true,
                    decoderConfiguration: Data([1, 66, 0, 31]),
                    payload: Data([0, 0, 0, 1, 0x65])
                )))))
            }
        }

        #expect(session.forceKeyframeValues == [true, true])
        #expect(metricsRecorder.snapshot(epoch: epoch).stablePixelCopyCount == 2)
    }

    @Test("Feeds VideoToolbox a regular presentation timeline independent of capture jitter")
    func regularPresentationTimeline() throws {
        let mediaQueue = DispatchQueue(label: "h264-presentation-timeline-test")
        let session = FakeH264CompressionSession()
        let encoder = try IOSSimulatorH264Encoder(
            mediaQueue: mediaQueue,
            width: 2,
            height: 2,
            configuration: .init(targetFrameRate: 24),
            sessionFactory: FakeH264CompressionSessionFactory(session: session)
        )
        let frame = try Self.frame(width: 2, height: 2, bgra: [1, 2, 3, 255])
        let epoch = try ScreenStreamEpoch(rawValue: 1)

        mediaQueue.sync {
            for sequence in UInt64(1) ... 3 {
                encoder.encode(
                    frame: frame,
                    geometry: Self.geometry(width: 2, height: 2),
                    epoch: epoch,
                    sequence: sequence,
                    forceKeyframe: true
                ) { _ in }
                #expect(session.completeNext(.success(.encoded(.init(
                    isKeyframe: true,
                    decoderConfiguration: Data([1, 66, 0, 31]),
                    payload: Data([0, 0, 0, 2, 0x65, 0x80])
                )))))
            }
        }

        #expect(session.presentationTimes == [
            CMTime(value: 1, timescale: 24),
            CMTime(value: 2, timescale: 24),
            CMTime(value: 3, timescale: 24),
        ])
    }


    private static func geometry(width: Int, height: Int) -> ScreenGeometry {
        try! ScreenGeometry(
            viewportInScreenPoints: ScreenRect(
                x: 0,
                y: 0,
                width: Double(width),
                height: Double(height)
            ),
            pixelSize: ScreenPixelSize(width: width, height: height),
            scale: 1,
            devicePhysicalOrientation: .portrait
        )
    }

    private static func frame(
        width: Int,
        height: Int,
        bgra: [UInt8]
    ) throws -> IOSSimulatorFramebuffer {
        let descriptor = IOSSimulatorFramebufferDescriptor(identifier: "encoder-test")
        let properties: [CFString: Any] = [
            kIOSurfaceWidth: width,
            kIOSurfaceHeight: height,
            kIOSurfaceBytesPerElement: 4,
            kIOSurfaceBytesPerRow: width * 4,
            kIOSurfaceAllocSize: width * height * 4,
            kIOSurfacePixelFormat: kCVPixelFormatType_32BGRA,
        ]
        let surface = try #require(IOSurfaceCreate(properties as CFDictionary))
        try fill(surface, width: width, height: height, bgra: bgra)
        return IOSSimulatorFramebuffer(
            descriptor: descriptor,
            surface: surface,
            width: width,
            height: height,
            seed: 1,
            capturedAtMonotonicNanoseconds: 123_456_789
        )
    }

    private static func fill(
        _ surface: IOSurface,
        width: Int,
        height: Int,
        bgra: [UInt8]
    ) throws {
        #expect(bgra.count == 4)
        var seed: UInt32 = 0
        #expect(IOSurfaceLock(surface, [], &seed) == kIOReturnSuccess)
        let base = IOSurfaceGetBaseAddress(surface).assumingMemoryBound(to: UInt8.self)
        let bytesPerRow = IOSurfaceGetBytesPerRow(surface)
        for row in 0 ..< height {
            for column in 0 ..< width {
                let offset = row * bytesPerRow + column * 4
                base[offset] = bgra[0]
                base[offset + 1] = bgra[1]
                base[offset + 2] = bgra[2]
                base[offset + 3] = bgra[3]
            }
        }
        #expect(IOSurfaceUnlock(surface, [], &seed) == kIOReturnSuccess)
    }

    private static func mutateByte(
        _ surface: IOSurface,
        row: Int,
        column: Int,
        component: Int
    ) throws {
        var seed: UInt32 = 0
        #expect(IOSurfaceLock(surface, [], &seed) == kIOReturnSuccess)
        let bytesPerRow = IOSurfaceGetBytesPerRow(surface)
        let offset = row * bytesPerRow + column * 4 + component
        let base = IOSurfaceGetBaseAddress(surface).assumingMemoryBound(to: UInt8.self)
        base[offset] ^= 0x01
        #expect(IOSurfaceUnlock(surface, [], &seed) == kIOReturnSuccess)
    }
}

private final class FakeH264CompressionSessionFactory:
    H264CompressionSessionFactory,
    Sendable
{
    private let state = Mutex<H264EncoderConfiguration?>(nil)
    let session: FakeH264CompressionSession

    init(session: FakeH264CompressionSession) {
        self.session = session
    }

    var configuration: H264EncoderConfiguration? {
        state.withLock { $0 }
    }

    func makeSession(
        width: Int,
        height: Int,
        configuration: H264EncoderConfiguration,
        mediaQueue: DispatchQueue,
        metricsRecorder: ScreenStreamProducerMetricsRecorder,
        clock: any RuntimeClock
    ) throws -> any H264CompressionSession {
        state.withLock { $0 = configuration }
        return session
    }
}

private final class FakeH264CompressionSession: H264CompressionSession, Sendable {
    private struct Pending {
        let forceKeyframe: Bool
        let completion: @Sendable (
            Result<H264CompressionOutcome, TrailError>
        ) -> Void
    }

    private struct State {
        var pending: [Pending] = []
        var copiedFirstPixels: [[UInt8]] = []
        var forceKeyframeValues: [Bool] = []
        var presentationTimes: [CMTime] = []
        var invalidateCount = 0
    }

    private let state = Mutex(State())

    var pendingCount: Int { state.withLock { $0.pending.count } }
    var invalidateCount: Int { state.withLock { $0.invalidateCount } }
    var forceKeyframeValues: [Bool] { state.withLock { $0.forceKeyframeValues } }
    var presentationTimes: [CMTime] { state.withLock { $0.presentationTimes } }

    var firstPixelBGRA: [UInt8]? {
        state.withLock { $0.copiedFirstPixels.first }
    }

    func encode(
        pixelBuffer: CVPixelBuffer,
        presentationTime: CMTime,
        epochRawValue: UInt64,
        forceKeyframe: Bool,
        completion: @escaping @Sendable (
            Result<H264CompressionOutcome, TrailError>
        ) -> Void
    ) {
        #expect(CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess)
        let copiedFirstPixel: [UInt8]
        if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            copiedFirstPixel = [bytes[0], bytes[1], bytes[2], bytes[3]]
        } else {
            copiedFirstPixel = []
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)
        state.withLock {
            $0.pending.append(Pending(
                forceKeyframe: forceKeyframe,
                completion: completion
            ))
            $0.copiedFirstPixels.append(copiedFirstPixel)
            $0.forceKeyframeValues.append(forceKeyframe)
            $0.presentationTimes.append(presentationTime)
        }
    }

    func invalidate() {
        state.withLock { $0.invalidateCount += 1 }
    }

    func completeNext(
        _ result: Result<H264CompressionOutcome, TrailError>
    ) -> Bool {
        let pending = state.withLock { state -> Pending? in
            guard !state.pending.isEmpty else { return nil }
            return state.pending.removeFirst()
        }
        guard let pending else { return false }
        pending.completion(result)
        return true
    }
}
