import CoreGraphics
import Foundation
import Synchronization
import Testing
import TrailIOSSimulator
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools
@testable import TrailIOSSimulatorTools

struct IOSSimulatorToolsProviderTests {
    @Test("Discovery reports only implemented capabilities and preserves Session context")
    func reportsDeterministicCatalogAndPreservesSessionContext() async throws {
        try await withRuntimeFixture(namespace: .iOSSimulator) { fixture in
            let executor = RecordingCommandExecutor()
            let hooksCoordinator = IOSSimulatorHooksCoordinator(
                configuration: fixture.configuration,
                commandExecutor: executor,
                resolveDylib: {
                    fixture.configuration.dataDirectory.appendingPathComponent("TrailHooks.dylib")
                }
            )
            let provider = IOSSimulatorToolsProvider(
                configuration: fixture.configuration,
                commandExecutor: executor,
                hooksCoordinator: hooksCoordinator
            )
            let toolbox = try TrailToolbox(providers: [provider])

            let report = try await fixture.runtime.withSession(
                deviceID: fixture.deviceID,
                owner: fixture.owner
            ) { access in
                let report = try await toolbox.capabilities(using: access)
                #expect(report.deviceID == access.deviceID)
                #expect(report.sessionID == access.sessionID)
                #expect(report.generation == access.generation)
                return report
            }

            #expect(report.providerID == "ios-simulator-tools")
            #expect(report.deviceID == fixture.deviceID)
            #expect(report.generation == 1)
            #expect(report.capabilities.map(\.id) == [
                .accessibility, .appData, .biometrics, .camera, .clipboard, .location, .logs,
                .network, .performance, .permissions, .regional, .screenReader,
            ])
            let accessibility = try #require(
                report.capabilities.first(where: { $0.id == .accessibility })
            )
            #expect(accessibility.status == .ready)
            #expect(accessibility.operations.map(\.id) == [
                "hitTest", "settings.read", "settings.restore", "settings.set", "tree",
            ])
            let camera = try #require(report.capabilities.first(where: { $0.id == .camera }))
            #expect(camera.status == .ready)
            #expect(camera.diagnostic == nil)
            #expect(
                camera.operations.map(\.id)
                    == [
                        "clear", "codes", "confirm", "describe", "health", "host-cameras",
                        "preview", "release", "restart", "set",
                    ]
            )
            #expect(camera.operations.allSatisfy { $0.status == .ready })
            let logs = try #require(report.capabilities.first(where: { $0.id == .logs }))
            #expect(logs.status == .ready)
            #expect(logs.diagnostic == nil)
            #expect(logs.operations.first(where: { $0.id == "backfill" })?.status == .ready)
            #expect(logs.operations.first(where: { $0.id == "backfill" })?.diagnostic == nil)
            #expect(logs.operations.first(where: { $0.id == "follow" })?.status == .ready)
            #expect(logs.operations.first(where: { $0.id == "follow" })?.diagnostic == nil)
            let performance = try #require(
                report.capabilities.first(where: { $0.id == .performance })
            )
            #expect(performance.status == .ready)
            #expect(performance.operations == [
                ToolOperationAvailability(id: "sample", status: .ready),
            ])
            let network = try #require(
                report.capabilities.first(where: { $0.id == .network })
            )
            #expect(network.status == .ready)
            #expect(network.diagnostic == nil)
            #expect(network.operations.map(\.id) == ["clear", "configure", "probe"])
            #expect(network.operations.allSatisfy { $0.status == .ready })
            let location = try #require(
                report.capabilities.first(where: { $0.id == .location })
            )
            #expect(location.status == .ready)
            #expect(location.diagnostic == nil)
            #expect(location.operations.map(\.id) == ["clear", "current", "set"])
            let currentLocation = try #require(
                location.operations.first(where: { $0.id == "current" })
            )
            #expect(currentLocation.status == .ready)
            #expect(currentLocation.diagnostic == nil)
            #expect(executor.invocationCount == 0)
        }
    }

    @Test("Discovery reports unavailable Network without hooks and runs no subprocess")
    func reportsUnavailableNetworkWithoutSubprocesses() async throws {
        try await withRuntimeFixture(namespace: .iOSSimulator) { fixture in
            let executor = RecordingCommandExecutor()
            let hooksCoordinator = IOSSimulatorHooksCoordinator(
                configuration: fixture.configuration,
                commandExecutor: executor,
                resolveDylib: { nil }
            )
            let provider = IOSSimulatorToolsProvider(
                configuration: fixture.configuration,
                commandExecutor: executor,
                hooksCoordinator: hooksCoordinator
            )

            let capabilities = try await fixture.runtime.withSession(
                deviceID: fixture.deviceID,
                owner: fixture.owner
            ) { access in
                try await provider.capabilities(for: ToolSessionContext(access: access))
            }

            #expect(capabilities.map(\.id) == [
                .appData, .logs, .performance, .accessibility, .location, .permissions,
                .biometrics, .clipboard, .network, .camera, .regional, .screenReader,
            ])
            let network = try #require(capabilities.first(where: { $0.id == .network }))
            #expect(network.status == .unavailable)
            #expect(network.diagnostic?.code == "ios_simulator_hooks_binary_unavailable")
            #expect(network.operations.map(\.id) == ["clear", "configure", "probe"])
            #expect(network.operations.allSatisfy { $0.status == .unavailable })
            #expect(
                network.operations.allSatisfy {
                    $0.diagnostic?.code == "ios_simulator_hooks_binary_unavailable"
                }
            )
            #expect(executor.invocationCount == 0)
            let camera = try #require(capabilities.first(where: { $0.id == .camera }))
            #expect(camera.status == .degraded)
            #expect(camera.diagnostic?.code == "ios_simulator_hooks_binary_unavailable")
            #expect(camera.operations.first(where: { $0.id == "host-cameras" })?.status == .ready)
            #expect(
                camera.operations
                    .filter { $0.id != "host-cameras" }
                    .allSatisfy { $0.status == .unavailable }
            )
        }
    }

    @Test("Camera source stays pending until the app handshake and clears without a device")
    func cameraLifecycleUsesLocalRuntimeAndFakeHooks() async throws {
        try await withRuntimeFixture(namespace: .iOSSimulator) { fixture in
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("trail-camera-provider-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let configuration = IOSSimulatorConfiguration(
                dataDirectory: root
            )
            let executor = RecordingCommandExecutor()
            let hooks = IOSSimulatorHooksCoordinator(
                configuration: configuration,
                commandExecutor: executor,
                resolveDylib: { root.appendingPathComponent("TrailHooks.dylib") },
                // The app's handshake pid counts as live (host liveness is its own test).
                processIsAlive: { processID, _ in processID == 4_242 }
            )
            let provider = IOSSimulatorToolsProvider(
                configuration: configuration,
                commandExecutor: executor,
                hooksCoordinator: hooks,
                cameraRuntimeFactory: { _ in
                    IOSSimulatorCameraRuntime { _, geometry, arena in
                        CameraProviderTestProducer(geometry: geometry, arena: arena)
                    }
                }
            )
            let toolbox = try TrailToolbox(providers: [provider])
            let selection = try CameraSourceSelection(
                source: CameraSource(
                    kind: .image,
                    path: root.appendingPathComponent("fixture.png").path
                ),
                applicationID: "com.example.CameraProvider"
            )

            try await fixture.runtime.withSession(
                deviceID: fixture.deviceID,
                owner: fixture.owner
            ) { access in
                let pending = try await toolbox.setCameraSource(selection, using: access)
                #expect(pending.report.disposition == .committed)
                #expect(pending.report.current.state == .pending)
                #expect(pending.report.current.pendingSource == selection.source)
                #expect(pending.report.current.applicationID == selection.applicationID)
                #expect(
                    pending.report.current.diagnostic?.code
                        == "ios_camera_app_relaunch_required"
                )

                let paths = IOSSimulatorHooksPaths(
                    configuration: configuration,
                    nativeIdentifier: access.deviceID.nativeIdentifier
                )
                try Data(
                    (
                        "{\"bundleId\":\"com.example.CameraProvider\",\"pid\":4242,"
                            + "\"sessionId\":\"\(access.sessionID)\","
                            + "\"generation\":\(access.generation)}"
                    ).utf8
                ).write(to: paths.cameraHandshake)
                let confirmation = try await toolbox.confirmCameraActive(using: access)
                #expect(confirmation.confirmed)
                #expect(confirmation.runtime.state == .active)
                #expect(confirmation.runtime.processID == 4_242)

                let preview = try await toolbox.cameraPreview(
                    CameraPreviewRequest(maxWidth: 64),
                    using: access
                )
                #expect(preview.frame?.width == 64)
                #expect(preview.frame?.format == .png)
                #expect(try await toolbox.readCameraCodes(using: access).codes == [])

                let cleared = try await toolbox.clearCamera(using: access)
                #expect(cleared.report.current.state == .off)
                #expect(cleared.report.current.activeSource == nil)
                #expect(cleared.report.current.pendingSource == nil)
            }
        }
    }

    @Test("A host producer that fails on its own reaches the Camera health events without a device read")
    func cameraProducerFailureReachesHealthEvents() async throws {
        try await withRuntimeFixture(namespace: .iOSSimulator) { fixture in
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("trail-camera-health-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let configuration = IOSSimulatorConfiguration(
                dataDirectory: root
            )
            let executor = RecordingCommandExecutor()
            let hooks = IOSSimulatorHooksCoordinator(
                configuration: configuration,
                commandExecutor: executor,
                resolveDylib: { root.appendingPathComponent("TrailHooks.dylib") },
                processIsAlive: { processID, _ in processID == 4_242 }
            )
            let producers = CameraFailingProducerBox()
            let provider = IOSSimulatorToolsProvider(
                configuration: configuration,
                commandExecutor: executor,
                hooksCoordinator: hooks,
                cameraRuntimeFactory: { _ in
                    IOSSimulatorCameraRuntime { _, geometry, arena in
                        producers.make(geometry: geometry, arena: arena)
                    }
                }
            )
            let toolbox = try TrailToolbox(providers: [provider])
            let selection = try CameraSourceSelection(
                source: CameraSource(kind: .webcam, webcamID: "desk-camera"),
                applicationID: "com.example.CameraHealth"
            )

            try await fixture.runtime.withSession(
                deviceID: fixture.deviceID,
                owner: fixture.owner
            ) { access in
                let pending = try await toolbox.setCameraSource(selection, using: access)
                #expect(pending.report.current.state == .pending)
                let commandsBefore = executor.commands.count
                var changes = try await toolbox.observeCameraHealthChanges(using: access)
                    .makeAsyncIterator()

                let producer = try #require(producers.latest)
                await producer.fail("Host camera 'Desk' was disconnected")
                let change = try #require(await changes.next())
                #expect(change.deviceID == access.deviceID)
                #expect(change.sessionID == access.sessionID)
                #expect(change.generation == access.generation)
                #expect(!change.healthy)
                #expect(change.runtime.pendingSource == selection.source)
                #expect(
                    change.runtime.diagnostic?.code
                        == IOSSimulatorCameraProviderRegistry.producerFailedCode
                )
                #expect(change.runtime.diagnostic?.message == "Host camera 'Desk' was disconnected")
                // The event is built without the guest hook probe: no command ran for it.
                #expect(executor.commands.count == commandsBefore)

                _ = try await toolbox.clearCamera(using: access)
            }
        }
    }

    @Test("Location set and clear use exact bounded simctl commands")
    func locationCommands() async throws {
        try await withRuntimeFixture(namespace: .iOSSimulator) { fixture in
            let executor = RecordingCommandExecutor()
            let provider = IOSSimulatorToolsProvider(
                configuration: fixture.configuration,
                commandExecutor: executor
            )
            let toolbox = try TrailToolbox(providers: [provider])
            let coordinates = try LocationCoordinates(latitude: -23.55052, longitude: -46.633308)

            let results = try await fixture.runtime.withSession(
                deviceID: fixture.deviceID,
                owner: fixture.owner
            ) { access in
                let set = try await toolbox.setLocation(coordinates, using: access)
                let afterSet = try await toolbox.currentLocation(using: access)
                let clear = try await toolbox.clearLocation(using: access)
                let afterClear = try await toolbox.currentLocation(using: access)
                return (set, afterSet, clear, afterClear)
            }

            #expect(results.0.mutation == .set)
            #expect(results.0.coordinates == coordinates)
            #expect(
                results.1.state
                    == .set(coordinates: coordinates, provenance: .direct, revision: 1)
            )
            #expect(results.2.mutation == .clear)
            #expect(results.2.coordinates == nil)
            #expect(results.3.state == .cleared(provenance: .direct, revision: 2))
            #expect(executor.commands == [
                SimulatorCommand(
                    executable: fixture.configuration.xcrunPath,
                    arguments: [
                        "simctl", "location", "TOOLS-TEST", "set",
                        "-23.55052,-46.633308",
                    ],
                    outputLimitBytes: 64 * 1_024
                ),
                SimulatorCommand(
                    executable: fixture.configuration.xcrunPath,
                    arguments: ["simctl", "location", "TOOLS-TEST", "clear"],
                    outputLimitBytes: 64 * 1_024
                ),
            ])
        }
    }

    @Test("Unknown Trail-applied location is typed unavailable and runs no native command")
    func unknownLocationReadbackIsTypedUnavailable() async throws {
        try await withRuntimeFixture(namespace: .iOSSimulator) { fixture in
            let executor = RecordingCommandExecutor()
            let provider = IOSSimulatorToolsProvider(
                configuration: fixture.configuration,
                commandExecutor: executor
            )
            let toolbox = try TrailToolbox(providers: [provider])

            try await fixture.runtime.withSession(
                deviceID: fixture.deviceID,
                owner: fixture.owner
            ) { access in
                do {
                    _ = try await toolbox.currentLocation(using: access)
                    Issue.record("Expected iOS Simulator location readback to be unavailable")
                } catch let error as TrailError {
                    #expect(error.code == .capabilityUnavailable)
                    #expect(
                        error.details.contains(
                            .init(key: "deviceId", value: access.deviceID.rawValue)
                        )
                    )
                    #expect(
                        error.details.contains(.init(key: "sessionId", value: access.sessionID))
                    )
                    #expect(error.details.contains(.init(key: "capability", value: "location")))
                    #expect(error.details.contains(.init(key: "operation", value: "current")))
                    #expect(error.details.contains(.init(key: "state", value: "unknown")))
                } catch {
                    Issue.record("Expected TrailError, received \(error)")
                }
            }

            #expect(executor.commands.isEmpty)
        }
    }

    @Test("Invalid Location coordinates fail before Session or native work")
    func rejectsInvalidLocationCoordinates() throws {
        for (latitude, longitude, field) in [
            (Double.nan, 0.0, "latitude"),
            (91.0, 0.0, "latitude"),
            (0.0, Double.infinity, "longitude"),
            (0.0, -181.0, "longitude"),
        ] {
            do {
                _ = try LocationCoordinates(latitude: latitude, longitude: longitude)
                Issue.record("Expected invalid Location coordinates")
            } catch let error as TrailError {
                #expect(error.code == .invalidArgument)
                #expect(error.details == [.init(key: "field", value: field)])
            }
        }
    }

    @Test("Accessibility tree and hit-test preserve Session geometry and normalized coordinates")
    func accessibilityOperationsUseSessionGeometry() async throws {
        try await withRuntimeFixture(namespace: .iOSSimulator) { fixture in
            let inspector = RecordingAccessibilityInspector()
            let provider = IOSSimulatorToolsProvider(
                configuration: fixture.configuration,
                commandExecutor: RecordingCommandExecutor(),
                accessibilityInspector: inspector
            )
            let toolbox = try TrailToolbox(providers: [provider])

            try await fixture.runtime.withSession(
                deviceID: fixture.deviceID,
                owner: fixture.owner
            ) { access in
                let tree = try await toolbox.accessibilityTree(
                    options: try AccessibilityTreeOptions(detail: .full),
                    using: access
                )
                func labels(_ elements: [AccessibilityTreeElement]) -> [String?] {
                    elements.flatMap { [$0.label] + labels($0.children) }
                }
                #expect(labels(tree.document.elements) == ["Root", "Continue"])
                #expect(tree.document.screen.width == 100)
                #expect(tree.document.platform == "ios")

                let point = try NormalizedPoint(x: 0.25, y: 0.75)
                let hit = try await toolbox.accessibilityHitTest(at: point, using: access)
                #expect(hit.node?.label == "Continue")
                #expect(hit.point == point)
            }

            let observed = await inspector.observedHitPoints
            #expect(observed == [CGPoint(x: 25, y: 150)])
        }
    }

    @Test("Biometrics batches prompt inspection and confirms enrollment before returning")
    func biometricOperationsUseSharedAccessibilityAndExactSignals() async throws {
        try await withRuntimeFixture(namespace: .iOSSimulator) { fixture in
            let inspector = RecordingAccessibilityInspector(
                label: "Face ID",
                identifier: "faceid",
                frame: try ScreenRect(x: 20, y: 60, width: 40, height: 20)
            )
            let executor = RecordingCommandExecutor()
            let provider = IOSSimulatorToolsProvider(
                configuration: fixture.configuration,
                commandExecutor: executor,
                accessibilityInspector: inspector
            )
            let toolbox = try TrailToolbox(providers: [provider])

            let results = try await fixture.runtime.withSession(
                deviceID: fixture.deviceID,
                owner: fixture.owner
            ) { access in
                let prompt = try await toolbox.detectBiometricPrompt(using: access)
                let enrollment = try await toolbox.setBiometricEnrollment(true, using: access)
                let response = try await toolbox.respondToBiometricPrompt(.match, using: access)
                return (prompt, enrollment, response)
            }

            #expect(results.0.active)
            #expect(results.0.modality == .face)
            let expectedAnchor = try NormalizedRect(x: 0.2, y: 0.3, width: 0.4, height: 0.1)
            #expect(results.0.anchor == expectedAnchor)
            #expect(results.1.enrolled)
            #expect(results.2.outcome == .match)

            let observed = await inspector.observedHitPoints
            let expectedPoints = [
                CGPoint(x: 50, y: 110), CGPoint(x: 50, y: 100),
                CGPoint(x: 50, y: 90), CGPoint(x: 50, y: 120),
                CGPoint(x: 50, y: 80), CGPoint(x: 50, y: 70),
                CGPoint(x: 50, y: 130), CGPoint(x: 40, y: 100),
                CGPoint(x: 60, y: 100), CGPoint(x: 40, y: 110),
                CGPoint(x: 60, y: 110), CGPoint(x: 36, y: 66),
                CGPoint(x: 36, y: 106), CGPoint(x: 40, y: 124),
                CGPoint(x: 64, y: 66), CGPoint(x: 64, y: 106),
                CGPoint(x: 50, y: 60),
            ]
            #expect(observed.count == expectedPoints.count)
            for (actual, expected) in zip(observed, expectedPoints) {
                #expect(abs(actual.x - expected.x) < 0.000_001)
                #expect(abs(actual.y - expected.y) < 0.000_001)
            }
            #expect(executor.commands.map(\.arguments) == [
                [
                    "simctl", "spawn", "TOOLS-TEST", "notifyutil", "-s",
                    "com.apple.BiometricKit.enrollmentChanged", "1",
                ],
                [
                    "simctl", "spawn", "TOOLS-TEST", "notifyutil", "-p",
                    "com.apple.BiometricKit.enrollmentChanged",
                ],
                [
                    "simctl", "spawn", "TOOLS-TEST", "notifyutil", "-g",
                    "com.apple.BiometricKit.enrollmentChanged",
                ],
                [
                    "simctl", "spawn", "TOOLS-TEST", "notifyutil", "-p",
                    "com.apple.BiometricKit_Sim.pearl.match",
                ],
                [
                    "simctl", "spawn", "TOOLS-TEST", "notifyutil", "-p",
                    "com.apple.BiometricKit_Sim.fingerTouch.match",
                ],
            ])
        }
    }

    @Test("Clipboard round-trips exact Unicode and empty text through bounded devicectl pasteboard pipes")
    func clipboardRoundTrip() async throws {
        try await withRuntimeFixture(namespace: .iOSSimulator) { fixture in
            let executor = RecordingCommandExecutor()
            let toolbox = try TrailToolbox(providers: [IOSSimulatorToolsProvider(
                configuration: fixture.configuration,
                commandExecutor: executor
            )])
            let sample = "olá 日本 🎉\nlinha 2"

            let results = try await fixture.runtime.withSession(
                deviceID: fixture.deviceID,
                owner: fixture.owner
            ) { access in
                let write = try await toolbox.writeClipboard(sample, using: access)
                let read = try await toolbox.readClipboard(using: access)
                _ = try await toolbox.writeClipboard("", using: access)
                let empty = try await toolbox.readClipboard(using: access)
                return (write, read, empty)
            }

            #expect(results.0.byteCount == sample.utf8.count)
            #expect(results.1.text == sample)
            #expect(results.2.text.isEmpty)
            let devicectlCopy = ["devicectl", "device", "pasteboard", "copy", "--quiet", "--device", "TOOLS-TEST"]
            let devicectlPaste = ["devicectl", "device", "pasteboard", "paste", "--quiet", "--device", "TOOLS-TEST"]
            let commands = executor.commands
            #expect(commands.count == 4)
            #expect(commands[0].arguments == devicectlCopy)
            #expect(commands[0].standardInput == Data(sample.utf8))
            #expect(commands[1].arguments == devicectlPaste)
            #expect(commands[1].standardInput == nil)
            #expect(commands[2].arguments == devicectlCopy)
            #expect(commands[2].standardInput == Data())
            #expect(commands[3].arguments == devicectlPaste)
            #expect(commands[3].standardInput == nil)
        }
    }

    @Test("Clipboard rejects more than 4 MiB before native work")
    func clipboardLimit() throws {
        let oversized = String(repeating: "a", count: ClipboardContract.maximumUTF8Bytes + 1)
        #expect(throws: TrailError.self) {
            try ClipboardContract.validate(text: oversized)
        }
    }

    @Test("Accessibility settings support fast/full reads, confirmed set and idempotent restore")
    func accessibilitySettingsLifecycle() async throws {
        try await withRuntimeFixture(namespace: .iOSSimulator) { fixture in
            let controller = FakeAccessibilitySettingsController(unavailableGuestKey: .colorFilter)
            let provider = IOSSimulatorToolsProvider(
                configuration: fixture.configuration,
                commandExecutor: RecordingCommandExecutor(),
                hostAccessibilitySettingsController: controller,
                guestAccessibilitySettingsController: controller
            )
            let toolbox = try TrailToolbox(providers: [provider])

            try await fixture.runtime.withSession(
                deviceID: fixture.deviceID,
                owner: fixture.owner
            ) { access in
                let fast = try await toolbox.accessibilitySettings(mode: .fast, using: access)
                #expect(fast.settings.map(\.key) == [.appearance, .textSize, .increaseContrast])

                let original = try await toolbox.accessibilitySettings(mode: .full, using: access)
                // iOS lists only its own settings: no display size.
                #expect(original.catalog.map(\.key) == AccessibilitySettingsCatalog.iOS.map(\.key))
                #expect(original.settings.map(\.key) == AccessibilitySettingsCatalog.iOS.map(\.key))
                #expect(original.settings.contains { $0.key == .displaySize } == false)
                #expect(original.settings.first { $0.key == .textSize }?.value == "L")
                #expect(original.settings.first(where: { $0.key == .colorFilter })?.supported == false)
                #expect(original.settings.first(where: { $0.key == .reduceMotion })?.supported == true)
                let mutation = try await toolbox.applyAccessibilitySetting(
                    key: .reduceMotion,
                    value: "on",
                    using: access
                )
                #expect(mutation.previous.value == "off")
                #expect(mutation.current.value == "on")

                _ = try await toolbox.applyAccessibilitySetting(
                    key: .appearance,
                    value: "dark",
                    using: access
                )
                let restored = try await toolbox.restoreAccessibilitySettings(
                    original.settings,
                    using: access
                )
                #expect(restored.settings == original.settings)

                let restoredAgain = try await toolbox.restoreAccessibilitySettings(
                    original.settings,
                    using: access
                )
                #expect(restoredAgain.settings == original.settings)
            }
        }
    }

    @Test("The provider rejects a non-iOS namespace without native work")
    func rejectsWrongDeviceNamespace() async throws {
        try await withRuntimeFixture(namespace: .androidEmulator) { fixture in
            let executor = RecordingCommandExecutor()
            let provider = IOSSimulatorToolsProvider(
                configuration: fixture.configuration,
                commandExecutor: executor
            )

            try await fixture.runtime.withSession(
                deviceID: fixture.deviceID,
                owner: fixture.owner
            ) { access in
                do {
                    _ = try await provider.capabilities(
                        for: ToolSessionContext(access: access)
                    )
                    Issue.record("Expected the iOS provider to reject an Android device")
                } catch let error as TrailError {
                    #expect(error.code == .capabilityUnavailable)
                    #expect(
                        error.details.contains(
                            .init(
                                key: "expectedNamespace",
                                value: DeviceNamespace.iOSSimulator.rawValue
                            )
                        )
                    )
                    #expect(
                        error.details.contains(
                            .init(
                                key: "actualNamespace",
                                value: DeviceNamespace.androidEmulator.rawValue
                            )
                        )
                    )
                    #expect(
                        error.details.contains(
                            .init(key: "deviceId", value: access.deviceID.rawValue)
                        )
                    )
                    #expect(
                        error.details.contains(
                            .init(key: "sessionId", value: access.sessionID)
                        )
                    )
                }
            }

            #expect(executor.invocationCount == 0)
        }
    }
}

