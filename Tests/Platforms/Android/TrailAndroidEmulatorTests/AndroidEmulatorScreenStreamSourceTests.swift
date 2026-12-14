#if canImport(VideoToolbox)
    import CoreMedia
    import CoreVideo
    import Foundation
    import Synchronization
    import Testing
    import TrailAndroidEmulatorControl
    import TrailH264Encoding
    import TrailRuntime

    @testable import TrailAndroidEmulator
    @testable import TrailAndroidShared

    @Suite("Android Emulator frame rotation")
    struct AndroidEmulatorFrameRotationTests {
        @Test("Quarter turns bring the host frame upright in the interface's orientation")
        func uprightTurns() {
            // Held upright, interface upright: nothing to do.
            #expect(AndroidEmulatorFrameRotation.uprightTurns(frame: .portrait, surfaceRotation: 0) == 0)
            // Held upright, an app forced ROTATION_90: the portrait frame lies on its side.
            #expect(AndroidEmulatorFrameRotation.uprightTurns(frame: .portrait, surfaceRotation: 1) == 3)
            #expect(AndroidEmulatorFrameRotation.uprightTurns(frame: .portrait, surfaceRotation: 3) == 1)
            // Turned and the interface followed: the Emulator's frame is already upright.
            #expect(AndroidEmulatorFrameRotation.uprightTurns(frame: .reverseLandscape, surfaceRotation: 3) == 0)
            #expect(AndroidEmulatorFrameRotation.uprightTurns(frame: .landscape, surfaceRotation: 1) == 0)
            #expect(AndroidEmulatorFrameRotation.uprightTurns(frame: .reversePortrait, surfaceRotation: 2) == 0)
            // Turned with the interface locked upright.
            #expect(AndroidEmulatorFrameRotation.uprightTurns(frame: .reverseLandscape, surfaceRotation: 0) == 3)
        }

        @Test("The display rotation is read from the default display's DisplayInfo")
        func parsesRotation() {
            let dump = """
              mBaseDisplayInfo=DisplayInfo{"Built-in Screen", displayId 0, real 1080 x 2400, rotation 0, density 420}
              mOverrideDisplayInfo=DisplayInfo{"Built-in Screen", displayId 0, real 2400 x 1080, rotation 1, density 420}
              mOverrideDisplayInfo=DisplayInfo{"Virtual", displayId 3, real 1600 x 720, rotation 0, density 320}
            """
            #expect(AndroidDisplayGeometryReader.surfaceRotation(fromDumpsysDisplay: dump) == 1)
            #expect(AndroidDisplayGeometryReader.surfaceRotation(fromDumpsysDisplay: "no display") == nil)
        }

        @Test("The rotation signal follows only configuration_changed in the events buffer")
        func signalCommand() {
            let command = AndroidLogcatDisplayRotationSignal.command(adbPath: "/adb", serial: "emulator-5570")
            #expect(command.arguments == [
                "-s", "emulator-5570", "logcat", "-b", "events", "-v", "brief", "-T", "1",
                "configuration_changed:I", "*:S",
            ])
        }
    }

    @Suite("Android Emulator frame conversion")
    struct AndroidEmulatorFrameConverterTests {
        @Test("A quarter turn clockwise moves the top-left pixel to the top-right")
        func rotatesClockwise() throws {
            // 2×1 RGB: red, blue.
            let pixels: [UInt8] = [255, 0, 0, 0, 0, 255]
            let converter = AndroidEmulatorFrameConverter()
            let buffer = try pixels.withUnsafeBytes {
                try converter.upright(pixels: $0.baseAddress!, format: .rgb888, width: 2, height: 1, clockwiseTurns: 1)
            }
            #expect(CVPixelBufferGetWidth(buffer) == 1)
            #expect(CVPixelBufferGetHeight(buffer) == 2)
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
            let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
            // BGRA: top is red (the frame's left), bottom is blue.
            #expect(Array(UnsafeBufferPointer(start: base, count: 4)) == [0, 0, 255, 255])
            #expect(Array(UnsafeBufferPointer(start: base + rowBytes, count: 4)) == [255, 0, 0, 255])
        }

        @Test("The visual sample is the bounded luma of the upright frame")
        func luma() throws {
            let width = 64, height = 64
            let pixels = [UInt8](repeating: 200, count: width * height * 3)
            let converter = AndroidEmulatorFrameConverter()
            let buffer = try pixels.withUnsafeBytes {
                try converter.upright(pixels: $0.baseAddress!, format: .rgb888, width: width, height: height, clockwiseTurns: 0)
            }
            let luma = try AndroidEmulatorFrameConverter.luma(of: buffer)
            #expect(luma.count == VisualObservationLimits.sampleByteCount)
            let weighted: Int = (54 * 200 + 183 * 200 + 19 * 200) >> 8
            #expect(Set(luma) == [UInt8(weighted)])
        }
    }

    @Suite("Android Emulator screen stream source")
    struct AndroidEmulatorScreenStreamSourceTests {
        @Test("Opens with configuration and IDR in the declared geometry, then deltas; MMAP cleaned on stop")
        func firstFrameThenDeltas() async throws {
            let harness = try Harness()
            try harness.start()
            harness.frames.send(width: 720, height: 1600)
            try await harness.events.wait(count: 2)
            harness.frames.send(width: 720, height: 1600)
            let events = try await harness.events.wait(count: 3)
            #expect(events.packetKinds == [.configuration, .keyframe, .delta])
            let geometry = try #require(events.packets.first?.geometry)
            #expect(geometry.pixelSize == (try ScreenPixelSize(width: 720, height: 1600)))
            #expect(geometry.viewportInScreenPoints == harness.declared.viewportInScreenPoints)
            #expect(Set(events.packets.map(\.geometry)).count == 1)
            #expect(harness.frames.lastHandle?.hasPrefix("file://") == true)
            #expect(FileManager.default.fileExists(atPath: harness.mappingURL.path))
            let report = await harness.source.stop()
            #expect(report.resourceAbsenceProven)
            #expect(!FileManager.default.fileExists(atPath: harness.mappingURL.path))
        }

        @Test("Producer statistics come with the first keyframe, then no more often than 30 frames and 500 ms")
        func statisticsCadence() async throws {
            let harness = try Harness()
            try harness.start()
            harness.frames.send(width: 720, height: 1600)
            try await harness.events.wait(count: 2)
            // The statistics leave right after the keyframe packet, as their own event.
            let first = try #require(try await harness.events.waitForStatistics(count: 1).first)
            #expect(first.capturedFrameCount == 1)
            #expect(first.encodedFrameCount == 1)
            #expect(first.keyframeCount == 1)
            #expect(first.encodedByteCount > 0)
            #expect(first.captureToEncodeStartNanoseconds.sampleCount == 1)
            #expect(first.activeSourceCount == 1)
            #expect(first.activeEncoderCount == 1)
            for _ in 0 ..< 5 { harness.frames.send(width: 720, height: 1600) }
            try await harness.events.wait(count: 7)
            #expect(harness.events.statistics.count == 1)
            _ = await harness.source.stop()
        }

        @Test("A keyframe request on a still screen re-encodes the last frame as an IDR")
        func keyframeOnStillScreen() async throws {
            let harness = try Harness()
            try harness.start()
            harness.frames.send(width: 720, height: 1600)
            try await harness.events.wait(count: 2)
            harness.source.requestKeyframe()
            let events = try await harness.events.wait(count: 3)
            #expect(events.packetKinds.last == .keyframe)
            #expect(harness.compression.forcedFrames >= 2)
            _ = await harness.source.stop()
        }

        @Test("An interface turn re-renders the last frame upright as a new epoch")
        func rotationRerendersLastFrame() async throws {
            let harness = try Harness()
            try harness.start()
            harness.frames.send(width: 720, height: 1600)
            try await harness.events.wait(count: 2)
            harness.rotation.set(1)
            harness.signal.fire()
            let events = try await harness.events.wait(count: 4)
            let turned = try #require(events.packets.last?.geometry)
            #expect(events.packetKinds == [.configuration, .keyframe, .configuration, .keyframe])
            #expect(turned.pixelSize == (try ScreenPixelSize(width: 1600, height: 720)))
            #expect(turned.orientation == .landscape)
            #expect(harness.compression.sessionSizes.last.map { [$0.0, $0.1] } == [1600, 720])
            _ = await harness.source.stop()
        }

        @Test("A visual sample comes from the last frame, in the packets' geometry")
        func visualSample() async throws {
            let harness = try Harness()
            try harness.start()
            harness.source.requestVisualSample()
            harness.frames.send(width: 720, height: 1600)
            let events = try await harness.events.wait(count: 3)
            let visual = try #require(events.visuals.first)
            #expect(visual.luma.count == VisualObservationLimits.sampleByteCount)
            #expect(visual.geometry == events.packets.first?.geometry)
            _ = await harness.source.stop()
        }

        @Test("A turn right after a fold takes the live panel, not the geometry before the fold")
        func turnRightAfterFoldTakesLivePanel() async throws {
            // Opened on the cover; the guest then unfolds to the inner panel and turns at once, so
            // the live reading is the inner panel not yet turned while the video arrives sideways.
            let inner = try ScreenGeometry(
                viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 841, height: 701),
                pixelSize: ScreenPixelSize(width: 2208, height: 1840),
                scale: 2.625
            )
            let harness = try Harness(liveGeometry: inner)
            try harness.start()
            harness.frames.send(width: 1840, height: 2208)
            let events = try await harness.events.wait(count: 2)
            let turned = try #require(events.packets.last?.geometry)
            #expect(turned.pixelSize == (try ScreenPixelSize(width: 1840, height: 2208)))
            #expect(turned.viewportInScreenPoints == (try ScreenRect(x: 0, y: 0, width: 701, height: 841)))
            _ = await harness.source.stop()
        }

        @Test("Video of another shape than the declared panel derives its viewport instead of ending the stream")
        func otherShapeDerivesViewport() async throws {
            // Declared on the cover (portrait 9:20); the video is the inner panel (portrait 5:6).
            let harness = try Harness()
            try harness.start()
            harness.frames.send(width: 1840, height: 2208)
            let events = try await harness.events.wait(count: 2)
            let geometry = try #require(events.packets.first?.geometry)
            #expect(geometry.pixelSize == (try ScreenPixelSize(width: 1840, height: 2208)))
            #expect(geometry.viewportInScreenPoints.width == harness.declared.viewportInScreenPoints.width)
            let scale = 1840 / harness.declared.viewportInScreenPoints.width
            #expect(abs(geometry.viewportInScreenPoints.height - 2208 / scale) < 0.01)
            _ = await harness.source.stop()
        }

        @Test("The last frame of the panel the guest left, redrawn for a turn, keeps the stream without a display")
        func leftPanelFrameKeepsStream() async throws {
            // Folded to the cover and turned at once: the live geometry is the cover with its
            // display while the redrawn last frame is still the inner panel.
            let cover = try ScreenGeometry(
                viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 1080 / 2.4375, height: 2424 / 2.4375),
                pixelSize: ScreenPixelSize(width: 1080, height: 2424),
                scale: 2.4375,
                display: ScreenDisplay(
                    identifier: 0,
                    panelCount: 2,
                    posture: .folded,
                    nativePixelSize: ScreenPixelSize(width: 1080, height: 2424),
                    contentRotation: 0
                )
            )
            let harness = try Harness(liveGeometry: cover)
            try harness.start()
            harness.frames.send(width: 1543, height: 1600)
            let events = try await harness.events.wait(count: 2)
            let geometry = try #require(events.packets.last?.geometry)
            #expect(geometry.pixelSize == (try ScreenPixelSize(width: 1543, height: 1600)))
            #expect(geometry.display == nil)
            harness.frames.send(width: 712, height: 1600)
            let next = try await harness.events.wait(count: 4)
            #expect(next.packets.last?.geometry.display == cover.display)
            _ = await harness.source.stop()
        }

        @Test("The Emulator ending the stream is the source's terminal")
        func streamEndIsTerminal() async throws {
            let harness = try Harness()
            try harness.start()
            harness.frames.send(width: 720, height: 1600)
            try await harness.events.wait(count: 2)
            harness.frames.finish()
            let terminal = try await harness.events.terminal()
            #expect(terminal.code == .hostTransportUnavailable)
            let report = await harness.source.stop()
            #expect(report.resourceAbsenceProven)
        }
    }

    // MARK: - Harness

    private final class Harness: Sendable {
        let frames = FakeFrames()
        let rotation = FakeRotation()
        let signal = FakeRotationSignal()
        let compression = FakeCompression()
        let events = RecordedEvents()
        let mappingURL: URL
        let declared: ScreenGeometry
        let source: AndroidEmulatorScreenStreamSource

        init(liveGeometry: ScreenGeometry? = nil) throws {
            mappingURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("trail-emulator-stream-tests-\(UUID().uuidString)", isDirectory: true)
                .appendingPathComponent("frames.mmap")
            declared = try ScreenGeometry(
                viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 411.4, height: 914.3),
                pixelSize: ScreenPixelSize(width: 1080, height: 2400),
                scale: 2.625
            )
            let frames = frames
            let rotation = rotation
            source = AndroidEmulatorScreenStreamSource(
                serial: "emulator-5570",
                connection: { frames },
                mappingURL: mappingURL,
                rotationSignal: signal,
                readRotation: { rotation.value },
                liveGeometry: liveGeometry.map { live in { @Sendable in live } },
                compressionFactory: compression,
                // The production retries span 1.5 s on the clock; the fakes answer at once.
                configuration: {
                    var configuration = AndroidEmulatorScreenStreamSource.Configuration()
                    configuration.liveGeometryRetryDelays = [.zero, .milliseconds(1), .milliseconds(1)]
                    return configuration
                }()
            )
        }

        func start() throws {
            let events = events
            try source.start(
                declaredGeometry: declared,
                onEvent: { events.record($0) },
                onTerminal: { events.recordTerminal($0) }
            )
        }
    }

    private final class FakeFrames: AndroidEmulatorScreenCapturing, @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: AsyncThrowingStream<AndroidEmulatorScreenFrame, any Error>.Continuation?
        private var pending: [AndroidEmulatorScreenFrame] = []
        private var finished = false
        private var sequence: UInt32 = 0
        private(set) var lastHandle: String?

        func screenshot(
            format _: AndroidEmulatorScreenPixelFormat, maximumWidth _: Int, maximumHeight _: Int, display _: Int
        ) async throws -> AndroidEmulatorScreenFrame {
            throw TrailError(code: .capabilityUnavailable, message: "fake")
        }

        func screenFrames(
            format _: AndroidEmulatorScreenPixelFormat,
            maximumWidth _: Int,
            maximumHeight _: Int,
            display _: Int,
            sharedMemoryHandle: String?,
            bufferingPolicy: AsyncThrowingStream<AndroidEmulatorScreenFrame, any Error>.Continuation.BufferingPolicy
        ) -> AsyncThrowingStream<AndroidEmulatorScreenFrame, any Error> {
            let (stream, continuation) = AsyncThrowingStream<AndroidEmulatorScreenFrame, any Error>
                .makeStream(bufferingPolicy: .unbounded)
            lock.withLock {
                lastHandle = sharedMemoryHandle
                self.continuation = continuation
                for frame in pending { continuation.yield(frame) }
                pending = []
                if finished { continuation.finish() }
            }
            _ = bufferingPolicy
            return stream
        }

        /// A frame carried in the message (the source handles both transports).
        func send(width: Int, height: Int, rotation: AndroidEmulatorScreenRotation = .portrait) {
            lock.withLock {
                sequence += 1
                let frame = AndroidEmulatorScreenFrame(
                    format: .rgb888, width: width, height: height,
                    pixels: Data(repeating: UInt8(truncatingIfNeeded: sequence * 40), count: width * height * 3),
                    sequence: sequence, producedAtMicroseconds: 0, rotation: rotation, receivedAt: Date()
                )
                if let continuation { continuation.yield(frame) } else { pending.append(frame) }
            }
        }

        func finish() {
            lock.withLock {
                finished = true
                continuation?.finish()
            }
        }
    }

    private final class FakeRotation: Sendable {
        private let state = Mutex(0)
        var value: Int { state.withLock { $0 } }
        func set(_ rotation: Int) { state.withLock { $0 = rotation } }
    }

    private final class FakeRotationSignal: AndroidDisplayRotationSignaling, Sendable {
        private let continuation = Mutex<AsyncThrowingStream<AndroidLogSourceEvent, any Error>.Continuation?>(nil)
        private let fired = Mutex(0)

        func changes() async throws -> AndroidLogLineSource {
            let (stream, continuation) = AsyncThrowingStream<AndroidLogSourceEvent, any Error>.makeStream()
            let replay = fired.withLock { $0 }
            self.continuation.withLock { $0 = continuation }
            for _ in 0 ..< replay { continuation.yield(.line("configuration_changed")) }
            return AndroidLogLineSource(events: stream) { continuation.finish() }
        }

        func fire() {
            let continuation = continuation.withLock { $0 }
            if let continuation {
                continuation.yield(.line("I/configuration_changed(  725): 536872064"))
            } else {
                fired.withLock { $0 += 1 }
            }
        }
    }

    /// Encodes nothing: every frame "compresses" to a marker payload; the first IDR of a session
    /// carries a configuration, like VideoToolbox.
    private final class FakeCompression: H264CompressionSessionFactory, Sendable {
        private let state = Mutex<(sizes: [(Int, Int)], forced: Int)>(([], 0))
        var sessionSizes: [(Int, Int)] { state.withLock { $0.sizes } }
        var forcedFrames: Int { state.withLock { $0.forced } }

        func makeSession(
            width: Int,
            height: Int,
            configuration _: H264EncoderConfiguration,
            mediaQueue: DispatchQueue,
            metricsRecorder _: ScreenStreamProducerMetricsRecorder,
            clock _: any RuntimeClock
        ) throws -> any H264CompressionSession {
            state.withLock { $0.sizes.append((width, height)) }
            return Session(mediaQueue: mediaQueue, onForced: { [weak self] in self?.recordForced() })
        }

        private func recordForced() { state.withLock { $0.forced += 1 } }

        private final class Session: H264CompressionSession, Sendable {
            private let mediaQueue: DispatchQueue
            private let onForced: @Sendable () -> Void
            private let configured = Mutex(false)

            init(mediaQueue: DispatchQueue, onForced: @escaping @Sendable () -> Void) {
                self.mediaQueue = mediaQueue
                self.onForced = onForced
            }

            func encode(
                pixelBuffer _: CVPixelBuffer,
                presentationTime _: CMTime,
                epochRawValue _: UInt64,
                forceKeyframe: Bool,
                completion: @escaping @Sendable (Result<H264CompressionOutcome, TrailError>) -> Void
            ) {
                if forceKeyframe { onForced() }
                let first = configured.withLock { configured -> Bool in
                    defer { configured = true }
                    return !configured
                }
                let keyframe = forceKeyframe || first
                mediaQueue.async {
                    completion(.success(.encoded(H264CompressionOutput(
                        isKeyframe: keyframe,
                        decoderConfiguration: first ? Data([0x01, 0x64]) : nil,
                        payload: Data([keyframe ? 0x65 : 0x41])
                    ))))
                }
            }

            func invalidate() {}
        }
    }

    private final class RecordedEvents: Sendable {
        struct Snapshot {
            let events: [AndroidScreenStreamSourceEvent]
            var packets: [AndroidScreenStreamPacket] {
                events.compactMap { if case let .packet(packet) = $0 { packet } else { nil } }
            }

            var packetKinds: [ScreenStreamChunkKind] { packets.map(\.kind) }
            var visuals: [AndroidScreenStreamVisualFrame] {
                events.compactMap { if case let .visual(frame) = $0 { frame } else { nil } }
            }
        }

        private let state = Mutex<(events: [AndroidScreenStreamSourceEvent], terminal: TrailError?)>(([], nil))
        private let producerStatistics = Mutex<[ScreenStreamProducerStatistics]>([])
        var statistics: [ScreenStreamProducerStatistics] { producerStatistics.withLock { $0 } }

        /// Statistics are kept apart so the packet and visual counts the tests wait on stay exact.
        func record(_ event: AndroidScreenStreamSourceEvent) {
            if case let .statistics(value) = event {
                producerStatistics.withLock { $0.append(value) }
                return
            }
            state.withLock { $0.events.append(event) }
        }
        func recordTerminal(_ error: TrailError) { state.withLock { $0.terminal = error } }

        @discardableResult
        func waitForStatistics(count: Int, timeout: Duration = .seconds(5)) async throws -> [ScreenStreamProducerStatistics] {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                let statistics = statistics
                if statistics.count >= count { return statistics }
                try await Task.sleep(for: .milliseconds(10))
            }
            Issue.record("timed out waiting for \(count) statistics; got \(statistics.count)")
            return statistics
        }

        @discardableResult
        func wait(count: Int, timeout: Duration = .seconds(5)) async throws -> Snapshot {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                let events = state.withLock { $0.events }
                if events.count >= count { return Snapshot(events: events) }
                try await Task.sleep(for: .milliseconds(10))
            }
            Issue.record("timed out waiting for \(count) events; got \(state.withLock { $0.events.count })")
            return Snapshot(events: state.withLock { $0.events })
        }

        func terminal(timeout: Duration = .seconds(5)) async throws -> TrailError {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                if let terminal = state.withLock({ $0.terminal }) { return terminal }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw TrailError(code: .timeout, message: "no terminal")
        }
    }
