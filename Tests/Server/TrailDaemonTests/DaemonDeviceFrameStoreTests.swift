import Foundation
import Testing
import TrailRuntime

@testable import TrailDaemon

@Suite("Daemon device frame store", .timeLimit(.minutes(1)))
struct DaemonDeviceFrameStoreTests {
    @Test("Concurrent finite resolutions coalesce and publish a path-safe content-addressed cache")
    func finiteResolutionCoalescesAndCaches() async throws {
        let fixture = try DeviceFrameDaemonFixture.make()
        defer { fixture.removeCacheDirectory() }

        let first = Task {
            try await fixture.application.resolveDeviceFrame(
                deviceID: fixture.device.deviceID,
                owner: try deviceFrameOwner(index: 1)
            )
        }
        await fixture.probe.waitForResolutionCalls(1)
        let second = Task {
            try await fixture.application.resolveDeviceFrame(
                deviceID: fixture.device.deviceID,
                owner: try deviceFrameOwner(index: 2)
            )
        }

        let ownedSnapshot = await sessionSnapshot(
            in: fixture.application,
            withRefcount: 2
        )
        #expect(ownedSnapshot?.owners.count == 2)
        await fixture.probe.openResolutionGate()

        let firstResolution = try await first.value
        let secondResolution = try await second.value
        #expect(firstResolution == secondResolution)
        #expect(await fixture.probe.resolutionCalls() == 1)
        #expect(await fixture.probe.sessionCreates() == 1)

        let released = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(released.refcount == 0)
        #expect(released.owners.isEmpty)

        let cachedResolution = try await fixture.application.resolveDeviceFrame(
            deviceID: fixture.device.deviceID,
            owner: try deviceFrameOwner(index: 3)
        )
        #expect(cachedResolution == firstResolution)
        #expect(await fixture.probe.resolutionCalls() == 1)

        let layer = try #require(firstResolution.manifest.layers.first)
        let asset = try await fixture.application.readDeviceFrameAsset(
            deviceID: fixture.device.deviceID,
            revision: firstResolution.manifest.revision,
            sha256: layer.sha256
        )
        #expect(asset.data == fixture.frame.layers[0].data)
        #expect(asset.contentType == "image/png")
        #expect(asset.sha256 == fixture.frame.layers[0].sha256)
        #expect(await fixture.probe.resolutionCalls() == 1)
        #expect(await fixture.probe.sessionCreates() == 1)

        let deviceDirectories = try FileManager.default.contentsOfDirectory(
            at: fixture.cacheDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        let deviceDirectory = try #require(deviceDirectories.first)
        #expect(deviceDirectories.count == 1)
        #expect(
            deviceDirectory.lastPathComponent.range(
                of: "^[A-Za-z0-9_-]+$",
                options: .regularExpression
            ) != nil
        )
        #expect(!deviceDirectory.lastPathComponent.contains("%"))
        #expect(!deviceDirectory.lastPathComponent.contains("."))
        #expect(
            deviceDirectory.standardizedFileURL.path.hasPrefix(
                fixture.cacheDirectory.standardizedFileURL.path + "/"
            )
        )

        let revisionDirectory = deviceDirectory.appendingPathComponent(
            firstResolution.manifest.revision,
            isDirectory: true
        )
        let assetURL = revisionDirectory
            .appendingPathComponent("assets", isDirectory: true)
            .appendingPathComponent(layer.sha256)
        #expect(FileManager.default.fileExists(atPath: revisionDirectory.appendingPathComponent("manifest.json").path))
        #expect(FileManager.default.fileExists(atPath: assetURL.path))

        try Data([3, 2, 1]).write(to: assetURL, options: .atomic)
        do {
            _ = try await fixture.application.readDeviceFrameAsset(
                deviceID: fixture.device.deviceID,
                revision: firstResolution.manifest.revision,
                sha256: layer.sha256
            )
            Issue.record("A corrupted cached asset must not be returned")
        } catch let error as TrailError {
            #expect(error.code == .protocolMismatch)
        }

        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("Asset lookup validates identities and never opens a Runtime Session")
    func assetLookupIsCacheOnly() async throws {
        let fixture = try DeviceFrameDaemonFixture.make()
        defer { fixture.removeCacheDirectory() }
        let digest = String(repeating: "a", count: 64)

        do {
            _ = try await fixture.application.readDeviceFrameAsset(
                deviceID: fixture.device.deviceID,
                revision: "../../outside",
                sha256: digest
            )
            Issue.record("A path-like revision must be rejected")
        } catch let error as TrailError {
            #expect(error.code == .invalidArgument)
        }

        do {
            _ = try await fixture.application.readDeviceFrameAsset(
                deviceID: fixture.device.deviceID,
                revision: digest,
                sha256: digest
            )
            Issue.record("A cache miss must not resolve a device frame")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
        }

        #expect(await fixture.probe.sessionCreates() == 0)
        #expect(await fixture.probe.resolutionCalls() == 0)
        #expect(try await fixture.application.sessionSnapshots().isEmpty)
        _ = await (await fixture.application.beginShutdown()).value
    }
}

