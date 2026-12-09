import Foundation
import Testing
import TrailRuntime
import TrailTools
@testable import TrailIOSSimulatorTools

@Suite("iOS Simulator Camera runtime")
struct IOSSimulatorCameraRuntimeTests {
    @Test("Prepare is side-effect free and commit replaces the producer")
    func prepareThenCommit() async throws {
        let first = ScriptedCameraProducer()
        let factory = CameraProducerFactoryQueue([first])
        let runtime = IOSSimulatorCameraRuntime { _, _, _ in try await factory.next() }
        let fixture = try CameraRuntimeTemporaryDirectory(name: "commit")
        defer { fixture.remove() }
        let source = IOSCameraRuntimeSource.image(
            fileURL: fixture.url.appendingPathComponent("one.png"),
            fit: .contain
        )
        let geometry = try CameraPixelGeometry(width: 4, height: 3)

        let token = try await runtime.prepare(
            source: source,
            geometry: geometry,
            frameURL: fixture.url.appendingPathComponent("camera.frame")
        )
        #expect(await first.counts() == .init(prepares: 1, starts: 0, stops: 0))

        let snapshot = try await runtime.commit(token)
        #expect(snapshot.phase == .running)
        #expect(snapshot.source == source)
        #expect(snapshot.generation == 1)
        #expect(await first.counts() == .init(prepares: 1, starts: 1, stops: 0))
    }

    @Test("A failed replacement restores the previous producer")
    func failedCommitRollsBack() async throws {
        let first = ScriptedCameraProducer()
        let failing = ScriptedCameraProducer(startFailures: [.producerFailed("candidate")])
        let factory = CameraProducerFactoryQueue([first, failing])
        let runtime = IOSSimulatorCameraRuntime { _, _, _ in try await factory.next() }
        let fixture = try CameraRuntimeTemporaryDirectory(name: "rollback")
        defer { fixture.remove() }
        let geometry = try CameraPixelGeometry(width: 4, height: 3)
        let frameURL = fixture.url.appendingPathComponent("camera.frame")
        let firstSource = IOSCameraRuntimeSource.webcam(deviceID: "first", fit: .contain)
        let secondSource = IOSCameraRuntimeSource.webcam(deviceID: "second", fit: .cover)

        let firstToken = try await runtime.prepare(
            source: firstSource,
            geometry: geometry,
            frameURL: frameURL
        )
        _ = try await runtime.commit(firstToken)
        let secondToken = try await runtime.prepare(
            source: secondSource,
            geometry: geometry,
            frameURL: frameURL
        )
        await #expect(throws: IOSCameraRuntimeError.producerFailed("candidate")) {
            try await runtime.commit(secondToken)
        }

