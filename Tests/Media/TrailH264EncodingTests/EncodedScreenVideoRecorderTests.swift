@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Synchronization
import Testing
import TrailMedia
@testable import TrailScreenRecording
import TrailRuntime
import VideoToolbox

@Suite("Encoded screen video recorder (passthrough H.264 to fragmented MP4)", .timeLimit(.minutes(2)))
struct EncodedScreenVideoRecorderTests {
    // MARK: - Recorder behaviour

    @Test("Starts at the first paired sync point, writes deltas and closes one playable segment")
    func recordsOneSegment() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let stream = try H264TestStream.encode(width: 160, height: 96, frames: 8)
        let subscription = FakeScreenSubscription()
        let detaches = Counter()
        let clock = ManualClock(now: Self.base)

        let epoch = try ScreenStreamEpoch(rawValue: 1)
        try subscription.push(chunk(.configuration, stream, epoch: epoch, index: 0, at: Self.base))
        for index in stream.units.indices {
            try subscription.push(chunk(
                stream.units[index].isKeyframe ? .keyframe : .delta,
                stream, epoch: epoch, index: index, at: Self.time(index), payload: stream.units[index].payload
            ))
        }

        let recorder = try await EncodedScreenVideoRecorder.start(
            directory: directory,
            subscription: subscription,
            clock: clock,
            startupTimeoutNanoseconds: 5_000_000_000,
            onDetach: { detaches.increment() }
        )
        await subscription.waitUntilIdle()
        let stopAt = Self.time(stream.units.count)
        clock.set(stopAt)

        let media = await recorder.stop()
        let again = await recorder.stop()

        #expect(media == again)
        #expect(media.segments.count == 1)
        let segment = try #require(media.segments.first)
        #expect(segment.panel == "panel-0")
        #expect(segment.file == "panel-0/0001.mp4")
        #expect(segment.codec == "h264")
        #expect(segment.frames == UInt64(stream.units.count))
        #expect(segment.startNanoseconds == 0)
        #expect(media.durationNanoseconds == stopAt - Self.base)
        #expect(detaches.value == 1)
        #expect(subscription.cancelCount >= 1)
        #expect(await recorder.unexpectedTermination?() == nil)

        let url = directory.appendingPathComponent(segment.file)
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try #require(tracks.first)
        #expect(Self.countSamples(asset: asset, track: track) == stream.units.count)
        let duration = try await asset.load(.duration).seconds
        let expected = Double(stopAt - Self.base) / 1_000_000_000
        #expect(abs(duration - expected) < 0.1)