@Suite("Daemon Session-less device shell")
struct DaemonDeviceShellFrameTests {
    @Test("A stopped device resolves its portrait shell without a Session and serves its layers")
    func stoppedDeviceServesShell() async throws {
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "stopped-shell")
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .simulator,
            name: "Stopped Shell",
            runtime: "iOS Test",
            observedState: .stopped,
            observedMonotonicNanoseconds: 1
        )
        let frame = try makePlatformDeviceFrame()
        let cacheDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-device-shell-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }
        let application = DaemonApplication(
            runtimeService: try DaemonRuntimeService(
                daemonBootID: "daemon-device-shell-test",
                adapters: [StoppedShellAdapter(device: device, frame: frame)]
            ),
            deviceFrameCacheDirectory: cacheDirectory
        )

        let resolution = try await application.resolveDeviceFrame(
            deviceID: deviceID,
            owner: try deviceFrameOwner(index: 9)
        )

        #expect(resolution.sessionID == nil)
        #expect(resolution.generation == nil)
        #expect(resolution.manifest.screenGeometry == frame.screenGeometry)
        let layer = try #require(resolution.manifest.layers.first)
        let asset = try await application.readDeviceFrameAsset(
            deviceID: deviceID,
            revision: resolution.manifest.revision,
            sha256: layer.sha256
        )
        #expect(asset.data == frame.layers.first?.data)
        #expect(try await application.sessionSnapshots().isEmpty)
        _ = await (await application.beginShutdown()).value
    }
}

/// A stopped device: every Session is refused, the shell comes from host metadata.
private struct StoppedShellAdapter: SessionAdapter, DeviceShellFrameProvider {
    let adapterID = "stopped-shell-adapter"
    let namespace = DeviceNamespace.iOSSimulator
    let device: DeviceDescriptor
    let frame: PlatformDeviceFrame

    func discoverDevices() async throws -> [DeviceDescriptor] { [device] }

    func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor {
        guard deviceID == device.deviceID else {
            throw TrailError(code: .deviceNotFound, message: "The test device was not found.")
        }
        return device
    }

    func createSession(
        for device: DeviceDescriptor,
        token: GenerationToken,
        policy: RuntimePolicy
    ) async throws -> any DeviceSessionConnection {
        _ = (device, token, policy)
        throw TrailError(code: .deviceNotReady, message: "The device is stopped.", retryable: true)
    }

    func resolveShellFrame(_ deviceID: DeviceID) async throws -> PlatformDeviceFrame? {
        deviceID == device.deviceID ? frame : nil
    }

    func recoverSessionAbsence(for deviceID: DeviceID) async -> SessionTeardownReport {
        _ = deviceID
        return SessionTeardownReport(resourceAbsenceProven: true)
    }

    func shutdownAdapter() async -> [CleanupFailure] { [] }
}

private struct DeviceFrameDaemonFixture {
    let device: DeviceDescriptor
    let frame: PlatformDeviceFrame
    let probe: DeviceFrameProviderProbe
    let application: DaemonApplication
    let cacheDirectory: URL

    static func make() throws -> Self {
        let deviceID = try DeviceID(
            namespace: .iOSSimulator,
            nativeIdentifier: "../unsafe/frame:device"
        )
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .simulator,
            name: "Device Frame Fixture",
            runtime: "iOS Test",
            observedState: .started,
            bootIdentity: "boot-device-frame",
            observedMonotonicNanoseconds: 1
        )
        let frame = try makePlatformDeviceFrame()
        let probe = DeviceFrameProviderProbe(frame: frame)
        let adapter = DeviceFrameSessionAdapter(device: device, probe: probe)
        let runtimeService = try DaemonRuntimeService(
            daemonBootID: "daemon-device-frame-test",
            adapters: [adapter]
        )
        let cacheDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-device-frame-test-\(UUID().uuidString)", isDirectory: true)
        return Self(
            device: device,
            frame: frame,
            probe: probe,
            application: DaemonApplication(
                runtimeService: runtimeService,
                deviceFrameCacheDirectory: cacheDirectory
            ),
            cacheDirectory: cacheDirectory
        )
    }

    func removeCacheDirectory() {
        try? FileManager.default.removeItem(at: cacheDirectory)
    }
}