        let snapshot = await runtime.health()
        #expect(snapshot.phase == .running)
        #expect(snapshot.source == firstSource)
        #expect(await first.counts() == .init(prepares: 1, starts: 2, stops: 1))
        #expect(await failing.counts() == .init(prepares: 1, starts: 1, stops: 1))
    }

    @Test("Rollback failure is terminal and reports both errors")
    func rollbackFailureIsTerminal() async throws {
        let first = ScriptedCameraProducer(
            startFailures: [nil, .producerFailed("restore")]
        )
        let failing = ScriptedCameraProducer(
            startFailures: [.producerFailed("candidate")]
        )
        let factory = CameraProducerFactoryQueue([first, failing])
        let runtime = IOSSimulatorCameraRuntime { _, _, _ in try await factory.next() }
        let fixture = try CameraRuntimeTemporaryDirectory(name: "terminal")
        defer { fixture.remove() }
        let geometry = try CameraPixelGeometry(width: 4, height: 3)
        let frameURL = fixture.url.appendingPathComponent("camera.frame")

        let firstToken = try await runtime.prepare(
            source: .webcam(deviceID: "first", fit: .contain),
            geometry: geometry,
            frameURL: frameURL
        )
        _ = try await runtime.commit(firstToken)
        let secondToken = try await runtime.prepare(
            source: .webcam(deviceID: "second", fit: .contain),
            geometry: geometry,
            frameURL: frameURL
        )

        do {
            _ = try await runtime.commit(secondToken)
            Issue.record("Expected terminal rollback failure")
        } catch let error as IOSCameraRuntimeError {
            guard case let .rollbackFailed(operation, rollback) = error else {
                Issue.record("Unexpected Camera error: \(error)")
                return
            }
            #expect(operation.contains("candidate"))
            #expect(rollback.contains("restore"))
        }
        let snapshot = await runtime.health()
        #expect(snapshot.phase == .failed)
        #expect(snapshot.source == nil)
    }

    @Test("Release, restart, rollback and clear are idempotent")
    func lifecycleIsIdempotent() async throws {
        let producer = ScriptedCameraProducer()
        let unused = ScriptedCameraProducer()
        let factory = CameraProducerFactoryQueue([producer, unused])
        let runtime = IOSSimulatorCameraRuntime { _, _, _ in try await factory.next() }
        let fixture = try CameraRuntimeTemporaryDirectory(name: "lifecycle")
        defer { fixture.remove() }
        let geometry = try CameraPixelGeometry(width: 4, height: 3)
        let frameURL = fixture.url.appendingPathComponent("camera.frame")
        let source = IOSCameraRuntimeSource.video(fileURL: fixture.url, fit: .contain)

        let token = try await runtime.prepare(source: source, geometry: geometry, frameURL: frameURL)
        _ = try await runtime.commit(token)
        #expect(await runtime.release().phase == .released)
        #expect(await runtime.release().phase == .released)
        #expect(try await runtime.restart().phase == .running)

        let unusedToken = try await runtime.prepare(
            source: .webcam(deviceID: nil, fit: .contain),
            geometry: geometry,
            frameURL: frameURL
        )
        await runtime.rollback(unusedToken)
        await runtime.rollback(unusedToken)
        #expect(await runtime.clear().phase == .off)
        #expect(await runtime.clear().phase == .off)
        #expect(await producer.counts().stops >= 3)
        #expect(await unused.counts().stops == 1)
    }

    @Test("Preview and codes inspect the active producer arena without a second frame source")
    func inspectionUsesActiveArena() async throws {
        let runtime = IOSSimulatorCameraRuntime { _, geometry, arena in
            FramePublishingCameraProducer(geometry: geometry, arena: arena)
        }
        let fixture = try CameraRuntimeTemporaryDirectory(name: "inspection")
        defer { fixture.remove() }
        let geometry = try CameraPixelGeometry(
            width: 4,
            height: 2,
            safeArea: CameraPixelRect(x: 1, y: 0, width: 2, height: 2)
        )

        #expect(try await runtime.preview(CameraPreviewRequest()) == nil)
        #expect(try await runtime.readCodes() == nil)
        let token = try await runtime.prepare(
            source: .webcam(deviceID: nil, fit: .contain),
            geometry: geometry,
            frameURL: fixture.url.appendingPathComponent("camera.frame")
        )
        _ = try await runtime.commit(token)

        let preview = try #require(
            try await runtime.preview(CameraPreviewRequest(maxWidth: 2, format: .png))
        )
        #expect(preview.width == 2)
        #expect(preview.height == 1)
        #expect(preview.origin == .injectedSource)
        #expect(preview.safeArea == CameraFrameRect(x: 1, y: 0, width: 1, height: 1))
        #expect(preview.data.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        #expect(try await runtime.readCodes() == [])
    }

    @Test("The active producer's own failure reaches the runtime health signal, a cleared one's relay ends")
    func activeProducerFailureIsSignaled() async throws {
        let producer = FaultingCameraProducer()
        let factory = CameraProducerFactoryQueue([producer])
        let runtime = IOSSimulatorCameraRuntime { _, _, _ in try await factory.next() }
        let fixture = try CameraRuntimeTemporaryDirectory(name: "health-signal")
        defer { fixture.remove() }
        let token = try await runtime.prepare(
            source: .webcam(deviceID: nil, fit: .contain),
            geometry: try CameraPixelGeometry(width: 4, height: 3),
            frameURL: fixture.url.appendingPathComponent("camera.frame")
        )
        var signals = runtime.healthChanges().makeAsyncIterator()
        _ = try await runtime.commit(token)
        #expect(producer.signal.observerCount == 1)

        await producer.fail("camera unplugged")
        #expect(await signals.next() != nil)
        let snapshot = await runtime.health()
        #expect(snapshot.phase == .running)
        #expect(snapshot.health == .failed("camera unplugged"))

        // Clearing stops relaying the producer: its stream is dropped.
        _ = await runtime.clear()
        for _ in 0 ..< 1_000 {
            if producer.signal.observerCount == 0 { break }
            await Task.yield()
        }
        #expect(producer.signal.observerCount == 0)
    }

    @Test("The provider's producer health is the health read without the hook probe")
    func registryProducerHealthReportsFailure() async throws {
        let producer = FaultingCameraProducer()
        let factory = CameraProducerFactoryQueue([producer])
        let runtime = IOSSimulatorCameraRuntime { _, _, _ in try await factory.next() }
        let fixture = try CameraRuntimeTemporaryDirectory(name: "registry-health")
        defer { fixture.remove() }
        let token = try await runtime.prepare(
            source: .webcam(deviceID: nil, fit: .contain),
            geometry: try CameraPixelGeometry(width: 4, height: 3),
            frameURL: fixture.url.appendingPathComponent("camera.frame")
        )
        _ = try await runtime.commit(token)
        let registry = IOSSimulatorCameraProviderRegistry(makeRuntime: { _ in runtime })
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "camera-health")

        var signals = await registry.producerHealthSignals(for: deviceID).makeAsyncIterator()
        let before = try await registry.producerHealth(deviceID: deviceID)
        #expect(before.healthy)
        #expect(before.runtime.diagnostic == nil)

        await producer.fail("camera unplugged")
        #expect(await signals.next() != nil)
        let after = try await registry.producerHealth(deviceID: deviceID)
        #expect(!after.healthy)
        #expect(after.runtime.pendingSource?.kind == .webcam)
        #expect(after.runtime.diagnostic?.code == IOSSimulatorCameraProviderRegistry.producerFailedCode)
        #expect(after.runtime.diagnostic?.message == "camera unplugged")
    }

    @Test("Webcam health signals its own failure and recovery, never a stop")
    func webcamStateSignalsOwnChanges() async throws {
        let state = CameraWebcamProducerState()
        var signals = state.signal.changes().makeAsyncIterator()

        state.recordFailure("before start")
        state.recordFrame()
        #expect(state.read() == .idle)

        state.setRunning()
        state.recordFailure("Host camera 'Desk' was disconnected")
        #expect(await signals.next() != nil)
        // The session stopping after the error keeps the first, more precise failure.
        state.recordFailure("Host camera capture stopped")
        #expect(state.read() == .failed("Host camera 'Desk' was disconnected"))

        state.recordFrame()
        #expect(await signals.next() != nil)
        guard case .running = state.read() else {
            Issue.record("A frame after a failure means the producer runs again")
            return
        }

        // Stopping is not a failure.
        state.setIdle()
        state.recordFailure("Host camera capture stopped")
        #expect(state.read() == .idle)
    }

    @Test("Demand-driven live sources stay in standby until demanded and stop when demand ends")
    func demandDrivenStandbyFollowsAppCapture() async throws {
        let webcam = ScriptedCameraProducer()
        let still = ScriptedCameraProducer()
        let factory = CameraProducerFactoryQueue([webcam, still])
        let runtime = IOSSimulatorCameraRuntime { _, _, _ in try await factory.next() }
        let fixture = try CameraRuntimeTemporaryDirectory(name: "standby")
        defer { fixture.remove() }
        let geometry = try CameraPixelGeometry(width: 4, height: 3)
        let frameURL = fixture.url.appendingPathComponent("camera.frame")

        let webcamToken = try await runtime.prepare(
            source: .webcam(deviceID: "builtin", fit: .cover, mirror: true),
            geometry: geometry,
            frameURL: frameURL
        )
        let armed = try await runtime.commit(webcamToken, startImmediately: false)
        #expect(armed.phase == .standby)
        #expect(await webcam.counts() == .init(prepares: 1, starts: 0, stops: 0))

        let streaming = await runtime.setCaptureDemanded(true)
        #expect(streaming.phase == .running)
        #expect(await webcam.counts() == .init(prepares: 1, starts: 1, stops: 0))

        let stopped = await runtime.setCaptureDemanded(false)
        #expect(stopped.phase == .standby)
        #expect(await webcam.counts() == .init(prepares: 1, starts: 1, stops: 1))

        // Static image always publishes immediately even when startImmediately is false.
        let imageToken = try await runtime.prepare(
            source: .image(fileURL: fixture.url.appendingPathComponent("still.png"), fit: .contain),
            geometry: geometry,
            frameURL: frameURL
        )
        let imageCommitted = try await runtime.commit(imageToken, startImmediately: false)
        #expect(imageCommitted.phase == .running)
        #expect(await still.counts() == .init(prepares: 1, starts: 1, stops: 0))
    }
}

