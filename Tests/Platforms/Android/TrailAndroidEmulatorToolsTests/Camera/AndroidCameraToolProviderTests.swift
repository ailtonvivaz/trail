import Foundation
import Testing
import TrailAndroidEmulator
import TrailAndroidEmulatorControl
import TrailAndroidShared
import TrailRuntime
import TrailTools

@testable import TrailAndroidEmulatorTools
@testable import TrailAndroidToolsShared

@Suite("Android Camera Tool provider")
struct AndroidCameraToolProviderTests {
    @Test("Capability discovery exposes the live-or-staged Camera behavior")
    func truthfulCapabilityCatalog() throws {
        let provider = AndroidEmulatorToolsProvider(
            configuration: androidCameraProviderTestConfiguration(),
            tools: androidCameraHostTools(),
            commandExecutor: AndroidCameraTestCommandExecutor(),
            cameraLocator: AndroidCameraFakeLocator(.staged(cameraBack: nil, environmentFile: unusedEnvironmentFile())),
        )

        let capability = provider.cameraCapabilities

        #expect(capability.id == .camera)
        #expect(capability.status == .degraded)
        #expect(capability.operations.first { $0.id == "set" }?.status == .degraded)
        #expect(
            capability.operations.first { $0.id == "set" }?.diagnostic?.code
                == "android_camera_set_cold_boot_conditional")
        #expect(
            capability.operations.first { $0.id == "clear" }?.diagnostic?.code
                == "android_camera_clear_cold_boot_conditional")
        #expect(capability.operations.first { $0.id == "preview" }?.status == .degraded)
        #expect(capability.operations.first { $0.id == "host-cameras" }?.status == .ready)
        #expect(capability.operations.first { $0.id == "confirm" }?.status == .degraded)
        #expect(capability.operations.first { $0.id == "health" }?.status == .degraded)
        #expect(capability.operations.first { $0.id == "restart" }?.status == .degraded)
        #expect(
            capability.operations.first { $0.id == "restart" }?.diagnostic?.code
                == "android_camera_restart_reloads_scene")
        #expect(capability.operations.first { $0.id == "codes" }?.status == .unavailable)
    }

    @Test("Missing Android host tools make every Camera operation unavailable")
    func unavailableWithoutHostTools() {
        let provider = AndroidEmulatorToolsProvider(
            configuration: androidCameraProviderTestConfiguration(),
            environment: AndroidHostEnvironment(variables: [:]),
        )

        let capability = provider.cameraCapabilities

        #expect(capability.status == .unavailable)
        #expect(capability.diagnostic != nil)
        #expect(capability.operations.allSatisfy { $0.status == .unavailable })
        #expect(capability.operations.allSatisfy { $0.diagnostic != nil })
    }

    @Test("Code reading stays typed unavailable on a boot-fenced Session")
    func codeReadingIsTypedUnavailable() async throws {
        try await withProviderFixture { fixture in
            do {
                _ = try await fixture.provider.readCameraCodes(for: fixture.session.context)
                Issue.record("Android Camera code reading must remain unavailable")
            } catch let error as TrailError {
                #expect(error.code == .capabilityUnavailable)
            }
        }
    }

    @Test("Host Camera catalog maps the Emulator's cameras by unique ID without inventing kind or host TCC")
    func mapsHostCameraCatalog() async throws {
        try await withProviderFixture(
            hostCameras: [
                AndroidEmulatorHostCamera(id: "CAM-A", name: "FaceTime HD"),
                AndroidEmulatorHostCamera(id: "CAM-B", name: "Desk View Camera"),
                AndroidEmulatorHostCamera(id: "CAM-C", name: "Virtual Camera"),
            ]
        ) { fixture in
            let context = fixture.session.context
            _ = try await fixture.provider.setCameraSource(
                CameraSourceSelection(
                    source: CameraSource(kind: .webcam, webcamID: "CAM-B", mirror: false),
                    applicationID: "com.example.camera"),
                for: context)

            let catalog = try await fixture.provider.listHostCameras(for: context)

            #expect(catalog.authorization == .notApplicable)
            #expect(catalog.devices.map(\.id) == ["CAM-A", "CAM-B", "CAM-C"])
            #expect(catalog.devices.map(\.name) == ["FaceTime HD", "Desk View Camera", "Virtual Camera"])
            #expect(catalog.devices.map(\.kind) == [.unknown, .unknown, .unknown])
            #expect(catalog.devices.allSatisfy { $0.supported })
            #expect(catalog.devices.map(\.selected) == [false, true, false])
            // The first Mac camera is the default.
            #expect(catalog.devices.map(\.isDefault) == [true, false, false])
            #expect(catalog.devices.allSatisfy { $0.diagnostics.isEmpty })
            #expect(catalog.diagnostics.isEmpty)
        }
    }

    @Test("Nothing is selected while the camera is not a webcam")
    func catalogWithoutWebcamSelection() async throws {
        try await withProviderFixture { fixture in
            let catalog = try await fixture.provider.listHostCameras(for: fixture.session.context)

            #expect(catalog.devices.map(\.selected) == [false, false])
        }
    }

    @Test("Host Camera catalog joins the Emulator's cameras to the host inventory for kind and grant")
    func joinsHostInventory() async throws {
        let inventory = FakeHostCameraInventory(
            state: .authorized,
            entries: [
                HostCameraInventoryEntry(uniqueID: "BUILTIN-1", name: "FaceTime HD", kind: .builtIn),
                HostCameraInventoryEntry(uniqueID: "VIRTUAL-1", name: "OBS Virtual Camera", kind: .virtual),
            ])
        try await withProviderFixture(
            hostCameras: [
                AndroidEmulatorHostCamera(id: "BUILTIN-1", name: "FaceTime HD"),
                AndroidEmulatorHostCamera(id: "VIRTUAL-1", name: "OBS Virtual Camera"),
                AndroidEmulatorHostCamera(id: "MISSING-1", name: "Gone Camera"),
            ],
            inventory: inventory
        ) { fixture in
            let catalog = try await fixture.provider.listHostCameras(for: fixture.session.context)

            #expect(catalog.authorization == .authorized)
            #expect(catalog.devices.map(\.id) == ["BUILTIN-1", "VIRTUAL-1", "MISSING-1"])
            #expect(catalog.devices.map(\.kind) == [.builtIn, .virtual, .unknown])
            #expect(await inventory.requestCount == 0)
        }
    }

    @Test("A staged Emulator lists the host inventory's cameras")
    func stagedCatalogUsesInventory() async throws {
        let inventory = FakeHostCameraInventory(
            state: .authorized,
            entries: [HostCameraInventoryEntry(uniqueID: "BUILTIN-1", name: "FaceTime HD", kind: .builtIn)])
        try await withProviderFixture(target: .staged(cameraBack: nil, scene: nil), inventory: inventory) { fixture in
            let catalog = try await fixture.provider.listHostCameras(for: fixture.session.context)

            #expect(catalog.devices.map(\.id) == ["BUILTIN-1"])
            #expect(catalog.devices.map(\.kind) == [.builtIn])
            #expect(catalog.devices.map(\.isDefault) == [true])
            #expect(await fixture.control.hostCameraCallCount() == 0)
        }
    }

    @Test("A webcam without Trail's grant warns and reads unhealthy instead of active and fine")
    func webcamWithoutGrantIsUnhealthy() async throws {
        let inventory = FakeHostCameraInventory(state: .notDetermined, grantsOnRequest: .authorized)
        try await withProviderFixture(inventory: inventory) { fixture in
            let context = fixture.session.context
            _ = try await fixture.provider.setCameraSource(
                CameraSourceSelection(
                    source: CameraSource(kind: .webcam, webcamID: androidCameraBuiltInID, mirror: false),
                    applicationID: "com.example.camera"),
                for: context)
            #expect(try await fixture.provider.cameraRuntimeHealth(for: context).healthy)

            inventory.revoke(to: .denied)
            let description = try await fixture.provider.describeCamera(for: context)

            #expect(description.runtime.activeSource?.kind == .webcam)
            #expect(description.warnings.contains { $0.code == "android_camera_host_authorization_denied" })
            #expect(try await fixture.provider.cameraRuntimeHealth(for: context).healthy == false)
        }
    }

    @Test("A webcam source asks for Trail's camera grant and fails without touching the Emulator when refused")
    func webcamSourceRequiresHostGrant() async throws {
        let inventory = FakeHostCameraInventory(state: .notDetermined, grantsOnRequest: .denied)
        try await withProviderFixture(inventory: inventory) { fixture in
            do {
                _ = try await fixture.provider.setCameraSource(
                    CameraSourceSelection(
                        source: CameraSource(kind: .webcam, webcamID: androidCameraBuiltInID, mirror: false),
                        applicationID: "com.example.camera"),
                    for: fixture.session.context)
                Issue.record("A refused camera grant must fail the webcam source")
            } catch let error as TrailError {
                #expect(error.code == .capabilityUnavailable)
                #expect(error.details.first { $0.key == "authorization" }?.value == "denied")
            }

            #expect(await inventory.requestCount == 1)
            #expect(await fixture.control.recordedSetEnvironments().isEmpty)
            let description = try await fixture.provider.describeCamera(for: fixture.session.context)
            #expect(description.runtime.state == .off)
        }
    }

    @Test("An unanswered macOS camera prompt answers at once instead of holding the device")
    func unansweredPromptDoesNotHoldTheDevice() async throws {
        let inventory = AndroidCameraUnansweredInventory()
        try await withProviderFixture(inventory: inventory) { fixture in
            let started = ContinuousClock.now
            do {
                _ = try await fixture.provider.setCameraSource(
                    CameraSourceSelection(
                        source: CameraSource(kind: .webcam, webcamID: androidCameraBuiltInID, mirror: false),
                        applicationID: "com.example.camera"),
                    for: fixture.session.context)
                Issue.record("An undecided camera grant must not switch the webcam on")
            } catch let error as TrailError {
                #expect(error.code == .capabilityUnavailable)
                #expect(error.retryable)
                #expect(
                    error.details.first { $0.key == "reason" }?.value
                        == "host_camera_authorization_prompted")
            }
            // Without the grace the call never returns; 60 s only bounds a loaded test machine.
            #expect(ContinuousClock.now - started < .seconds(60))
            #expect(await fixture.control.recordedSetEnvironments().isEmpty)
        }
    }

    @Test("Host Camera catalog preserves the Emulator's own failure")
    func hostCameraCatalogFailure() async throws {
        try await withProviderFixture { fixture in
            await fixture.control.failHostCameraCalls()

            do {
                _ = try await fixture.provider.listHostCameras(for: fixture.session.context)
                Issue.record("Expected Emulator host camera failure")
            } catch is AndroidCameraFakeControlFailure {
                // The failure of getHostCameras surfaces unchanged.
            }
        }
    }

    @Test("Set on a live Emulator switches the camera across the provider seam")
    func liveSetAcrossProviderSeam() async throws {
        try await withProviderFixture { fixture in
            let source = try CameraSource(kind: .webcam, webcamID: androidCameraDeskID, fit: .cover, mirror: false)

            let mutation = try await fixture.provider.setCameraSource(
                CameraSourceSelection(source: source, applicationID: "com.example.camera"),
                for: fixture.session.context)

            #expect(mutation.report.current.state == .active)
            #expect(mutation.report.current.activeSource == source)
            #expect(await fixture.control.recordedSceneModes() == ["webcam:\(androidCameraDeskID)"])
            let description = try await fixture.provider.describeCamera(for: fixture.session.context)
            #expect(description.appliesOn == .immediate)
            #expect(description.requiresColdBoot.isEmpty)
        }
    }

    @Test("Restart on a staged Emulator exposes the approved device cold-boot requirement")
    func restartRequiresApprovedDeviceColdBoot() async throws {
        try await withProviderFixture(target: .staged(cameraBack: nil, scene: nil)) { fixture in
            do {
                _ = try await fixture.provider.restartCameraRuntime(for: fixture.session.context)
                Issue.record("A staged Emulator cannot restart its camera live")
            } catch let error as TrailError {
                #expect(error.code == .capabilityUnavailable)
                #expect(error.retryable)
                #expect(error.details.first { $0.key == "reason" }?.value == "cold_boot_required")
                #expect(error.details.first { $0.key == "requiredFlag" }?.value == "-camera-back virtualscene")
            }

            #expect(await fixture.control.recordedSetEnvironments().isEmpty)
            let commands = await fixture.executor.recordedCommands()
            #expect(!commands.contains { $0.executable == "/test/emulator" && $0.arguments.contains("-avd") })
        }
    }

    @Test("Restart on a live Emulator reloads the scene across the provider seam")
    func liveRestartAcrossProviderSeam() async throws {
        try await withProviderFixture { fixture in
            let context = fixture.session.context
            _ = try await fixture.provider.setCameraSource(
                CameraSourceSelection(source: CameraSource(kind: .webcam, webcamID: androidCameraBuiltInID, mirror: false), applicationID: "com.example.camera"),
                for: context)

            _ = try await fixture.provider.restartCameraRuntime(for: context)

            #expect(await fixture.control.recordedSceneModes().count == 2)
        }
    }

    @Test("Clear revokes pending Camera intent across the provider seam without a cold boot")
    func clearRevokesPendingIntentAcrossProviderSeam() async throws {
        try await withProviderFixture(target: .staged(cameraBack: nil, scene: nil)) { fixture in
            let context = fixture.session.context
            let source = try CameraSource(kind: .webcam, webcamID: androidCameraDeskID, fit: .cover, mirror: false)
            let prepared = try await fixture.provider.setCameraSource(
                CameraSourceSelection(source: source, applicationID: "com.example.camera"),
                for: context)
            #expect(prepared.report.current.state == .pending)
            #expect(prepared.report.current.pendingSource == source)

            let cleared = try await fixture.provider.clearCamera(for: context)

            #expect(cleared.report.disposition == .committed)
            #expect(cleared.report.previous.state == .pending)
            #expect(cleared.report.current.state == .off)
            #expect(cleared.report.current.pendingSource == nil)
            #expect(cleared.report.current.applicationID == nil)
            #expect(cleared.report.current.diagnostic == nil)
            _ = try await context.access.ping()
        }
    }

    @Test("Clear while a non-Trail boot's webcam shows stays active and names the cold boot")
    func clearColdBootRequirementCrossesProviderSeam() async throws {
        try await withProviderFixture(target: .staged(cameraBack: "webcam0", scene: nil)) { fixture in
            let cleared = try await fixture.provider.clearCamera(for: fixture.session.context)

            #expect(cleared.report.current.state == .active)
            #expect(cleared.report.current.activeSource?.kind == .webcam)
            let diagnostic = try #require(cleared.report.current.diagnostic)
            #expect(diagnostic.code.hasSuffix("_requires_cold_boot"))
            #expect(diagnostic.fields.first { $0.key == "requiredFlag" }?.value == "-camera-back virtualscene")
        }
    }

    @Test("Camera response is rejected if the Emulator boot changes during the operation")
    func bootChangeDuringOperationIsRejected() async throws {
        try await withProviderFixture(
            bootIdentities: [androidCameraTestBootIdentity, androidCameraChangedBootIdentity]
        ) { fixture in
            do {
                _ = try await fixture.provider.describeCamera(for: fixture.session.context)
                Issue.record("Camera must not publish state observed from another Emulator boot")
            } catch let error as TrailError {
                #expect(error.code == .deviceChanged)
                #expect(
                    error.details.first { $0.key == "expectedBootIdentity" }?.value
                        == androidCameraTestBootIdentity)
                #expect(
                    error.details.first { $0.key == "actualBootIdentity" }?.value
                        == androidCameraChangedBootIdentity)
            }
            let commands = await fixture.executor.recordedCommands()
            let bootIdentityReads = commands.filter {
                $0.arguments == ["-s", "emulator-5554", "shell", "cat", "/proc/sys/kernel/random/boot_id"]
            }
            #expect(bootIdentityReads.count == 2)
            do {
                _ = try await fixture.session.context.access.ping()
                Issue.record("A boot change must retire the stale DeviceSession generation")
            } catch let error as TrailError {
                #expect(error.code == .sessionStale)
            }
        }
    }

    @Test("Camera operations are fenced to the active DeviceSession lease")
    func staleSessionIsRejected() async throws {
        try await withAndroidCameraSessionFixture { session in
            let context = session.context
            let executor = AndroidCameraTestCommandExecutor()
            let control = AndroidCameraFakeControl()
            let provider = AndroidEmulatorToolsProvider(
                configuration: androidCameraProviderTestConfiguration(),
                tools: androidCameraHostTools(),
                commandExecutor: executor,
                cameraLocator: AndroidCameraFakeLocator(.live(control: control, environmentFile: unusedEnvironmentFile())),
            )
            await session.close()

            do {
                _ = try await provider.describeCamera(for: context)
                Issue.record("A stale Session must not access Android Camera state")
            } catch let error as TrailError {
                #expect(error.code == .sessionStale)
            }
            #expect(await executor.recordedCommands().isEmpty)
            #expect(await control.hostCameraCallCount() == 0)
        }
    }
}

