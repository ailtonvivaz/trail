import Foundation
import Testing
import TrailRuntimeTestSupport
@testable import TrailRuntime

@Suite("A video whose Session ends", .timeLimit(.minutes(1)))
struct ScreenVideoTerminationTests {
    @Test("Retiring the Session ends the video with the reason and holds it open for the next Session")
    func retirementTellsTheVideo() async throws {
        let fixture = try Fixture(continuable: true)
        defer { fixture.removeFiles() }
        let first = try await fixture.open()
        let video = try await first.access.startScreenVideo(directory: fixture.directory)

        await fixture.loseRunner(first)

        let termination = try #require(await video.termination())
        #expect(termination.error.code == .runnerUnavailable)
        let continuation = try #require(termination.continuation)
        #expect(!continuation.timeline.isClosed)

        await first.close()
        let second = try await fixture.open()
        let next = try await second.access.startScreenVideo(directory: fixture.directory, continuing: continuation)
        #expect(next.timeline === video.timeline)
        #expect(next.startNanoseconds == FakeScreenVideoDevice.partNanoseconds + FakeScreenVideoDevice.gapNanoseconds)
        let media = await next.stop()
        #expect(media.segments.count == 2)
        #expect(await next.termination() == nil)
        await second.close()
        _ = await fixture.runtime.shutdown()
    }

    @Test("A video that cannot continue still ends with the reason, its files closed")
    func retirementOfAVideoThatCannotContinue() async throws {
        let fixture = try Fixture(continuable: false)
        defer { fixture.removeFiles() }
        let handle = try await fixture.open()
        let video = try await handle.access.startScreenVideo(directory: fixture.directory)

        await fixture.loseRunner(handle)

        let termination = try #require(await video.termination())
        #expect(termination.error.code == .runnerUnavailable)
        #expect(termination.continuation == nil)
        #expect(video.timeline.isClosed)
        await handle.close()
        _ = await fixture.runtime.shutdown()
    }

    @Test("A stream that ends under a live Session holds the video, and releasing the lease does not close it")
    func streamEndKeepsTheVideoOpen() async throws {
        let fixture = try Fixture(continuable: true)
        defer { fixture.removeFiles() }
        let handle = try await fixture.open()
        let video = try await handle.access.startScreenVideo(directory: fixture.directory)

        try #require(fixture.screen.recordings.first)
            .fail(TrailError(code: .hostTransportUnavailable, message: "The stream ended."))

        let termination = try #require(await video.termination())
        #expect(termination.error.code == .hostTransportUnavailable)
        await handle.close()
        #expect(termination.continuation?.timeline.isClosed == false)
        _ = await fixture.runtime.shutdown()
    }

    @Test("A video stopped by its owner did not end early")
    func stoppedVideo() async throws {
        let fixture = try Fixture(continuable: true)
        defer { fixture.removeFiles() }
        let handle = try await fixture.open()
        let video = try await handle.access.startScreenVideo(directory: fixture.directory)
        _ = await video.stop()
        #expect(await video.termination() == nil)
        await handle.close()
        _ = await fixture.runtime.shutdown()
    }

    @Test("Only a Session retired with its device still there leaves a video to continue")
    func reasonsThatContinue() {
        let continuing = RuntimeLifecycleTerminalReason.allCases.filter(\.leavesDeviceToContinue)
        #expect(continuing == [.invalidated, .deviceChanged, .runnerUnavailable])
    }

    private struct Fixture {
        let screen: FakeScreenVideoDevice
        let runtime: RuntimeCoordinator
        let directory: URL
        private let adapter: FakeSessionAdapter
        private let deviceID: DeviceID

        init(continuable: Bool) throws {
            screen = FakeScreenVideoDevice(continuable: continuable)
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("screen-video-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "video-device")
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
            runtime = try RuntimeCoordinator(
                daemonBootID: "daemon-video",
                adapters: [adapter],
                clock: ContinuousRuntimeClock(),
                idGenerator: FakeIDGenerator()
            )
        }

        func open() async throws -> SessionHandle {
            try await runtime.openSession(deviceID: deviceID, owner: SessionOwnerRequest(
                clientKind: .test,
                clientInstanceID: "video",
                operation: "video.test",
                correlationID: "video"
            ))
        }

        /// A read finds the Runner gone, which retires the Session.
        func loseRunner(_ handle: SessionHandle) async {
            await adapter.setFault(
                FakeStageFault(error: TrailError(code: .runnerUnavailable, message: "The Runner is gone.")),
                at: .screenshot
            )
            await #expect(throws: TrailError.self) { _ = try await handle.access.captureScreenshot() }
            await adapter.setFault(nil, at: .screenshot)
        }

        func removeFiles() {
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