#endif

#if canImport(VideoToolbox)
    /// The real pipeline on a running Trail-started Emulator: gRPC MMAP frames, VideoToolbox, the
    /// logcat rotation signal. WRITES the interface rotation (restored after):
    /// `TRAIL_LIVE_ANDROID_EMULATOR_SERIAL=<serial> swift test --filter AndroidEmulatorStreamLive` (unlocked device; it opens Settings).
    private let liveStreamSerial = ProcessInfo.processInfo.environment["TRAIL_LIVE_ANDROID_EMULATOR_SERIAL"]

    @Suite("Android Emulator stream live (writes interface rotation)", .enabled(if: liveStreamSerial != nil), .serialized)
    struct AndroidEmulatorStreamLiveTests {
        @Test("Real frames encode; an interface turn arrives as a landscape epoch; teardown removes the mapping")
        func streamAndTurn() async throws {
            let serial = try #require(liveStreamSerial)
            let adb = ProcessInfo.processInfo.environment["ANDROID_HOME"].map { "\($0)/platform-tools/adb" }
                ?? "\(NSHomeDirectory())/Library/Android/sdk/platform-tools/adb"
            let executor = AndroidSubprocessCommandExecutor()
            let reader = AndroidDisplayGeometryReader(
                adbPath: adb, serial: serial, commandExecutor: executor, timeoutNanoseconds: 10_000_000_000
            )
            func shell(_ arguments: String...) async throws {
                _ = try await executor.run(
                    AndroidCommand(executable: adb, arguments: ["-s", serial, "shell"] + arguments),
                    timeoutNanoseconds: 10_000_000_000
                )
            }
            try await shell("settings", "put", "system", "accelerometer_rotation", "0")
            try await shell("settings", "put", "system", "user_rotation", "0")
            // The Pixel launcher stays portrait whatever the rotation, so turn an app that follows it.
            try await shell("am", "start", "-W", "-a", "android.settings.SETTINGS")
            try await Task.sleep(for: .seconds(1))
            let declared = try await reader.read()
            let owner = AndroidEmulatorSessionEmulatorConnection(serial: serial)
            let mappingURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("trail-emulator-stream-live-\(UUID().uuidString)", isDirectory: true)
                .appendingPathComponent("frames.mmap")
            let source = AndroidEmulatorScreenStreamSource(
                serial: serial,
                connection: { try owner.connection() },
                mappingURL: mappingURL,
                rotationSignal: AndroidLogcatDisplayRotationSignal(adbPath: adb, serial: serial),
                readRotation: { try await reader.readSurfaceRotation() }
            )
            let events = LiveEvents()
            let clock = ContinuousClock()
            let opened = clock.now
            try source.start(declaredGeometry: declared, onEvent: { events.record($0) }, onTerminal: { events.fail($0) })
            source.requestKeyframe()
            let first = try await events.waitForPacket(.keyframe, after: 0)
            let openMs = (clock.now - opened).components.attoseconds / 1_000_000_000_000_000
                + (clock.now - opened).components.seconds * 1_000
            let portrait = try #require(first.geometry.pixelSize)
            #expect(portrait.width < portrait.height)

            let turnedAt = events.count
            try await shell("settings", "put", "system", "user_rotation", "1")
            let turned = try await events.waitForPacket(.keyframe, after: turnedAt) {
                ($0.geometry.pixelSize?.width ?? 0) > ($0.geometry.pixelSize?.height ?? 0)
            }
            if let directory = ProcessInfo.processInfo.environment["TRAIL_LIVE_STREAM_DUMP_DIR"] {
                // Eyes-on check of the turn's direction: the interface must read upright (after
                // the guest's rotation animation, which turns a snapshot of the old content).
                try await Task.sleep(for: .seconds(2))
                let frame = try await owner.connection().screenshot(
                    format: .rgb888, maximumWidth: 1_600, maximumHeight: 1_600, display: 0
                )
                let surface = try await reader.readSurfaceRotation()
                let turns = AndroidEmulatorFrameRotation.uprightTurns(frame: frame.rotation, surfaceRotation: surface)
                print("emulator-stream-live dump frame=\(frame.width)x\(frame.height) physical=\(frame.rotation) surface=\(surface) turns=\(turns)")
                let buffer = try frame.pixels.withUnsafeBytes {
                    try AndroidEmulatorFrameConverter().upright(
                        pixels: $0.baseAddress!, format: frame.format,
                        width: frame.width, height: frame.height, clockwiseTurns: turns
                    )
                }
                try Self.writePNG(buffer, to: URL(fileURLWithPath: directory).appendingPathComponent("turned.png"))
            }
            try await shell("settings", "put", "system", "user_rotation", "0")
            let back = try await events.waitForPacket(.keyframe, after: events.count) {
                ($0.geometry.pixelSize?.width ?? 1) < ($0.geometry.pixelSize?.height ?? 0)
            }
            print("emulator-stream-live open→IDR=\(openMs)ms portrait=\(portrait) turned=\(String(describing: turned.geometry.pixelSize)) back=\(String(describing: back.geometry.pixelSize)) packets=\(events.count)")
            let report = await source.stop()
            await owner.close()
            #expect(report.resourceAbsenceProven)
            #expect(!FileManager.default.fileExists(atPath: mappingURL.path))
            #expect(events.terminalError == nil)
        }
    }

    import CoreGraphics
    import ImageIO
    import UniformTypeIdentifiers

    extension AndroidEmulatorStreamLiveTests {
        static func writePNG(_ buffer: CVPixelBuffer, to url: URL) throws {
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let context = CGContext(
                data: CVPixelBufferGetBaseAddress(buffer),
                width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer),
                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            )
            let image = try #require(context?.makeImage())
            let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, nil)
            #expect(CGImageDestinationFinalize(destination))
        }
    }

    private final class LiveEvents: Sendable {
        private let state = Mutex<(packets: [AndroidScreenStreamPacket], terminal: TrailError?)>(([], nil))
        var count: Int { state.withLock { $0.packets.count } }
        var terminalError: TrailError? { state.withLock { $0.terminal } }

        func record(_ event: AndroidScreenStreamSourceEvent) {
            if case let .packet(packet) = event { state.withLock { $0.packets.append(packet) } }
        }

        func fail(_ error: TrailError) { state.withLock { $0.terminal = error } }

        func waitForPacket(
            _ kind: ScreenStreamChunkKind,
            after index: Int,
            timeout: Duration = .seconds(15),
            matching: (AndroidScreenStreamPacket) -> Bool = { _ in true }
        ) async throws -> AndroidScreenStreamPacket {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                let (packets, terminal) = state.withLock { ($0.packets, $0.terminal) }
                if let terminal { throw terminal }
                if let packet = packets.dropFirst(index).first(where: { $0.kind == kind && matching($0) }) {
                    return packet
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw TrailError(code: .timeout, message: "no \(kind) packet")
        }
    }
#endif