        let events = try readTimeline(directory)
        let segmentEvent = try #require(events.first { $0.kind == .segment })
        #expect(segmentEvent.t == 0)
        #expect(segmentEvent.file == "panel-0/0001.mp4")
        #expect(segmentEvent.pixelSize == (try ScreenPixelSize(width: 160, height: 96)))
        let geometryEvent = try #require(events.first { $0.kind == .geometry })
        #expect(geometryEvent.t == 0)
        #expect(events.filter { $0.kind == .geometry }.count == 1)
    }

    @Test("Ignores deltas before the first keyframe and keyframes without a matching-epoch configuration")
    func waitsForPairedSyncPoint() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let stream = try H264TestStream.encode(width: 160, height: 96, frames: 4)
        let subscription = FakeScreenSubscription()
        let clock = ManualClock(now: Self.base)
        let epoch1 = try ScreenStreamEpoch(rawValue: 1)
        let epoch2 = try ScreenStreamEpoch(rawValue: 2)
        let key = stream.units[0].payload

        // Delta first, then a keyframe with no configuration at all.
        try subscription.push(chunk(.delta, stream, epoch: epoch1, index: 1, at: Self.time(0), payload: stream.units[1].payload))
        try subscription.push(chunk(.keyframe, stream, epoch: epoch1, index: 0, at: Self.time(1), payload: key))
        // Configuration of epoch 2, then a keyframe still tagged epoch 1.
        try subscription.push(chunk(.configuration, stream, epoch: epoch2, index: 0, at: Self.time(2)))
        try subscription.push(chunk(.keyframe, stream, epoch: epoch1, index: 0, at: Self.time(3), payload: key))
        // The paired sync point: recording starts here (t = 0) with 1 keyframe + 2 deltas.
        try subscription.push(chunk(.keyframe, stream, epoch: epoch2, index: 0, at: Self.time(4), payload: key))
        try subscription.push(chunk(.delta, stream, epoch: epoch2, index: 1, at: Self.time(5), payload: stream.units[1].payload))
        try subscription.push(chunk(.delta, stream, epoch: epoch2, index: 2, at: Self.time(6), payload: stream.units[2].payload))

        let recorder = try await EncodedScreenVideoRecorder.start(
            directory: directory,
            subscription: subscription,
            clock: clock,
            startupTimeoutNanoseconds: 5_000_000_000
        )
        await subscription.waitUntilIdle()
        clock.set(Self.time(7))
        let media = await recorder.stop()

        let segment = try #require(media.segments.first)
        #expect(media.segments.count == 1)
        #expect(segment.frames == 3)
        #expect(media.durationNanoseconds == Self.time(7) - Self.time(4))
        let events = try readTimeline(directory)
        #expect(events.first { $0.kind == .segment }?.t == 0)
    }

    @Test("A new configuration with a new epoch closes the segment and opens the next one")
    func newConfigurationOpensNextSegment() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try H264TestStream.encode(width: 160, height: 96, frames: 4)
        let second = try H264TestStream.encode(width: 192, height: 112, frames: 3)
        #expect(first.avcC != second.avcC)
        let subscription = FakeScreenSubscription()
        let clock = ManualClock(now: Self.base)
        let epoch1 = try ScreenStreamEpoch(rawValue: 1)
        let epoch2 = try ScreenStreamEpoch(rawValue: 2)

        try subscription.push(chunk(.configuration, first, epoch: epoch1, index: 0, at: Self.time(0)))
        for index in first.units.indices {
            try subscription.push(chunk(
                first.units[index].isKeyframe ? .keyframe : .delta,
                first, epoch: epoch1, index: index, at: Self.time(index), payload: first.units[index].payload
            ))
        }
        try subscription.push(chunk(.configuration, second, epoch: epoch2, index: 0, at: Self.time(10)))
        for index in second.units.indices {
            try subscription.push(chunk(
                second.units[index].isKeyframe ? .keyframe : .delta,
                second, epoch: epoch2, index: index, at: Self.time(10 + index), payload: second.units[index].payload
            ))
        }

        let recorder = try await EncodedScreenVideoRecorder.start(
            directory: directory,
            subscription: subscription,
            clock: clock,
            startupTimeoutNanoseconds: 5_000_000_000
        )
        await subscription.waitUntilIdle()
        clock.set(Self.time(14))
        let media = await recorder.stop()

        #expect(media.segments.map(\.file) == ["panel-0/0001.mp4", "panel-0/0002.mp4"])
        #expect(media.segments.map(\.frames) == [UInt64(first.units.count), UInt64(second.units.count)])
        #expect(media.segments[1].startNanoseconds == Self.time(10) - Self.base)
        #expect(media.segments[1].pixelSize == (try ScreenPixelSize(width: 192, height: 112)))
        for segment in media.segments {
            #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent(segment.file).path))
        }
        let segmentEvents = try readTimeline(directory).filter { $0.kind == .segment }
        #expect(segmentEvents.map(\.file) == ["panel-0/0001.mp4", "panel-0/0002.mp4"])
    }

    @Test("A changed visible size with the same configuration also starts a new segment")
    func changedVisibleSizeOpensNextSegment() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let stream = try H264TestStream.encode(width: 160, height: 96, frames: 3)
        let subscription = FakeScreenSubscription()
        let clock = ManualClock(now: Self.base)
        let epoch1 = try ScreenStreamEpoch(rawValue: 1)
        let epoch2 = try ScreenStreamEpoch(rawValue: 2)

        try subscription.push(chunk(.configuration, stream, epoch: epoch1, index: 0, at: Self.time(0)))
        try subscription.push(chunk(.keyframe, stream, epoch: epoch1, index: 0, at: Self.time(0), payload: stream.units[0].payload))
        try subscription.push(chunk(.delta, stream, epoch: epoch1, index: 1, at: Self.time(1), payload: stream.units[1].payload))
        try subscription.push(chunk(.configuration, stream, epoch: epoch2, index: 0, at: Self.time(5)))
        try subscription.push(chunk(
            .keyframe, stream, epoch: epoch2, index: 0, at: Self.time(5),
            payload: stream.units[0].payload, visible: (160, 90)
        ))

        let recorder = try await EncodedScreenVideoRecorder.start(
            directory: directory,
            subscription: subscription,
            clock: clock,
            startupTimeoutNanoseconds: 5_000_000_000
        )
        await subscription.waitUntilIdle()
        clock.set(Self.time(6))
        let media = await recorder.stop()

        #expect(media.segments.count == 2)
        #expect(media.segments.last?.pixelSize == (try ScreenPixelSize(width: 160, height: 90)))
    }

    @Test("The same configuration re-sent with a new epoch keeps a single segment")
    func resyncWithSameConfigurationKeepsSegment() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let stream = try H264TestStream.encode(width: 160, height: 96, frames: 4)
        let subscription = FakeScreenSubscription()
        let clock = ManualClock(now: Self.base)
        let epoch1 = try ScreenStreamEpoch(rawValue: 1)
        let epoch2 = try ScreenStreamEpoch(rawValue: 2)

        try subscription.push(chunk(.configuration, stream, epoch: epoch1, index: 0, at: Self.time(0)))
        try subscription.push(chunk(.keyframe, stream, epoch: epoch1, index: 0, at: Self.time(0), payload: stream.units[0].payload))
        try subscription.push(chunk(.delta, stream, epoch: epoch1, index: 1, at: Self.time(1), payload: stream.units[1].payload))
        // Mailbox resync: same configuration bytes, next epoch, fresh keyframe, then deltas.
        try subscription.push(chunk(.configuration, stream, epoch: epoch2, index: 0, at: Self.time(2)))
        try subscription.push(chunk(.keyframe, stream, epoch: epoch2, index: 0, at: Self.time(2), payload: stream.units[0].payload))
        try subscription.push(chunk(.delta, stream, epoch: epoch2, index: 1, at: Self.time(3), payload: stream.units[1].payload))
        // A late delta of the old epoch must be dropped.
        try subscription.push(chunk(.delta, stream, epoch: epoch1, index: 2, at: Self.time(4), payload: stream.units[2].payload))

        let recorder = try await EncodedScreenVideoRecorder.start(
            directory: directory,
            subscription: subscription,
            clock: clock,
            startupTimeoutNanoseconds: 5_000_000_000
        )
        await subscription.waitUntilIdle()
        clock.set(Self.time(5))
        let media = await recorder.stop()

        #expect(media.segments.count == 1)
        #expect(media.segments.first?.file == "panel-0/0001.mp4")
        #expect(media.segments.first?.frames == 4)
        #expect(try readTimeline(directory).filter { $0.kind == .segment }.count == 1)
    }

    @Test("Stream ending without stop() finalizes the segment, detaches once and reports the loss")
    func unexpectedEndOfStream() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let stream = try H264TestStream.encode(width: 160, height: 96, frames: 4)
        let subscription = FakeScreenSubscription()
        let detaches = Counter()
        let clock = ManualClock(now: Self.base)
        let epoch = try ScreenStreamEpoch(rawValue: 1)

        try subscription.push(chunk(.configuration, stream, epoch: epoch, index: 0, at: Self.time(0)))
        for index in stream.units.indices {
            try subscription.push(chunk(
                stream.units[index].isKeyframe ? .keyframe : .delta,
                stream, epoch: epoch, index: index, at: Self.time(index), payload: stream.units[index].payload
            ))
        }
        subscription.finish()

        let recorder = try await EncodedScreenVideoRecorder.start(
            directory: directory,
            subscription: subscription,
            clock: clock,
            startupTimeoutNanoseconds: 5_000_000_000,
            onDetach: { detaches.increment() }
        )
        clock.set(Self.time(stream.units.count))

        let terminationClosure = try #require(recorder.unexpectedTermination)
        let error = try #require(await terminationClosure())
        #expect(error.code == .hostTransportUnavailable)
        #expect(detaches.value == 1)
        #expect(subscription.cancelCount >= 1)

        let media = await recorder.stop()
        #expect(detaches.value == 1)
        let segment = try #require(media.segments.first)
        #expect(segment.frames == UInt64(stream.units.count))
        let asset = AVURLAsset(url: directory.appendingPathComponent(segment.file))
        let tracks = try await asset.loadTracks(withMediaType: .video)
        #expect(tracks.count == 1)
    }

    @Test("A subscriber failure ends recording with that error")
    func subscriberFailureEndsRecording() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let stream = try H264TestStream.encode(width: 160, height: 96, frames: 2)
        let subscription = FakeScreenSubscription()
        let detaches = Counter()
        let epoch = try ScreenStreamEpoch(rawValue: 1)

        try subscription.push(chunk(.configuration, stream, epoch: epoch, index: 0, at: Self.time(0)))
        try subscription.push(chunk(.keyframe, stream, epoch: epoch, index: 0, at: Self.time(0), payload: stream.units[0].payload))
        try subscription.push(chunk(.delta, stream, epoch: epoch, index: 1, at: Self.time(1), payload: stream.units[1].payload))
        subscription.fail(.subscriberFailure(TrailError(code: .protocolMismatch, message: "Subscriber fell behind.")))

        let recorder = try await EncodedScreenVideoRecorder.start(
            directory: directory,
            subscription: subscription,
            clock: ManualClock(now: Self.time(2)),
            startupTimeoutNanoseconds: 5_000_000_000,
            onDetach: { detaches.increment() }
        )
        let error = try #require(await recorder.unexpectedTermination?())
        #expect(error.code == .protocolMismatch)
        #expect(detaches.value == 1)
        let media = await recorder.stop()
        #expect(media.segments.first?.frames == 2)
        #expect(detaches.value == 1)
    }

    @Test("A recording held when its Session ends goes on in the next one: one video, one clock, no black stretch")
    func continuesAcrossSessions() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let stream = try H264TestStream.encode(width: 160, height: 96, frames: 4)
        let clock = ManualClock(now: Self.base)
        let firstDetaches = Counter()

        let lost = FakeScreenSubscription()
        try push(stream, to: lost, epoch: 1, from: Self.base)
        let first = try await EncodedScreenVideoRecorder.start(
            directory: directory,
            subscription: lost,
            clock: clock,
            sound: true,
            continuable: true,
            onDetach: { firstDetaches.increment() }
        )
        await lost.waitUntilIdle()
        clock.set(Self.base + 1_000_000_000)
        let held = try #require(await first.suspend().value)
        #expect(held.endNanoseconds == 1_000_000_000)
        #expect(firstDetaches.value == 1)
        #expect(await first.unexpectedTermination?() == nil)
        #expect(!held.timeline.isClosed)

        // The next Session's stream starts its epochs over, 3 s later.
        let back = FakeScreenSubscription()
        try push(stream, to: back, epoch: 1, from: Self.base + 4_000_000_000)
        let second = try await EncodedScreenVideoRecorder.start(
            directory: directory,
            subscription: back,
            clock: clock,
            sound: true,
            continuable: true,
            continuing: held
        )
        #expect(second.startNanoseconds == 4_000_000_000)
        await back.waitUntilIdle()
        clock.set(Self.base + 5_000_000_000)
        let media = await second.stop()

        #expect(media.segments.map(\.file) == ["panel-0/0001.mp4", "panel-0/0002.mp4"])
        #expect(media.segments.map(\.startNanoseconds) == [0, 4_000_000_000])
        #expect(media.segments.map(\.frames) == [4, 4])
        #expect(media.durationNanoseconds == 5_000_000_000)
        guard case let .recorded(sound) = media.sound else {
            Issue.record("expected one sound track, got \(media.sound)")
            return
        }
        #expect(sound.durationNanoseconds + 60_000_000 >= 5_000_000_000)
        #expect(held.timeline.isClosed)
        #expect(try readTimeline(directory).filter { $0.kind == .segment }.map(\.file) == media.segments.map(\.file))

        // The export and the player hold the last picture over the stretch without any.
        let composition = try await VideoComposition.make(
            video: VideoSource(
                folder: directory,
                segments: media.segments.map {
                    .init(
                        file: $0.file,
                        panel: $0.panel,
                        startMilliseconds: Int($0.startNanoseconds / 1_000_000),
                        width: $0.pixelSize.width,
                        height: $0.pixelSize.height
                    )
                },
                timelineFile: ScreenVideoRequest.timelineFilename,
                durationMilliseconds: 5_000,
                foldModel: nil
            ),
            renderer: nil
        )
        let track = try #require(composition.asset.tracks(withMediaType: .video).first)
        #expect(track.segments.filter(\.isEmpty).isEmpty)
        #expect(abs(composition.duration.seconds - 5) < 0.1)
    }

    @Test("A continuable recording whose stream ends says why and is held open; stopping it then closes it")
    func streamEndHoldsContinuableRecording() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let stream = try H264TestStream.encode(width: 160, height: 96, frames: 3)
        let subscription = FakeScreenSubscription()
        try push(stream, to: subscription, epoch: 1, from: Self.base)
        subscription.finish()
        let recorder = try await EncodedScreenVideoRecorder.start(
            directory: directory,
            subscription: subscription,
            clock: ManualClock(now: Self.time(3)),
            continuable: true
        )

        #expect(await recorder.unexpectedTermination?()?.code == .hostTransportUnavailable)
        let held = try #require(await recorder.suspend().value)
        #expect(!held.timeline.isClosed)

        let media = await recorder.stop()
        #expect(media.segments.map(\.frames) == [3])
        #expect(media == (await held.finish()))
        #expect(held.timeline.isClosed)
    }

    @Test("A recording that cannot continue is stopped when its Session ends")
    func suspendStopsWhenNotContinuable() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let stream = try H264TestStream.encode(width: 160, height: 96, frames: 3)
        let subscription = FakeScreenSubscription()
        try push(stream, to: subscription, epoch: 1, from: Self.base)
        let recorder = try await EncodedScreenVideoRecorder.start(
            directory: directory,
            subscription: subscription,
            clock: ManualClock(now: Self.time(3))
        )
        await subscription.waitUntilIdle()

        #expect(await recorder.suspend().value == nil)
        #expect(await recorder.stop().segments.map(\.frames) == [3])
    }

    @Test("Startup times out when no keyframe arrives: error, cancel and detach")
    func startupTimeout() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let subscription = FakeScreenSubscription()
        let detaches = Counter()

        do {
            _ = try await EncodedScreenVideoRecorder.start(
                directory: directory,
                subscription: subscription,
                clock: ContinuousRuntimeClock(),
                startupTimeoutNanoseconds: 200_000_000,
                onDetach: { detaches.increment() }
            )
            Issue.record("start() should have thrown a timeout")
        } catch let error as TrailError {
            #expect(error.code == .timeout)
        }
        #expect(detaches.value == 1)
        #expect(subscription.cancelCount >= 1)
        // No Capture is left behind: the timeline is only created once a sync point exists.
        #expect(!FileManager.default.fileExists(
            atPath: directory.appendingPathComponent(ScreenVideoRequest.timelineFilename).path
        ))
    }

    // MARK: - Format description

    @Test("Clean aperture anchors the visible region top-left; equal size attaches none")
    func cleanAperture() throws {
        let stream = try H264TestStream.encode(width: 160, height: 96, frames: 1)

        let cropped = try EncodedVideoFormatDescription.make(
            codec: .h264,
            configurationData: stream.avcC,
            visibleSize: ScreenPixelSize(width: 144, height: 90)
        )
        #expect(cropped.codedSize == (try ScreenPixelSize(width: 160, height: 96)))
        #expect(cropped.visibleSize == (try ScreenPixelSize(width: 144, height: 90)))
        let aperture = try #require(
            CMFormatDescriptionGetExtension(
                cropped.formatDescription,
                extensionKey: kCMFormatDescriptionExtension_CleanAperture
            ) as? NSDictionary
        )
        func value(_ key: CFString) -> Double? { aperture[key as String] as? Double }
        #expect(value(kCMFormatDescriptionKey_CleanApertureWidth) == 144)
        #expect(value(kCMFormatDescriptionKey_CleanApertureHeight) == 90)
        #expect(value(kCMFormatDescriptionKey_CleanApertureHorizontalOffset) == (144.0 - 160.0) / 2)
        #expect(value(kCMFormatDescriptionKey_CleanApertureVerticalOffset) == (90.0 - 96.0) / 2)

        for visible in [try ScreenPixelSize(width: 160, height: 96), nil] {
            let full = try EncodedVideoFormatDescription.make(
                codec: .h264,
                configurationData: stream.avcC,
                visibleSize: visible
            )
            #expect(full.visibleSize == full.codedSize)
            #expect(CMFormatDescriptionGetExtension(
                full.formatDescription,
                extensionKey: kCMFormatDescriptionExtension_CleanAperture
            ) == nil)
        }

        // A visible size larger than the coded picture falls back to the coded size.
        let oversized = try EncodedVideoFormatDescription.make(
            codec: .h264,
            configurationData: stream.avcC,
            visibleSize: ScreenPixelSize(width: 400, height: 400)
        )
        #expect(oversized.visibleSize == oversized.codedSize)
    }

    @Test("Bounded NAL validation accepts well-formed AVCC and rejects truncated or empty units")
    func boundedNALUnits() {
        func check(_ bytes: [UInt8], header: Int = 4) -> Bool {
            EncodedVideoFormatDescription.containsOnlyBoundedNALUnits(Data(bytes), headerLength: header)
        }
        #expect(check([0, 0, 0, 2, 0x65, 0x88]))
        #expect(check([0, 0, 0, 2, 0x65, 0x88, 0, 0, 0, 1, 0x06]))
        #expect(check([0, 2, 0x65, 0x88], header: 2))
        #expect(!check([]))
        #expect(!check([0, 0, 0, 5, 0x65, 0x88]))
        #expect(!check([0, 0, 0, 0]))
        #expect(!check([0, 0, 0, 2, 0x65, 0x88, 0, 0, 0, 0]))
        #expect(!check([0, 0, 0, 1, 0x65, 0, 0]))
        #expect(!check([0, 0, 0, 2, 0x65, 0x88], header: 3))
    }

    // MARK: - Helpers

    private static let base: UInt64 = 1_000_000_000

    /// Monotonic capture time of frame `index`, ~30 fps apart.
    private static func time(_ index: Int) -> UInt64 {
        base + UInt64(index) * 33_000_000
    }

    private func chunk(
        _ kind: ScreenStreamChunkKind,
        _ stream: H264TestStream.Encoded,
        epoch: ScreenStreamEpoch,
        index: Int,
        at nanoseconds: UInt64,
        payload: Data? = nil,
        visible: (Int, Int)? = nil
    ) throws -> ScreenStreamEvent {
        let width = visible?.0 ?? stream.width
        let height = visible?.1 ?? stream.height
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: Double(width), height: Double(height)),
            pixelSize: ScreenPixelSize(width: width, height: height),
            scale: 1
        )
        return try .chunk(EncodedScreenChunk(
            kind: kind,
            codec: .h264,
            format: .avcc,
            epoch: epoch,
            sequence: Self.nextSequence(),
            capturedAtMonotonicNanoseconds: nanoseconds,
            geometry: geometry,
            payload: kind == .configuration ? stream.avcC : (payload ?? stream.units[index].payload)
        ))
    }

    /// A whole stream, its configuration first, at 30 fps from `start`.
    private func push(
        _ stream: H264TestStream.Encoded,
        to subscription: FakeScreenSubscription,
        epoch: UInt64,
        from start: UInt64
    ) throws {
        let epoch = try ScreenStreamEpoch(rawValue: epoch)
        try subscription.push(chunk(.configuration, stream, epoch: epoch, index: 0, at: start))
        for index in stream.units.indices {
            try subscription.push(chunk(
                stream.units[index].isKeyframe ? .keyframe : .delta,
                stream, epoch: epoch, index: index, at: start + UInt64(index) * 33_000_000
            ))
        }
    }

    private static let sequenceCounter = Mutex<UInt64>(0)

    private static func nextSequence() -> UInt64 {
        sequenceCounter.withLock { value in
            value += 1
            return value
        }
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("EncodedScreenVideoRecorderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func readTimeline(_ directory: URL) throws -> [ScreenVideoEvent] {
        let data = try Data(contentsOf: directory.appendingPathComponent(ScreenVideoRequest.timelineFilename))
        let decoder = JSONDecoder()
        return try data.split(separator: 0x0A).map { try decoder.decode(ScreenVideoEvent.self, from: Data($0)) }
    }

    /// Compressed sample count of a track; synchronous because `copyNextSampleBuffer` is
    /// unavailable from async contexts.
    private static func countSamples(asset: AVURLAsset, track: AVAssetTrack) -> Int {
        guard let reader = try? AVAssetReader(asset: asset) else { return -1 }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(output) else { return -1 }
        reader.add(output)
        guard reader.startReading() else { return -1 }
        var count = 0
        while let buffer = output.copyNextSampleBuffer() { count += CMSampleBufferGetNumSamples(buffer) }
        return count
    }
}