private actor DeviceFrameProviderProbe {
    private let frame: PlatformDeviceFrame
    private var createCount = 0
    private var resolutionCount = 0
    private var resolutionGateIsOpen = false
    private var resolutionGateWaiters: [CheckedContinuation<Void, Never>] = []
    private var arrivalWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    init(frame: PlatformDeviceFrame) {
        self.frame = frame
    }

    func recordSessionCreate() {
        createCount += 1
    }

    func resolve() async -> PlatformDeviceFrame? {
        resolutionCount += 1
        let arrived = arrivalWaiters.filter { $0.0 <= resolutionCount }
        arrivalWaiters.removeAll { $0.0 <= resolutionCount }
        for (_, continuation) in arrived {
            continuation.resume()
        }
        if !resolutionGateIsOpen {
            await withCheckedContinuation { continuation in
                resolutionGateWaiters.append(continuation)
            }
        }
        return frame
    }

    func waitForResolutionCalls(_ expectedCount: Int) async {
        guard resolutionCount < expectedCount else { return }
        await withCheckedContinuation { continuation in
            arrivalWaiters.append((expectedCount, continuation))
        }
    }

    func openResolutionGate() {
        resolutionGateIsOpen = true
        let waiters = resolutionGateWaiters
        resolutionGateWaiters.removeAll()
        for continuation in waiters {
            continuation.resume()
        }
    }

    func sessionCreates() -> Int { createCount }

    func resolutionCalls() -> Int { resolutionCount }
}

private final class DeviceFrameSessionAdapter: SessionAdapter, Sendable {
    let adapterID = "device-frame-test-adapter"
    let namespace = DeviceNamespace.iOSSimulator

    private let device: DeviceDescriptor
    private let probe: DeviceFrameProviderProbe

    init(device: DeviceDescriptor, probe: DeviceFrameProviderProbe) {
        self.device = device
        self.probe = probe
    }

    func discoverDevices() async throws -> [DeviceDescriptor] {
        [device]
    }

    func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor {
        guard deviceID == device.deviceID else {
            throw TrailError(code: .deviceNotFound, message: "The test device was not found.")
        }
        return device
    }

    func createSession(
        for device: DeviceDescriptor,
        token: GenerationToken,
        policy: RuntimePolicy
    ) async throws -> any DeviceSessionConnection {
        _ = device
        _ = token
        _ = policy
        await probe.recordSessionCreate()
        return DeviceFrameSessionConnection(probe: probe)
    }

    func recoverSessionAbsence(for deviceID: DeviceID) async -> SessionTeardownReport {
        _ = deviceID
        return SessionTeardownReport(resourceAbsenceProven: true)
    }

    func shutdownAdapter() async -> [CleanupFailure] {
        []
    }
}

/// The frame cache keys each resolution by the live screen geometry, so the fake connection is
/// also a screen output: without it the resolution fails before reaching the probe.
private struct DeviceFrameSessionConnection: DeviceFrameOutputConnection, ScreenOutputConnection {
    let probe: DeviceFrameProviderProbe

    func ping() async throws {}

    func screenGeometry() async throws -> ScreenGeometry {
        try makePlatformDeviceFrame().screenGeometry
    }

    func captureScreenshot() async throws -> PlatformScreenshot {
        throw TrailError(code: .capabilityUnavailable, message: "The frame fixture has no screenshot.")
    }

    func resolveDeviceFrame() async throws -> PlatformDeviceFrame? {
        await probe.resolve()
    }

    func shutdown() async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }
}

private func deviceFrameOwner(index: Int) throws -> SessionOwnerRequest {
    try SessionOwnerRequest(
        clientKind: .test,
        clientInstanceID: "device-frame-test-\(index)",
        operation: "device-frame.resolve",
        correlationID: "corr-device-frame-\(index)"
    )
}

private func makePlatformDeviceFrame() throws -> PlatformDeviceFrame {
    let frameSize = try ScreenPixelSize(width: 240, height: 480)
    let frameRect = try ScreenRect(x: 0, y: 0, width: 240, height: 480)
    let layer = try DeviceFrameLayer(
        role: .shellUnderlay,
        pixelSize: frameSize,
        destinationRect: frameRect,
        contentType: "image/png",
        data: Data([1, 2, 3])
    )
    return try PlatformDeviceFrame(
        screenGeometry: ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
            pixelSize: ScreenPixelSize(width: 200, height: 400),
            scale: 2,
            devicePhysicalOrientation: .portrait
        ),
        frameSize: frameSize,
        displayRect: ScreenRect(x: 20, y: 40, width: 200, height: 400),
        cornerRadii: DeviceFrameCornerRadii(
            topLeft: 16,
            topRight: 16,
            bottomRight: 18,
            bottomLeft: 18
        ),
        sourceRevision: "fixture-frame-v1",
        layers: [layer]
    )
}

private func sessionSnapshot(
    in application: DaemonApplication,
    withRefcount expectedRefcount: Int
) async -> SessionSnapshot? {
    for _ in 0 ..< 10_000 {
        if let snapshot = try? await application.sessionSnapshots().first,
           snapshot.refcount == expectedRefcount
        {
            return snapshot
        }
        await Task.yield()
    }
    return nil
}