/// A producer that fails on its own, as an unplugged Mac camera does.
private actor FaultingCameraProducer: CameraFrameProducing {
    let signal = ChangeSignal<Int>()
    private var state = CameraProducerHealth.idle

    func prepare() async throws {}
    func start() async throws { state = .running(lastFrameAt: nil) }
    func stop() async { state = .idle }
    func health() -> CameraProducerHealth { state }

    nonisolated func healthChanges() -> AsyncStream<Void> {
        signal.changes()
    }

    func fail(_ message: String) {
        state = .failed(message)
        signal.notifyAll()
    }
}

private actor FramePublishingCameraProducer: CameraFrameProducing {
    let geometry: CameraPixelGeometry
    let arena: CameraFrameArena

    init(geometry: CameraPixelGeometry, arena: CameraFrameArena) {
        self.geometry = geometry
        self.arena = arena
    }

    func prepare() async throws {}

    func start() async throws {
        var pixels = Data(count: geometry.width * geometry.height * 4)
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            pixels[offset] = UInt8(offset % 251)
            pixels[offset + 1] = 64
            pixels[offset + 2] = 128
            pixels[offset + 3] = 255
        }
        try arena.publish(width: geometry.width, height: geometry.height, bgra: pixels)
    }

    func stop() async {}

    func health() -> CameraProducerHealth { .running(lastFrameAt: nil) }
}