private func withRuntimeFixture<Result: Sendable>(
    namespace: DeviceNamespace,
    operation: (RuntimeFixture) async throws -> Result
) async throws -> Result {
    let fixture = try RuntimeFixture(namespace: namespace)
    do {
        let result = try await operation(fixture)
        _ = await fixture.runtime.shutdown()
        return result
    } catch {
        _ = await fixture.runtime.shutdown()
        throw error
    }
}

private struct RuntimeFixture: Sendable {
    let deviceID: DeviceID
    let runtime: RuntimeCoordinator
    let owner: SessionOwnerRequest
    let configuration: IOSSimulatorConfiguration

    init(namespace: DeviceNamespace) throws {
        deviceID = try DeviceID(namespace: namespace, nativeIdentifier: "TOOLS-TEST")
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: namespace.platform,
            environment: namespace.environment,
            name: "Tools Test Device",
            runtime: "test-runtime",
            observedState: .started,
            bootIdentity: "boot-tools-test",
            observedMonotonicNanoseconds: 1
        )
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
            pixelSize: ScreenPixelSize(width: 200, height: 400),
            scale: 2
        )
        let screenshot = try PlatformScreenshot(
            png: Data([
                137, 80, 78, 71, 13, 10, 26, 10,
                0, 0, 0, 13, 73, 72, 68, 82,
                0, 0, 0, 200, 0, 0, 1, 144,
            ]),
            geometry: geometry,
            sha256: String(repeating: "a", count: 64)
        )
        runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-tools-test",
            adapters: [
                FakeSessionAdapter(
                    namespace: namespace,
                    devices: [device],
                    outputFixture: FakeOutputFixture(
                        screen: geometry,
                        screenshot: screenshot,
                        perceptionByApplicationID: [:]
                    )
                ),
            ],
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator()
        )
        owner = try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "ios-tools-provider-tests",
            operation: "capability-discovery",
            correlationID: "ios-tools-provider-tests"
        )
        configuration = IOSSimulatorConfiguration(
            dataDirectory: URL(fileURLWithPath: "/private/tmp/trail-ios-tools-tests")
        )
    }

}