// MARK: - Fixture

private struct ProviderFixture {
    let session: AndroidCameraSessionFixture
    let control: AndroidCameraFakeControl
    let executor: AndroidCameraTestCommandExecutor
    let provider: AndroidEmulatorToolsProvider
}

/// A provider over a fake Emulator control and a fake adb, with every file inside the sandbox.
private func withProviderFixture(
    target: CameraFixtureTarget = .live(.off),
    hostCameras: [AndroidEmulatorHostCamera] = androidCameraDefaultHostCameras(),
    inventory: (any HostCameraInventory)? = nil,
    bootIdentities: [String] = [androidCameraTestBootIdentity],
    _ body: (ProviderFixture) async throws -> Void
) async throws {
    try await withCameraAsyncSandbox { directory in
        try await withAndroidCameraSessionFixture { session in
            let avdDirectory = directory.appendingPathComponent("avd", isDirectory: true)
            try FileManager.default.createDirectory(at: avdDirectory, withIntermediateDirectories: true)
            let environmentFile = AndroidEmulatorEnvironmentFile(avdDirectory: avdDirectory)
            let control: AndroidCameraFakeControl
            let resolved: AndroidCameraEmulatorTarget
            switch target {
            case let .live(scene):
                control = AndroidCameraFakeControl(scene: scene, hostCameras: hostCameras)
                resolved = .live(control: control, environmentFile: environmentFile)
            case let .staged(cameraBack, scene):
                control = AndroidCameraFakeControl(scene: scene ?? .off, hostCameras: hostCameras)
                if let scene { try environmentFile.write(scene) }
                resolved = .staged(cameraBack: cameraBack, environmentFile: environmentFile)
            }
            let executor = AndroidCameraTestCommandExecutor(
                avdName: session.context.deviceID.nativeIdentifier,
                bootIdentities: bootIdentities,
            )
            let provider = AndroidEmulatorToolsProvider(
                configuration: AndroidEmulatorConfiguration(
                    dataDirectory: directory.appendingPathComponent("data", isDirectory: true),
                    developmentArtifactDirectory: directory.appendingPathComponent("development", isDirectory: true),
                    packagedArtifactDirectory: directory.appendingPathComponent("packaged", isDirectory: true)
                ),
                tools: androidCameraHostTools(),
                commandExecutor: executor,
                hostCameraInventory: androidCameraInventory(matching: hostCameras, target: target, explicit: inventory),
                cameraLocator: AndroidCameraFakeLocator(resolved),
            )
            let fixture = ProviderFixture(session: session, control: control, executor: executor, provider: provider)
            try await body(fixture)
        }
    }
}