private actor CameraProducerFactoryQueue {
    private var producers: [any CameraFrameProducing]

    init(_ producers: [any CameraFrameProducing]) {
        self.producers = producers
    }

    func next() throws -> any CameraFrameProducing {
        guard !producers.isEmpty else {
            throw IOSCameraRuntimeError.producerFailed("No scripted producer")
        }
        return producers.removeFirst()
    }
}

private actor ScriptedCameraProducer: CameraFrameProducing {
    struct Counts: Equatable, Sendable {
        var prepares = 0
        var starts = 0
        var stops = 0
    }

    private var value = Counts()
    private var prepareFailure: IOSCameraRuntimeError?
    private var startFailures: [IOSCameraRuntimeError?]

    init(
        prepareFailure: IOSCameraRuntimeError? = nil,
        startFailures: [IOSCameraRuntimeError?] = []
    ) {
        self.prepareFailure = prepareFailure
        self.startFailures = startFailures
    }

    func prepare() async throws {
        value.prepares += 1
        if let prepareFailure { throw prepareFailure }
    }

    func start() async throws {
        value.starts += 1
        if !startFailures.isEmpty, let failure = startFailures.removeFirst() { throw failure }
    }

    func stop() async {
        value.stops += 1
    }

    func health() -> CameraProducerHealth {
        .running(lastFrameAt: nil)
    }

    func counts() -> Counts { value }
}