private actor RecordingAccessibilityInspector: IOSSimulatorAccessibilityInspecting {
    private(set) var observedHitPoints: [CGPoint] = []
    private let label: String
    private let identifier: String?
    private let frame: ScreenRect?

    init(label: String = "Continue", identifier: String? = nil, frame: ScreenRect? = nil) {
        self.label = label
        self.identifier = identifier
        self.frame = frame
    }

    func captureTree(
        deviceUDID _: String,
        geometry _: ScreenGeometry
    ) async throws -> [AccessibilityNode] {
        [
            try AccessibilityNode(index: 0, depth: 0, role: "AXApplication", label: "Root"),
            try AccessibilityNode(
                index: 1,
                parentIndex: 0,
                depth: 1,
                role: "AXButton",
                label: "Continue"
            ),
        ]
    }

    func hitTest(
        deviceUDID _: String,
        pointsInScreenPoints: [CGPoint],
        geometry _: ScreenGeometry
    ) async throws -> [AccessibilityNode?] {
        observedHitPoints = pointsInScreenPoints
        return try pointsInScreenPoints.map { _ in
            try AccessibilityNode(
                index: 0,
                depth: 0,
                role: "AXButton",
                label: label,
                identifier: identifier,
                frameInScreenPoints: frame
            )
        }
    }
}

