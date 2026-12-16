import Foundation
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailDaemon

@Suite("A video that loses its Session", .timeLimit(.minutes(1)))
struct DaemonVideoContinuationTests {
    @Test("Goes on in the next Session, in the same package, and stops as a whole video")
    func goesOn() async throws {
        let fixture = try Fixture(continuable: true)
        defer { fixture.removeFiles() }
        let controller = try await fixture.record()
        let captureID = await controller.captureID

        try await fixture.loseRunner()
        let termination = try #require(await controller.termination())
        #expect(await controller.resume(after: termination))
        #expect(await controller.status().phase == .recording)
        // Already on disk: a daemon that dies now does not hide the stretch.
        #expect(try fixture.store.manifest(captureID)?.video?.interruptions?.count == 1)

        let status = await controller.stop()
        let video = try #require(status.manifest.video)
        #expect(status.phase == .ready)
        #expect(video.segments.map(\.file) == ["video/panel-0/1.mp4", "video/panel-0/2.mp4"])
        #expect(video.durationNanoseconds
            == 2 * FakeScreenVideoDevice.partNanoseconds + FakeScreenVideoDevice.gapNanoseconds)
        #expect(video.interruptions == [.init(
            startNanoseconds: FakeScreenVideoDevice.partNanoseconds,
            durationNanoseconds: FakeScreenVideoDevice.gapNanoseconds,
            code: "runner_unavailable"
        )])
        #expect(try fixture.store.manifest(captureID)?.video?.segments == video.segments)
        await fixture.shutdown()
    }

    @Test("Tries again while the device is not back yet")
    func triesAgain() async throws {
        let fixture = try Fixture(continuable: true)
        defer { fixture.removeFiles() }
        let controller = try await fixture.record()
        fixture.screen.refuse([TrailError(code: .runnerUnavailable, message: "Not yet.")])

        try await fixture.loseRunner()
        let termination = try #require(await controller.termination())
        let resuming = Task { await controller.resume(after: termination) }
        await fixture.clock.waitForPendingSleeps(1)
        fixture.clock.advance(to: 1_000_000_000)

        #expect(await resuming.value)
        #expect(await controller.stop().manifest.video?.segments.count == 2)
        await fixture.shutdown()
    }

    @Test("A device that does not come back in time interrupts the video, which keeps what it has")
    func interruptedAfterTheWindow() async throws {
        let fixture = try Fixture(continuable: true)
        defer { fixture.removeFiles() }
        let controller = try await fixture.record()
        fixture.screen.refuse(Array(repeating: TrailError(code: .deviceNotReady, message: "Away."), count: 10))

        try await fixture.loseRunner()
        let termination = try #require(await controller.termination())
        let resuming = Task { await controller.resume(after: termination) }
        await fixture.clock.waitForPendingSleeps(1)
        fixture.clock.advance(to: 29_500_000_000)

        #expect(await resuming.value == false)
        let status = await controller.stop(interrupted: true)
        #expect(status.phase == .interrupted)
        #expect(status.manifest.video?.segments.count == 1)
        #expect(status.manifest.video?.durationNanoseconds == FakeScreenVideoDevice.partNanoseconds)
        #expect(status.manifest.video?.interruptions == [.init(
            startNanoseconds: FakeScreenVideoDevice.partNanoseconds,
            durationNanoseconds: nil,
            code: "runner_unavailable"
        )])
        await fixture.shutdown()
    }

    @Test("Stopping a video while its device is away closes it as interrupted at once")
    func stoppedWhileAway() async throws {
        let fixture = try Fixture(continuable: true)
        defer { fixture.removeFiles() }
        let controller = try await fixture.record()
        fixture.screen.refuse(Array(repeating: TrailError(code: .deviceNotReady, message: "Away."), count: 10))

        try await fixture.loseRunner()
        let termination = try #require(await controller.termination())
        let resuming = Task { await controller.resume(after: termination) }
        await fixture.clock.waitForPendingSleeps(1)

        let status = await controller.stop()
        #expect(await resuming.value == false)
        #expect(status.phase == .interrupted)
        #expect(status.manifest.video?.segments.count == 1)
        #expect(await controller.termination() == nil)
        await fixture.shutdown()
    }

    @Test("Two stops at once close the video once")
    func concurrentStops() async throws {
        let fixture = try Fixture(continuable: true)
        defer { fixture.removeFiles() }
        let controller = try await fixture.record()
        fixture.screen.refuse(Array(repeating: TrailError(code: .deviceNotReady, message: "Away."), count: 10))

        try await fixture.loseRunner()
        let termination = try #require(await controller.termination())
        let resuming = Task { await controller.resume(after: termination) }
        await fixture.clock.waitForPendingSleeps(1)

        async let first = controller.stop()
        async let second = controller.stop(interrupted: true)
        let statuses = await [first, second]
        #expect(await resuming.value == false)
        #expect(statuses[0].manifest == statuses[1].manifest)
        #expect(statuses[0].manifest.video?.interruptions?.count == 1)
        await fixture.shutdown()
    }

    @Test("A stop right after a loss that cannot continue is interrupted too")
    func stoppedAfterLoss() async throws {
        let fixture = try Fixture(continuable: false)
        defer { fixture.removeFiles() }
        let controller = try await fixture.record()

        try await fixture.loseRunner()
        let termination = try #require(await controller.termination())
        #expect(await controller.resume(after: termination) == false)
        #expect(await controller.stop().phase == .interrupted)
        await fixture.shutdown()
    }

    @Test("A provider that cannot continue a video leaves it interrupted, never ready")
    func notContinuable() async throws {
        let fixture = try Fixture(continuable: false)
        defer { fixture.removeFiles() }
        let controller = try await fixture.record()

        try await fixture.loseRunner()
        let termination = try #require(await controller.termination())
        #expect(termination.error.code == .runnerUnavailable)
        #expect(await controller.resume(after: termination) == false)
        let status = await controller.stop(interrupted: true)
        #expect(status.phase == .interrupted)
        #expect(status.manifest.video?.interruptions == [.init(
            startNanoseconds: FakeScreenVideoDevice.partNanoseconds,
            durationNanoseconds: nil,
            code: "runner_unavailable"
        )])
        await fixture.shutdown()
    }

    private struct Fixture {
        let screen: FakeScreenVideoDevice
        let clock = FakeRuntimeClock()
        let store: DaemonCaptureStore
        private let adapter: FakeSessionAdapter
        private let service: DaemonRuntimeService
        private let deviceID: DeviceID
        private let folder: URL

        init(continuable: Bool) throws {
            screen = FakeScreenVideoDevice(continuable: continuable)
            folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("trail-video-\(UUID().uuidString)", isDirectory: true)
            store = DaemonCaptureStore(
                directory: folder.appendingPathComponent("captures", isDirectory: true),
                exportsDirectory: folder.appendingPathComponent("exports", isDirectory: true)
            )
            deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: UUID().uuidString)
            let geometry = try ScreenGeometry(
                viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
                pixelSize: ScreenPixelSize(width: 200, height: 400),
                scale: 2,
                devicePhysicalOrientation: .portrait
            )
            adapter = FakeSessionAdapter(
                devices: [try DeviceDescriptor(
                    deviceID: deviceID,
                    platform: .iOS,
                    environment: .simulator,
                    name: "Video Device",
                    runtime: "Fake",
                    observedState: .started,
                    bootIdentity: "boot-video",
                    observedMonotonicNanoseconds: 1
                )],
                outputFixture: FakeOutputFixture(
                    screen: geometry,
                    screenshot: try PlatformScreenshot(
                        png: Data([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82,
                                   0, 0, 0, 200, 0, 0, 1, 144]),
                        geometry: geometry,
                        sha256: String(repeating: "a", count: 64)
                    ),
                    perceptionByApplicationID: [:],
                    screenVideo: screen
                )
            )
            service = try DaemonRuntimeService(
                daemonBootID: UUID().uuidString,
                adapters: [adapter],
                clock: ContinuousRuntimeClock(),
                idGenerator: FakeIDGenerator()
            )
        }

        func record() async throws -> DaemonVideoCaptureController {
            let (id, _) = try store.makePackage(createdAt: Date(timeIntervalSince1970: 1_800_000_000))
            return try await DaemonVideoCaptureController.open(
                runtimeService: service,
                store: store,
                owner: owner("record"),
                deviceID: deviceID,
                manifest: DaemonCaptureManifest(
                    formatVersion: DaemonCaptureFormat.current,
                    writer: .init(name: "Trail", version: "0.1.0", build: nil),
                    id: id,
                    kind: .video,
                    title: nil,
                    createdAt: Date(timeIntervalSince1970: 1_800_000_000),
                    device: .init(id: deviceID.rawValue, platform: "ios", kind: "simulator", name: nil, os: nil, foldable: false),
                    app: nil,
                    screen: nil
                ),
                sound: false,
                clock: clock
            )
        }

        /// Another command finds the Runner gone, which retires the Session both were using.
        func loseRunner() async throws {
            await adapter.setFault(
                FakeStageFault(error: TrailError(code: .runnerUnavailable, message: "The Runner is gone.")),
                at: .screen
            )
            await #expect(throws: TrailError.self) {
                _ = try await service.getScreenInfo(deviceID: deviceID, owner: owner("command"))
            }
            await adapter.setFault(nil, at: .screen)
        }

        func shutdown() async {
            _ = await service.shutdown()
        }

        func removeFiles() {
            try? FileManager.default.removeItem(at: folder)
        }

        private func owner(_ name: String) throws -> SessionOwnerRequest {
            try SessionOwnerRequest(
                clientKind: .test,
                clientInstanceID: name,
                operation: "video.test",
                correlationID: name
            )
        }
    }
}