// MARK: - Test doubles

private final class Counter: Sendable {
    private let storage = Mutex(0)
    var value: Int { storage.withLock { $0 } }
    func increment() { storage.withLock { $0 += 1 } }
}

/// Settable clock: `now()` only moves when the test says so; sleeps poll it.
private final class ManualClock: RuntimeClock, Sendable {
    private let current: Mutex<UInt64>

    init(now: UInt64) { current = Mutex(now) }

    func now() -> UInt64 { current.withLock { $0 } }
    func set(_ value: UInt64) { current.withLock { $0 = value } }

    func sleep(untilMonotonicNanoseconds deadline: UInt64) async throws {
        while now() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// Queue-backed subscription: pushed events are delivered in order, then it stays open, finishes
/// normally (`finish()`) or throws (`fail(_:)`), once the queue drains. `cancel()` ends it.
private final class FakeScreenSubscription: PlatformScreenStreamSubscription, Sendable {
    private enum Item {
        case event(ScreenStreamEvent)
        case end
        case fail(ScreenStreamTerminal)
    }

    private struct State {
        var queue: [Item] = []
        var waiter: CheckedContinuation<Item, Never>?
        var cancelled = false
        var cancelCount = 0
    }

    private let state = Mutex(State())

    var codec: ScreenStreamCodec { .h264 }
    var cancelCount: Int { state.withLock { $0.cancelCount } }

    func push(_ event: ScreenStreamEvent) { enqueue(.event(event)) }
    func finish() { enqueue(.end) }
    func fail(_ terminal: ScreenStreamTerminal) { enqueue(.fail(terminal)) }

    private func enqueue(_ item: Item) {
        let waiter = state.withLock { state -> CheckedContinuation<Item, Never>? in
            if let waiter = state.waiter {
                state.waiter = nil
                return waiter
            }
            state.queue.append(item)
            return nil
        }
        waiter?.resume(returning: item)
    }

    func next() async throws(ScreenStreamTerminal) -> ScreenStreamEvent? {
        let item: Item = await withCheckedContinuation { continuation in
            let immediate = state.withLock { state -> Item? in
                if state.cancelled { return .end }
                if !state.queue.isEmpty { return state.queue.removeFirst() }
                state.waiter = continuation
                return nil
            }
            if let immediate { continuation.resume(returning: immediate) }
        }
        switch item {
        case let .event(event): return event
        case .end: return nil
        case let .fail(terminal): throw terminal
        }
    }

    func requestKeyframe() {}

    func cancel() {
        let waiter = state.withLock { state -> CheckedContinuation<Item, Never>? in
            state.cancelCount += 1
            state.cancelled = true
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume(returning: .end)
    }

    /// Every pushed event was consumed and the consumer is parked on the next one, so the
    /// recorder finished handling all of them.
    func waitUntilIdle() async {
        for _ in 0 ..< 2_000 {
            let idle = state.withLock { $0.queue.isEmpty && $0.waiter != nil }
            if idle { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("The recorder did not drain the subscription in time")
    }
}

/// Real H.264 access units (AVCC, 4-byte lengths) plus the matching `avcC` record, produced by a
/// VideoToolbox compression session: no B-frames, first frame an IDR keyframe, the rest deltas.
private enum H264TestStream {
    struct Unit: Sendable {
        let payload: Data
        let isKeyframe: Bool
    }

    struct Encoded: Sendable {
        let avcC: Data
        let units: [Unit]
        let width: Int
        let height: Int
    }

    private final class Collector: Sendable {
        private let storage = Mutex<(units: [Unit], avcC: Data?)>(([], nil))

        func add(_ unit: Unit, avcC: Data?) {
            storage.withLock { state in
                state.units.append(unit)
                if state.avcC == nil { state.avcC = avcC }
            }
        }

        var result: (units: [Unit], avcC: Data?) { storage.withLock { $0 } }
    }

    enum EncodeError: Error {
        case failed(String, OSStatus)
        case produced(Int)
    }

    static func encode(width: Int, height: Int, frames: Int) throws -> Encoded {
        var created: VTCompressionSession?
        var status = VTCompressionSessionCreate(
            allocator: nil,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &created
        )
        guard status == noErr, let session = created else { throw EncodeError.failed("create", status) }
        defer { VTCompressionSessionInvalidate(session) }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_ProfileLevel,
            value: kVTProfileLevel_H264_Baseline_AutoLevel
        )
        status = VTCompressionSessionPrepareToEncodeFrames(session)
        guard status == noErr else { throw EncodeError.failed("prepare", status) }

        let collector = Collector()
        for index in 0 ..< frames {
            var pixelBuffer: CVPixelBuffer?
            status = CVPixelBufferCreate(
                kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pixelBuffer
            )
            guard status == kCVReturnSuccess, let pixelBuffer else { throw EncodeError.failed("buffer", status) }
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let base = CVPixelBufferGetBaseAddress(pixelBuffer)?.assumingMemoryBound(to: UInt8.self) {
                let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
                for y in 0 ..< height {
                    for x in 0 ..< width * 4 {
                        base[y * stride + x] = UInt8(truncatingIfNeeded: x &+ y &* 3 &+ index &* 17)
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

            let properties: CFDictionary? = index == 0
                ? [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary
                : nil
            status = VTCompressionSessionEncodeFrame(
                session,
                imageBuffer: pixelBuffer,
                presentationTimeStamp: CMTime(value: CMTimeValue(index), timescale: 30),
                duration: CMTime(value: 1, timescale: 30),
                frameProperties: properties,
                infoFlagsOut: nil
            ) { status, _, sampleBuffer in
                guard status == noErr, let sampleBuffer, let block = CMSampleBufferGetDataBuffer(sampleBuffer) else {
                    return
                }
                var payload = Data(count: CMBlockBufferGetDataLength(block))
                let copied = payload.withUnsafeMutableBytes { bytes in
                    CMBlockBufferCopyDataBytes(
                        block, atOffset: 0, dataLength: bytes.count, destination: bytes.baseAddress!
                    )
                }
                guard copied == kCMBlockBufferNoErr else { return }
                let attachments = CMSampleBufferGetSampleAttachmentsArray(
                    sampleBuffer, createIfNecessary: false
                ) as? [[CFString: Any]]
                let notSync = (attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
                let isKeyframe = !notSync
                let avcC = isKeyframe
                    ? CMSampleBufferGetFormatDescription(sampleBuffer).flatMap(Self.avcCRecord)
                    : nil
                collector.add(Unit(payload: payload, isKeyframe: isKeyframe), avcC: avcC)
            }
            guard status == noErr else { throw EncodeError.failed("encode", status) }
        }
        status = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        guard status == noErr else { throw EncodeError.failed("complete", status) }

        let result = collector.result
        guard result.units.count == frames, let avcC = result.avcC, result.units.first?.isKeyframe == true else {
            throw EncodeError.produced(result.units.count)
        }
        return Encoded(avcC: avcC, units: result.units, width: width, height: height)
    }

    /// Builds an AVCDecoderConfigurationRecord (4-byte NAL lengths) from the SPS and PPS in a
    /// format description.
    private static func avcCRecord(_ description: CMFormatDescription) -> Data? {
        func parameterSet(_ index: Int) -> Data? {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                description,
                parameterSetIndex: index,
                parameterSetPointerOut: &pointer,
                parameterSetSizeOut: &size,
                parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: nil
            )
            guard status == noErr, let pointer else { return nil }
            return Data(bytes: pointer, count: size)
        }
        guard let sps = parameterSet(0), sps.count >= 4, let pps = parameterSet(1) else { return nil }
        var record = Data([1, sps[sps.startIndex + 1], sps[sps.startIndex + 2], sps[sps.startIndex + 3], 0xFF, 0xE1])
        record.append(contentsOf: [UInt8(sps.count >> 8), UInt8(sps.count & 0xFF)])
        record.append(sps)
        record.append(1)
        record.append(contentsOf: [UInt8(pps.count >> 8), UInt8(pps.count & 0xFF)])
        record.append(pps)
        return record
    }
}