private actor FakeAccessibilitySettingsController:
    IOSSimulatorHostAccessibilitySettingsControlling,
    IOSSimulatorGuestAccessibilitySettingsControlling
{
    private let unavailableGuestKey: AccessibilitySettingKey?
    private var values: [AccessibilitySettingKey: String] = [
        .appearance: "light",
        .textSize: "L",
        .boldText: "off",
        .increaseContrast: "off",
        .reduceMotion: "off",
        .reduceTransparency: "off",
        .buttonShapes: "off",
        .invertColors: "off",
        .colorFilter: "none",
    ]

    init(unavailableGuestKey: AccessibilitySettingKey? = nil) {
        self.unavailableGuestKey = unavailableGuestKey
    }

    func readHostSetting(
        _ key: AccessibilitySettingKey,
        deviceUDID _: String
    ) async throws -> String {
        try #require(values[key])
    }

    func setHostSetting(
        _ key: AccessibilitySettingKey,
        value: String,
        deviceUDID _: String
    ) async throws {
        values[key] = value
    }

    func readGuestSettings(
        deviceUDID _: String
    ) async throws -> [AccessibilitySettingKey: AccessibilitySettingState] {
        try Dictionary(uniqueKeysWithValues: values
            .filter { !$0.key.isFastHostSetting }
            .map { key, value in
                if key == unavailableGuestKey {
                    return (
                        key,
                        try AccessibilitySettingState(
                            key: key,
                            supported: false,
                            reason: "Private symbol unavailable."
                        )
                    )
                }
                return (key, try AccessibilitySettingState(key: key, value: value, supported: true))
            })
    }

    func setGuestSetting(
        _ key: AccessibilitySettingKey,
        value: String,
        deviceUDID _: String
    ) async throws {
        values[key] = value
    }
}