private func unusedEnvironmentFile() -> AndroidEmulatorEnvironmentFile {
    AndroidEmulatorEnvironmentFile(avdDirectory: URL(fileURLWithPath: "/nonexistent/trail-camera-tests.avd"))
}

private func androidCameraProviderTestConfiguration() -> AndroidEmulatorConfiguration {
    let root = URL(fileURLWithPath: "/nonexistent/trail-android-camera-provider", isDirectory: true)
    return AndroidEmulatorConfiguration(
        dataDirectory: root,
        developmentArtifactDirectory: root.appendingPathComponent("development", isDirectory: true),
        packagedArtifactDirectory: root.appendingPathComponent("packaged", isDirectory: true)
    )
}

private final class FakeHostCameraInventoryState: @unchecked Sendable {
    private let lock = NSLock()
    private var state: HostCameraAuthorizationState
    private var requests = 0
    init(state: HostCameraAuthorizationState) { self.state = state }
    var current: HostCameraAuthorizationState { lock.withLock { state } }
    var requestCount: Int { lock.withLock { requests } }
    func set(_ next: HostCameraAuthorizationState) { lock.withLock { state = next } }
    func request(grant: HostCameraAuthorizationState?) -> HostCameraAuthorizationState {
        lock.withLock {
            requests += 1
            if state == .notDetermined, let grant { state = grant }
            return state
        }
    }
}

private struct FakeHostCameraInventory: HostCameraInventory {
    private let box: FakeHostCameraInventoryState
    private let grant: HostCameraAuthorizationState?
    private let list: [HostCameraInventoryEntry]

    init(
        state: HostCameraAuthorizationState,
        grantsOnRequest: HostCameraAuthorizationState? = nil,
        entries: [HostCameraInventoryEntry] = []
    ) {
        box = FakeHostCameraInventoryState(state: state)
        grant = grantsOnRequest
        list = entries
    }

    var requestCount: Int { get async { box.requestCount } }
    /// The user changes the grant in System Settings.
    func revoke(to state: HostCameraAuthorizationState) { box.set(state) }
    func authorization() -> HostCameraAuthorizationState { box.current }
    func requestAuthorizationIfNeeded() async -> HostCameraAuthorizationState {
        box.request(grant: grant)
    }
    func entries() -> [HostCameraInventoryEntry] { list }
}