private final class RecordingCommandExecutor: SimulatorCommandExecuting, Sendable {
    private struct State: Sendable {
        var commands: [SimulatorCommand] = []
        var biometricEnrollment = false
        var clipboard = ""
    }

    private let state = Mutex(State())

    var invocationCount: Int {
        state.withLock { $0.commands.count }
    }

    var commands: [SimulatorCommand] { state.withLock { $0.commands } }

    func run(
        _ command: SimulatorCommand,
        timeoutNanoseconds _: UInt64
    ) async throws -> SimulatorCommandResult {
        state.withLock { state in
            state.commands.append(command)
            if command.arguments.contains("com.apple.BiometricKit.enrollmentChanged"),
               let setIndex = command.arguments.firstIndex(of: "-s"),
               command.arguments.indices.contains(setIndex + 2)
            {
                state.biometricEnrollment = command.arguments[setIndex + 2] == "1"
            }
            if command.arguments.starts(with: ["devicectl", "device", "pasteboard", "copy"]),
               let standardInput = command.standardInput
            {
                state.clipboard = String(decoding: standardInput, as: UTF8.self)
            }
            let standardOutput: String
            if command.arguments.starts(with: ["devicectl", "device", "pasteboard", "paste"]) {
                standardOutput = state.clipboard
            } else if command.arguments.contains("-g") {
                standardOutput = state.biometricEnrollment ? "1\n" : "0\n"
            } else {
                standardOutput = ""
            }
            return SimulatorCommandResult(
                termination: .exited(0),
                standardOutput: standardOutput,
                standardError: ""
            )
        }
    }

    func start(_ command: SimulatorCommand) -> any SimulatorRunningCommand {
        state.withLock { $0.commands.append(command) }
        return CompletedRunningCommand()
    }
}

private actor CameraProviderTestProducer: CameraFrameProducing {
    private var state = CameraProducerHealth.idle
    private let geometry: CameraPixelGeometry
    private let arena: CameraFrameArena

    init(geometry: CameraPixelGeometry, arena: CameraFrameArena) {
        self.geometry = geometry
        self.arena = arena
    }

    func prepare() async throws {}

    func start() async throws {
        var pixels = Data(count: geometry.width * geometry.height * 4)
        for offset in stride(from: 3, to: pixels.count, by: 4) {
            pixels[offset] = 255
        }
        try arena.publish(width: geometry.width, height: geometry.height, bgra: pixels)
        state = .running(lastFrameAt: .now)
    }

    func stop() async {
        state = .idle
    }

    func health() -> CameraProducerHealth {
        state
    }
}

/// A host producer that can fail on its own, as an unplugged Mac camera does.
private actor CameraFailingTestProducer: CameraFrameProducing {
    private var state = CameraProducerHealth.idle
    private let geometry: CameraPixelGeometry
    private let arena: CameraFrameArena
    private let signal = ChangeSignal<Int>()

    init(geometry: CameraPixelGeometry, arena: CameraFrameArena) {
        self.geometry = geometry
        self.arena = arena
    }

    func prepare() async throws {}

    func start() async throws {
        var pixels = Data(count: geometry.width * geometry.height * 4)
        for offset in stride(from: 3, to: pixels.count, by: 4) {
            pixels[offset] = 255
        }
        try arena.publish(width: geometry.width, height: geometry.height, bgra: pixels)
        state = .running(lastFrameAt: .now)
    }

    func stop() async {
        state = .idle
    }

    func health() -> CameraProducerHealth {
        state
    }

    nonisolated func healthChanges() -> AsyncStream<Void> {
        signal.changes()
    }

    func fail(_ message: String) {
        state = .failed(message)
        signal.notifyAll()
    }
}

private final class CameraFailingProducerBox: Sendable {
    private let producers = Mutex<[CameraFailingTestProducer]>([])

    func make(geometry: CameraPixelGeometry, arena: CameraFrameArena) -> CameraFailingTestProducer {
        let producer = CameraFailingTestProducer(geometry: geometry, arena: arena)
        producers.withLock { $0.append(producer) }
        return producer
    }

    var latest: CameraFailingTestProducer? {
        producers.withLock { $0.last }
    }
}

private struct CompletedRunningCommand: SimulatorRunningCommand {
    func wait() async throws -> SimulatorCommandResult {
        SimulatorCommandResult(
            termination: .exited(0),
            standardOutput: "",
            standardError: ""
        )
    }

    func terminate() async -> SimulatorCommandResult? {
        try? await wait()
    }
}

// MARK: - Camera: saved selection and attachment truth

/// The Camera state is the person's saved choice plus what the hook handshake and the live app
/// process prove right now: neither a restarted daemon nor an app relaunched outside Trail may
/// leave a stale "active" behind.
struct IOSSimulatorCameraAttachmentTests {
    private static let appID = "com.example.CameraAttachment"

    @Test("A restarted daemon restores the saved source and re-attaches to the hook still loaded")
    func restoresSavedSourceAfterDaemonRestart() async throws {
        try await withRuntimeFixture(namespace: .iOSSimulator) { fixture in
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("trail-camera-restore-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let live = CameraLiveProcesses([4_242])
            let selection = try CameraSourceSelection(
                source: CameraSource(kind: .image, path: root.appendingPathComponent("a.png").path),
                applicationID: Self.appID
            )
            let first = try Self.makeToolbox(fixture: fixture, root: root, live: live)
            try await fixture.runtime.withSession(deviceID: fixture.deviceID, owner: fixture.owner) { access in
                let set = try await first.toolbox.setCameraSource(selection, using: access)
                #expect(set.report.current.state == .pending)
                try Self.writeHandshake(access: access, configuration: first.configuration, pid: 4_242)
                #expect(try await first.toolbox.confirmCameraActive(using: access).confirmed)
            }
            let store = IOSSimulatorCameraSelectionStore(configuration: first.configuration)
            #expect(try store.load(for: fixture.deviceID) == selection)

            // New daemon: empty registry, empty hook coordinator, the app still runs with the hook.
            let second = try Self.makeToolbox(fixture: fixture, root: root, live: live)
            try await fixture.runtime.withSession(deviceID: fixture.deviceID, owner: fixture.owner) { access in
                let health = try await second.toolbox.cameraRuntimeHealth(using: access)
                #expect(health.runtime.state == .active)
                #expect(health.runtime.activeSource == selection.source)
                #expect(health.runtime.applicationID == Self.appID)
                #expect(health.runtime.processID == 4_242)
                #expect(health.healthy)
            }

            // Another daemon, but the app was relaunched without the hook (its old pid is gone).
            live.set([])
            let third = try Self.makeToolbox(fixture: fixture, root: root, live: live)
            try await fixture.runtime.withSession(deviceID: fixture.deviceID, owner: fixture.owner) { access in
                let health = try await third.toolbox.cameraRuntimeHealth(using: access)
                #expect(health.runtime.state == .pending)
                #expect(health.runtime.pendingSource == selection.source)
                #expect(health.runtime.activeSource == nil)
                #expect(health.runtime.processID == nil)
                #expect(health.runtime.diagnostic?.code == "ios_camera_app_relaunch_required")

                // Clearing forgets the intent for good.
                let cleared = try await third.toolbox.clearCamera(using: access)
                #expect(cleared.report.current.state == .off)
            }
            #expect(try store.load(for: fixture.deviceID) == nil)
            let fourth = try Self.makeToolbox(fixture: fixture, root: root, live: live)
            try await fixture.runtime.withSession(deviceID: fixture.deviceID, owner: fixture.owner) { access in
                let health = try await fourth.toolbox.cameraRuntimeHealth(using: access)
                #expect(health.runtime.state == .off)
            }
        }
    }

    @Test("An app relaunched outside Trail or another target app drops back to pending, pushed")
    func appProcessChangeDropsActiveAndIsPushed() async throws {
        try await withRuntimeFixture(namespace: .iOSSimulator) { fixture in
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("trail-camera-attachment-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let live = CameraLiveProcesses([4_242])
            let watcher = CameraTestExitWatcher()
            let built = try Self.makeToolbox(fixture: fixture, root: root, live: live, watcher: watcher)
            let source = try CameraSource(kind: .image, path: root.appendingPathComponent("a.png").path)
            let selection = try CameraSourceSelection(source: source, applicationID: Self.appID)

            try await fixture.runtime.withSession(deviceID: fixture.deviceID, owner: fixture.owner) { access in
                _ = try await built.toolbox.setCameraSource(selection, using: access)
                try Self.writeHandshake(access: access, configuration: built.configuration, pid: 4_242)
                let confirmed = try await built.toolbox.confirmCameraActive(using: access)
                #expect(confirmed.confirmed)
                #expect(confirmed.runtime.state == .active)
                #expect(watcher.isWatching(4_242))

                var changes = try await built.toolbox.observeCameraHealthChanges(using: access)
                    .makeAsyncIterator()
                // `simctl launch` replaces the process: the proven pid exits, the new one has no hook.
                live.set([])
                watcher.exit(4_242)
                let change = try #require(await changes.next())
                #expect(change.runtime.state == .pending)
                #expect(change.runtime.activeSource == nil)
                #expect(change.runtime.processID == nil)
                #expect(change.runtime.pendingSource == source)
                #expect(change.runtime.diagnostic?.code == "ios_camera_app_relaunch_required")
                #expect(!change.healthy)

                // Reopened by Trail: the hook writes a handshake for the new process.
                live.set([5_151])
                try Self.writeHandshake(access: access, configuration: built.configuration, pid: 5_151)
                let again = try await built.toolbox.confirmCameraActive(using: access)
                #expect(again.runtime.state == .active)
                #expect(again.runtime.processID == 5_151)

                // Another target app: the old app's handshake proves nothing for it.
                let other = try CameraSourceSelection(source: source, applicationID: "com.example.Other")
                let switched = try await built.toolbox.setCameraSource(other, using: access)
                #expect(switched.report.current.state == .pending)
                #expect(switched.report.current.applicationID == "com.example.Other")
                #expect(switched.report.current.processID == nil)
                #expect(
                    switched.report.current.diagnostic?.code == "ios_camera_app_relaunch_required"
                )
                _ = try await built.toolbox.clearCamera(using: access)
            }
        }
    }

    @Test("Demand-driven capture state follows camera-capture.json and starts/stops the live producer")
    func demandDrivenCaptureStateFollowsHookFile() async throws {
        try await withRuntimeFixture(namespace: .iOSSimulator) { fixture in
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("trail-camera-demand-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let live = CameraLiveProcesses([4_242])
            let counter = CameraProducerStartCounter()
            let configuration = IOSSimulatorConfiguration(
                dataDirectory: root
            )
            let executor = RecordingCommandExecutor()
            let hooks = IOSSimulatorHooksCoordinator(
                configuration: configuration,
                commandExecutor: executor,
                resolveDylib: { root.appendingPathComponent("TrailHooks.dylib") },
                processIsAlive: { processID, _ in live.contains(processID) }
            )
            let provider = IOSSimulatorToolsProvider(
                configuration: configuration,
                commandExecutor: executor,
                logFollower: SubprocessIOSSimulatorLogFollower(),
                hooksCoordinator: hooks,
                cameraRuntimeFactory: { _ in
                    IOSSimulatorCameraRuntime { _, _, _ in
                        CameraCountingProducer(counter: counter)
                    }
                }
            )
            let toolbox = try TrailToolbox(providers: [provider])
            let source = try CameraSource(kind: .webcam, webcamID: "builtin")
            let selection = try CameraSourceSelection(source: source, applicationID: Self.appID)

            try await fixture.runtime.withSession(deviceID: fixture.deviceID, owner: fixture.owner) { access in
                let set = try await toolbox.setCameraSource(selection, using: access)
                #expect(set.report.current.state == .pending)
                #expect(set.report.current.captureState == nil)
                #expect(counter.snapshot() == .init(starts: 0, stops: 0))

                // App launches with the hook loaded, but has not opened the camera yet.
                try Self.writeHandshake(access: access, configuration: configuration, pid: 4_242)
                let waiting = try await toolbox.cameraRuntimeHealth(using: access)
                #expect(waiting.healthy)
                #expect(waiting.runtime.state == .active)
                #expect(waiting.runtime.captureState == .waiting)
                #expect(counter.snapshot() == .init(starts: 0, stops: 0))

                // App calls startRunning(): producer starts immediately and captureState becomes streaming.
                try Self.writeCaptureState(
                    access: access,
                    configuration: configuration,
                    pid: 4_242,
                    activeSessions: 1,
                    hasCaptured: true
                )
                let streaming = try await toolbox.cameraRuntimeHealth(using: access)
                #expect(streaming.healthy)
                #expect(streaming.runtime.state == .active)
                #expect(streaming.runtime.captureState == .streaming)
                #expect(counter.snapshot() == .init(starts: 1, stops: 0))

                // App calls stopRunning(): producer stops and captureState becomes closed.
                try Self.writeCaptureState(
                    access: access,
                    configuration: configuration,
                    pid: 4_242,
                    activeSessions: 0,
                    hasCaptured: true
                )
                let closed = try await toolbox.cameraRuntimeHealth(using: access)
                #expect(closed.healthy)
                #expect(closed.runtime.state == .active)
                #expect(closed.runtime.captureState == .closed)
                #expect(counter.snapshot() == .init(starts: 1, stops: 1))

                _ = try await toolbox.clearCamera(using: access)
            }
        }
    }

    private static func writeCaptureState(
        access: DeviceSessionAccess,
        configuration: IOSSimulatorConfiguration,
        pid: Int,
        activeSessions: Int,
        hasCaptured: Bool
    ) throws {
        let paths = IOSSimulatorHooksPaths(
            configuration: configuration,
            nativeIdentifier: access.deviceID.nativeIdentifier
        )
        try Data(
            (
                "{\"bundleId\":\"\(appID)\",\"pid\":\(pid),"
                    + "\"activeSessions\":\(activeSessions),\"hasCaptured\":\(hasCaptured)}"
            ).utf8
        ).write(to: paths.cameraCaptureState, options: .atomic)
    }

    private struct Built {
        let toolbox: TrailToolbox
        let configuration: IOSSimulatorConfiguration
    }

    private static func makeToolbox(
        fixture: RuntimeFixture,
        root: URL,
        live: CameraLiveProcesses,
        watcher: CameraTestExitWatcher = CameraTestExitWatcher()
    ) throws -> Built {
        let configuration = IOSSimulatorConfiguration(
            dataDirectory: root
        )
        let executor = RecordingCommandExecutor()
        let hooks = IOSSimulatorHooksCoordinator(
            configuration: configuration,
            commandExecutor: executor,
            resolveDylib: { root.appendingPathComponent("TrailHooks.dylib") },
            processIsAlive: { processID, _ in live.contains(processID) }
        )
        let provider = IOSSimulatorToolsProvider(
            configuration: configuration,
            commandExecutor: executor,
            logFollower: SubprocessIOSSimulatorLogFollower(),
            hooksCoordinator: hooks,
            cameraRuntimeFactory: { _ in
                IOSSimulatorCameraRuntime { _, geometry, arena in
                    CameraProviderTestProducer(geometry: geometry, arena: arena)
                }
            },
            cameraProcessExitWatcher: watcher
        )
        return Built(toolbox: try TrailToolbox(providers: [provider]), configuration: configuration)
    }

    private static func writeHandshake(
        access: DeviceSessionAccess,
        configuration: IOSSimulatorConfiguration,
        pid: Int
    ) throws {
        let paths = IOSSimulatorHooksPaths(
            configuration: configuration,
            nativeIdentifier: access.deviceID.nativeIdentifier
        )
        try Data(
            (
                "{\"bundleId\":\"\(appID)\",\"pid\":\(pid),"
                    + "\"sessionId\":\"\(access.sessionID)\",\"generation\":\(access.generation)}"
            ).utf8
        ).write(to: paths.cameraHandshake)
    }
}

private final class CameraLiveProcesses: Sendable {
    private let processes: Mutex<Set<Int>>

    init(_ initial: Set<Int>) { processes = Mutex(initial) }

    func set(_ new: Set<Int>) { processes.withLock { $0 = new } }

    func contains(_ pid: Int) -> Bool { processes.withLock { $0.contains(pid) } }
}

private final class CameraTestExitWatcher: IOSCameraProcessExitWatching, Sendable {
    private struct Handle: IOSCameraProcessExitWatch {
        func cancel() {}
    }

    private let handlers = Mutex<[Int: @Sendable () -> Void]>([:])

    func watch(processID: Int, onExit: @escaping @Sendable () -> Void) -> any IOSCameraProcessExitWatch {
        handlers.withLock { $0[processID] = onExit }
        return Handle()
    }

    func isWatching(_ pid: Int) -> Bool { handlers.withLock { $0[pid] != nil } }

    func exit(_ pid: Int) {
        let handler = handlers.withLock { $0.removeValue(forKey: pid) }
        handler?()
    }
}

private final class CameraProducerStartCounter: Sendable {
    struct Counts: Equatable, Sendable {
        var starts = 0
        var stops = 0
    }

    private let counts = Mutex(Counts())

    func recordStart() { counts.withLock { $0.starts += 1 } }
    func recordStop() { counts.withLock { $0.stops += 1 } }
    func snapshot() -> Counts { counts.withLock { $0 } }
}

private actor CameraCountingProducer: CameraFrameProducing {
    private let counter: CameraProducerStartCounter
    private var state: CameraProducerHealth = .idle

    init(counter: CameraProducerStartCounter) {
        self.counter = counter
    }

    func prepare() async throws {}

    func start() async throws {
        counter.recordStart()
        state = .running(lastFrameAt: .now)
    }

    func stop() async {
        if case .running = state {
            counter.recordStop()
        }
        state = .idle
    }

    func health() -> CameraProducerHealth { state }
}
