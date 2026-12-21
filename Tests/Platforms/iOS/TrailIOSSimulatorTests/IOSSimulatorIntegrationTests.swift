import Foundation
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailIOSSimulator

extension Tag {
    @Tag static var live: Self
}

// The integration workflow creates its own Simulator. Local runs must claim a Simulator
// explicitly before the reboot test can manage its lifecycle.
private func ownsSelectedSimulator(_ environment: [String: String]) -> Bool {
    environment["GITHUB_ACTIONS"] == "true" || environment["TRAIL_IOS_INTEGRATION_DEVICE_OWNED"] == "1"
}

// The nightly run sets TRAIL_IOS_INTEGRATION_SKIP_REBOOT=1: shutting a Simulator down and booting it again
// while Sessions are open leaves CoreSimulator unresponsive on the hosted runner. Local runs keep the test.
private func rebootTestEnabled(_ environment: [String: String]) -> Bool {
    ownsSelectedSimulator(environment) && environment["TRAIL_IOS_INTEGRATION_SKIP_REBOOT"] != "1"
}

@Suite(
    "iOS Simulator integration", .serialized, .tags(.live),
    .enabled(if: ProcessInfo.processInfo.environment["TRAIL_RUN_IOS_INTEGRATION"] == "1")
)
struct IOSSimulatorIntegrationTests {
    @Test("Real adapter passes the shared Session lifecycle")
    func realConformance() async throws {
        let environment = ProcessInfo.processInfo.environment

        let testHome = FileManager.default.temporaryDirectory.appendingPathComponent(
            "trail-ios-integration-\(UUID().uuidString.lowercased())",
            isDirectory: true
        )
        defer {
            if FileManager.default.fileExists(atPath: testHome.path) {
                do {
                    try FileManager.default.removeItem(at: testHome)
                } catch {
                    Issue.record("Could not remove the Session integration directory: \(error)")
                }
            }
        }
        let configuration = IOSSimulatorConfiguration(
            dataDirectory: testHome
        )
        let adapter = IOSSimulatorAdapter(configuration: configuration)
        let discovered = try await Self.reportingDetails { try await adapter.discoverDevices() }
        let started = discovered.filter { $0.observedState == .started }
        let device: DeviceDescriptor
        if let explicit = environment["TRAIL_IOS_INTEGRATION_DEVICE"],
           let explicitID = DeviceID(rawValue: explicit)
        {
            device = try #require(started.first(where: { $0.deviceID == explicitID }))
        } else {
            #expect(started.count == 1, "Set TRAIL_IOS_INTEGRATION_DEVICE when multiple Simulators are booted")
            device = try #require(started.first)
        }

        let runtime = try RuntimeCoordinator(
            daemonBootID: "ios-integration-\(UUID().uuidString.lowercased())",
            adapters: [adapter]
        )
        do {
            let result = try await Self.reportingDetails {
                try await RuntimeConformanceHarness.exerciseSharedLifecycle(
                    runtime: runtime,
                    deviceID: device.deviceID
                )
            }
            #expect(result.firstSessionID == result.secondSessionID)
            #expect(result.finalSnapshots.first?.refcount == 0)
            let shutdown = await runtime.shutdown()
            #expect(shutdown.cleanupFailures.isEmpty)
        } catch {
            _ = await runtime.shutdown()
            throw error
        }
    }

    @Test(
        "Real adapter captures Screen, PNG, and app-scoped perception without app lifecycle",
        .enabled(if: ProcessInfo.processInfo.environment["TRAIL_IOS_INTEGRATION_APP"]?.isEmpty == false)
    )
    func realOutputConformance() async throws {
        let environment = ProcessInfo.processInfo.environment
        let applicationID = try #require(environment["TRAIL_IOS_INTEGRATION_APP"])

        let testHome = FileManager.default.temporaryDirectory.appendingPathComponent(
            "trail-ios-output-integration-\(UUID().uuidString.lowercased())",
            isDirectory: true
        )
        defer {
            if FileManager.default.fileExists(atPath: testHome.path) {
                do {
                    try FileManager.default.removeItem(at: testHome)
                } catch {
                    Issue.record("Could not remove the Output integration directory: \(error)")
                }
            }
        }
        let configuration = IOSSimulatorConfiguration(
            dataDirectory: testHome
        )
        let adapter = IOSSimulatorAdapter(configuration: configuration)
        let started = try await adapter.discoverDevices().filter {
            $0.observedState == .started
        }
        let device: DeviceDescriptor
        if let explicit = environment["TRAIL_IOS_INTEGRATION_DEVICE"],
           let explicitID = DeviceID(rawValue: explicit)
        {
            device = try #require(started.first(where: { $0.deviceID == explicitID }))
        } else {
            #expect(
                started.count == 1,
                "Set TRAIL_IOS_INTEGRATION_DEVICE when multiple Simulators are booted"
            )
            device = try #require(started.first)
        }

        let runtime = try RuntimeCoordinator(
            daemonBootID: "ios-output-integration-\(UUID().uuidString.lowercased())",
            adapters: [adapter]
        )
        do {
            let result = try await RuntimeConformanceHarness.exerciseOutputSlice(
                runtime: runtime,
                deviceID: device.deviceID,
                applicationID: applicationID
            )
            #expect(!result.screenshot.png.isEmpty)
            #expect(result.screenshot.geometry.pixelSize != nil)
            #expect(result.perception.applicationID == applicationID)
            #expect(!result.perception.elements.isEmpty)
            #expect(result.perception.elements.first?.parentElementID == nil)
            #expect(result.finalSnapshots.first?.refcount == 0)
            #expect(result.finalSnapshots.first?.owners.isEmpty == true)

            let shutdown = await runtime.shutdown()
            #expect(shutdown.cleanupFailures.isEmpty)
            #expect(await runtime.sessionSnapshots().isEmpty)
        } catch {
            _ = await runtime.shutdown()
            throw error
        }
    }

    @Test(
        "Application lifecycle, deep link, install, and uninstall share one real Session",
        .enabled(if: ProcessInfo.processInfo.environment[
            "TRAIL_IOS_INTEGRATION_APP_ARTIFACT"
        ]?.isEmpty == false)
    )
    func realApplicationLifecycleConformance() async throws {
        let environment = ProcessInfo.processInfo.environment

        let artifactPath = try #require(
            environment["TRAIL_IOS_INTEGRATION_APP_ARTIFACT"],
            "Set TRAIL_IOS_INTEGRATION_APP_ARTIFACT to the native sample .app bundle"
        )
        let artifactURL = URL(fileURLWithPath: artifactPath, isDirectory: true)
        let applicationID = "com.trail.sample.nativeios"
        let testHome = FileManager.default.temporaryDirectory.appendingPathComponent(
            "trail-ios-application-integration-\(UUID().uuidString.lowercased())",
            isDirectory: true
        )
        defer {
            if FileManager.default.fileExists(atPath: testHome.path) {
                do {
                    try FileManager.default.removeItem(at: testHome)
                } catch {
                    Issue.record("Could not remove the iOS Application integration directory: \(error)")
                }
            }
        }

        let configuration = IOSSimulatorConfiguration(
            dataDirectory: testHome
        )
        let adapter = IOSSimulatorAdapter(configuration: configuration)
        let started = try await adapter.discoverDevices().filter {
            $0.observedState == .started
        }
        let device = try Self.selectStartedDevice(started, environment: environment)
        let runtime = try RuntimeCoordinator(
            daemonBootID: "ios-application-integration-\(UUID().uuidString.lowercased())",
            adapters: [adapter]
        )
        var handle: SessionHandle?
        var applicationInstalled = true

        do {
            let acquired = try await runtime.openSession(
                deviceID: device.deviceID,
                owner: try SessionOwnerRequest(
                    clientKind: .test,
                    clientInstanceID: "ios-application-integration",
                    operation: "conformance.ios-application",
                    correlationID: "ios-application-integration"
                )
            )
            handle = acquired
            let access = acquired.access
            var receipts: [ApplicationOperationReceipt] = []

            receipts.append(try await access.installApplication(at: artifactURL))
            let installed = try await access.listApplications()
            #expect(installed.applications.contains { $0.applicationID == applicationID })

            receipts.append(try await access.selectApplication(applicationID))
            receipts.append(try await access.launchApplication(
                options: ApplicationLaunchOptions(relaunch: true)
            ))
            _ = try await Self.awaitApplicationSnapshot(
                access,
                applicationID: applicationID
            ) { !$0.elements.isEmpty }

            _ = try await access.performInput(InputActionRequest(
                actionID: UUID().uuidString.lowercased(),
                action: .physical(.home),
                completion: .dispatch
            ))
            receipts.append(try await access.activateApplication())
            _ = try await Self.awaitApplicationSnapshot(
                access,
                applicationID: applicationID
            ) { !$0.elements.isEmpty }

            receipts.append(try await access.terminateApplication())
            receipts.append(try await access.resetApplication())
            _ = try await Self.awaitApplicationSnapshot(
                access,
                applicationID: applicationID
            ) { !$0.elements.isEmpty }

            let deepLink = try #require(URL(
                string: "trail-native-ios://fixtures/deep-link?value=TRAIL-DEEP-LINK-V1"
            ))
            receipts.append(try await access.openURL(deepLink))
            _ = try await Self.awaitApplicationSnapshot(
                access,
                applicationID: applicationID
            ) { snapshot in
                snapshot.containsText("TRAIL-DEEP-LINK-V1")
                    && snapshot.containsIdentifier("deep-link.destination")
            }

            receipts.append(try await access.uninstallApplication(applicationID))
            applicationInstalled = false
            let uninstalled = try await access.listApplications()
            #expect(!uninstalled.applications.contains { $0.applicationID == applicationID })
            #expect(uninstalled.selectedApplicationID == nil)

            receipts.append(try await access.installApplication(at: artifactURL))
            applicationInstalled = true
            let reinstalled = try await access.listApplications()
            #expect(reinstalled.applications.contains { $0.applicationID == applicationID })

            #expect(receipts.map(\.operation) == [
                .install, .select, .launch, .activate, .terminate, .reset, .openURL,
                .uninstall, .install,
            ])
            #expect(zip(receipts, receipts.dropFirst()).allSatisfy { $0.sequence < $1.sequence })
            #expect(Set(receipts.map(\.sessionID)) == [access.sessionID])
            #expect(Set(receipts.map(\.generation)) == [access.generation])

            await acquired.close()
            handle = nil
            let idle = try #require((await runtime.sessionSnapshots()).first)
            #expect(idle.refcount == 0)
            #expect(idle.owners.isEmpty)
            #expect(idle.claims.isEmpty)

            let shutdown = await runtime.shutdown()
            #expect(shutdown.cleanupFailures.isEmpty)
            #expect(await runtime.sessionSnapshots().isEmpty)
        } catch {
            if !applicationInstalled, let handle {
                do {
                    _ = try await handle.access.installApplication(at: artifactURL)
                } catch {
                    Issue.record("Could not restore the iOS sample application: \(error)")
                }
            }
            if let handle { await handle.close() }
            _ = await runtime.shutdown()
            throw error
        }
    }

    @Test(
        "Finite input actions mutate the native sample through one real Session",
        .enabled(if: ProcessInfo.processInfo.environment[
            "TRAIL_IOS_INTEGRATION_APP_ARTIFACT"
        ]?.isEmpty == false)
    )
    func realInputConformance() async throws {
        let environment = ProcessInfo.processInfo.environment

        let artifactPath = try #require(
            environment["TRAIL_IOS_INTEGRATION_APP_ARTIFACT"],
            "Set TRAIL_IOS_INTEGRATION_APP_ARTIFACT to the native sample .app bundle"
        )
        let artifactURL = URL(fileURLWithPath: artifactPath, isDirectory: true)
        let applicationID = "com.trail.sample.nativeios"
        let testHome = FileManager.default.temporaryDirectory.appendingPathComponent(
            "trail-ios-input-integration-\(UUID().uuidString.lowercased())",
            isDirectory: true
        )
        defer {
            if FileManager.default.fileExists(atPath: testHome.path) {
                do {
                    try FileManager.default.removeItem(at: testHome)
                } catch {
                    Issue.record("Could not remove the iOS Input integration directory: \(error)")
                }
            }
        }

        let configuration = IOSSimulatorConfiguration(
            dataDirectory: testHome
        )
        let adapter = IOSSimulatorAdapter(configuration: configuration)
        let started = try await adapter.discoverDevices().filter {
            $0.observedState == .started
        }
        let device = try Self.selectStartedDevice(started, environment: environment)
        let runtime = try RuntimeCoordinator(
            daemonBootID: "ios-input-integration-\(UUID().uuidString.lowercased())",
            adapters: [adapter]
        )
        var handle: SessionHandle?

        do {
            let acquired = try await runtime.openSession(
                deviceID: device.deviceID,
                owner: try SessionOwnerRequest(
                    clientKind: .test,
                    clientInstanceID: "ios-input-integration",
                    operation: "conformance.ios-input",
                    correlationID: "ios-input-integration"
                )
            )
            handle = acquired
            let access = acquired.access
            var receipts: [ActionReceipt] = []

            _ = try await access.installApplication(at: artifactURL)
            _ = try await access.selectApplication(applicationID)
            _ = try await access.resetApplication()
            _ = try await Self.awaitApplicationSnapshot(
                access,
                applicationID: applicationID
            ) { $0.containsIdentifier("journeys.screen") }

            let application = try ApplicationTarget(identifier: applicationID)
            receipts.append(try await Self.perform(access, .element(.tap(
                application: application,
                query: try ElementQuery(accessibilityIdentifier: "input-actions.entry")
            ))))
            let inputSnapshot = try await Self.awaitApplicationSnapshot(
                access,
                applicationID: applicationID
            ) { snapshot in
                snapshot.containsIdentifier("input-actions.tap")
                    && snapshot.containsIdentifier("input-actions.double-tap")
                    && snapshot.containsIdentifier("input-actions.long-press")
            }

            receipts.append(try await Self.perform(access, .physical(.tap(
                point: try Self.point(of: "input-actions.tap", in: inputSnapshot)
            ))))
            _ = try await Self.awaitElementText(
                access,
                applicationID: applicationID,
                identifier: "input-actions.tap-count",
                containing: "1"
            )

            let afterTap = try await access.capturePerceptionSnapshot(
                try PerceptionRequest(applicationID: applicationID)
            )
            receipts.append(try await Self.perform(access, .physical(.doubleTap(
                point: try Self.point(of: "input-actions.double-tap", in: afterTap)
            ))))
            _ = try await Self.awaitElementText(
                access,
                applicationID: applicationID,
                identifier: "input-actions.double-tap-count",
                containing: "1"
            )

            let afterDoubleTap = try await access.capturePerceptionSnapshot(
                try PerceptionRequest(applicationID: applicationID)
            )
            receipts.append(try await Self.perform(access, .physical(.longPress(
                point: try Self.point(of: "input-actions.long-press", in: afterDoubleTap),
                duration: try InputDuration(milliseconds: 900)
            ))))
            _ = try await Self.awaitElementText(
                access,
                applicationID: applicationID,
                identifier: "input-actions.long-press-count",
                containing: "1"
            )

            receipts.append(try await Self.perform(
                access,
                .physical(.back(bestEffort: true))
            ))
            _ = try await Self.awaitApplicationSnapshot(
                access,
                applicationID: applicationID
            ) { $0.containsIdentifier("journeys.screen") }

            receipts.append(try await Self.perform(access, .element(.tap(
                application: application,
                query: try ElementQuery(accessibilityIdentifier: "form-focus.entry")
            ))))
            _ = try await Self.awaitApplicationSnapshot(
                access,
                applicationID: applicationID
            ) { $0.containsIdentifier("form-focus.name") }
            receipts.append(try await Self.perform(access, .element(.tap(
                application: application,
                query: try ElementQuery(accessibilityIdentifier: "form-focus.name")
            ))))
            receipts.append(try await Self.perform(
                access,
                .physical(.typeFocused(text: "Trail Runtime"))
            ))
            receipts.append(try await Self.perform(
                access,
                .physical(.pressKey(.return))
            ))
            _ = try await Self.awaitApplicationSnapshot(
                access,
                applicationID: applicationID
            ) { $0.containsText("Trail Runtime") }

            receipts.append(try await Self.perform(access, .element(.tap(
                application: application,
                query: try ElementQuery(value: "Journeys", role: .button, index: 0)
            ))))
            _ = try await Self.awaitApplicationSnapshot(
                access,
                applicationID: applicationID
            ) { $0.containsIdentifier("journeys.screen") }
            receipts.append(try await Self.perform(access, .element(.tap(
                application: application,
                query: try ElementQuery(accessibilityIdentifier: "list-scroll.entry")
            ))))
            let listBaseline = try await Self.awaitApplicationSnapshot(
                access,
                applicationID: applicationID
            ) { !$0.visibleListItemIDs.isEmpty }
            let baselineMaximum = try #require(listBaseline.visibleListItemIDs.max())

            receipts.append(try await Self.perform(access, .physical(.swipe(
                from: try NormalizedPoint(x: 0.5, y: 0.78),
                to: try NormalizedPoint(x: 0.5, y: 0.28),
                duration: try InputDuration(milliseconds: 350)
            ))))
            let afterSwipe = try await Self.awaitApplicationSnapshot(
                access,
                applicationID: applicationID
            ) { snapshot in
                (snapshot.visibleListItemIDs.max() ?? 0) > baselineMaximum
            }
            let swipeMaximum = try #require(afterSwipe.visibleListItemIDs.max())

            receipts.append(try await Self.perform(access, .physical(.drag(
                from: try NormalizedPoint(x: 0.5, y: 0.78),
                to: try NormalizedPoint(x: 0.5, y: 0.24),
                holdDuration: try InputDuration(milliseconds: 80),
                moveDuration: try InputDuration(milliseconds: 450)
            ))))
            _ = try await Self.awaitApplicationSnapshot(
                access,
                applicationID: applicationID
            ) { snapshot in
                (snapshot.visibleListItemIDs.max() ?? 0) > swipeMaximum
            }

            let screenshot = try await access.captureScreenshot()
            #expect(!screenshot.png.isEmpty)
            #expect(screenshot.geometry.pixelSize != nil)

            receipts.append(try await Self.perform(access, .physical(.home)))
            _ = try await access.activateApplication()
            _ = try await Self.awaitApplicationSnapshot(
                access,
                applicationID: applicationID
            ) { !$0.elements.isEmpty }
            receipts.append(try await Self.perform(access, .physical(.appSwitcher)))
            _ = try await access.activateApplication()
            receipts.append(try await Self.perform(access, .physical(.shake)))

            #expect(receipts.allSatisfy { $0.outcome == .performed })
            #expect(Set(receipts.map(\.sessionID)) == [access.sessionID])
            #expect(Set(receipts.map(\.generation)) == [access.generation])
            #expect(zip(receipts, receipts.dropFirst()).allSatisfy { $0.sequence < $1.sequence })

            await acquired.close()
            handle = nil
            let idle = try #require((await runtime.sessionSnapshots()).first)
            #expect(idle.refcount == 0)
            #expect(idle.owners.isEmpty)
            #expect(idle.claims.isEmpty)

            let shutdown = await runtime.shutdown()
            #expect(shutdown.cleanupFailures.isEmpty)
            #expect(await runtime.sessionSnapshots().isEmpty)
        } catch {
            if let handle { await handle.close() }
            _ = await runtime.shutdown()
            throw error
        }
    }

    @Test(
        "Interactive pointer streams down, moves, and up without waiting for mouse-up",
        .enabled(if: ProcessInfo.processInfo.environment[
            "TRAIL_IOS_INTEGRATION_APP_ARTIFACT"
        ]?.isEmpty == false)
    )
    func realInteractivePointerConformance() async throws {
        let environment = ProcessInfo.processInfo.environment

        let artifactPath = try #require(
            environment["TRAIL_IOS_INTEGRATION_APP_ARTIFACT"],
            "Set TRAIL_IOS_INTEGRATION_APP_ARTIFACT to the native sample .app bundle"
        )
        let artifactURL = URL(fileURLWithPath: artifactPath, isDirectory: true)
        let applicationID = "com.trail.sample.nativeios"
        let testHome = FileManager.default.temporaryDirectory.appendingPathComponent(
            "trail-ios-pointer-integration-\(UUID().uuidString.lowercased())",
            isDirectory: true
        )
        defer {
            if FileManager.default.fileExists(atPath: testHome.path) {
                do {
                    try FileManager.default.removeItem(at: testHome)
                } catch {
                    Issue.record("Could not remove the iOS pointer integration directory: \(error)")
                }
            }
        }

        let configuration = IOSSimulatorConfiguration(
            dataDirectory: testHome
        )
        let adapter = IOSSimulatorAdapter(configuration: configuration)
        let started = try await adapter.discoverDevices().filter {
            $0.observedState == .started
        }
        let device = try Self.selectStartedDevice(started, environment: environment)
        let runtime = try RuntimeCoordinator(
            daemonBootID: "ios-pointer-integration-\(UUID().uuidString.lowercased())",
            adapters: [adapter]
        )
        var handle: SessionHandle?

        do {
            let acquired = try await runtime.openSession(
                deviceID: device.deviceID,
                owner: try SessionOwnerRequest(
                    clientKind: .test,
                    clientInstanceID: "ios-pointer-integration",
                    operation: "conformance.ios-interactive-pointer",
                    correlationID: "ios-pointer-integration"
                )
            )
            handle = acquired
            let access = acquired.access

            _ = try await access.installApplication(at: artifactURL)
            _ = try await access.selectApplication(applicationID)
            _ = try await access.resetApplication()
            _ = try await Self.awaitApplicationSnapshot(
                access,
                applicationID: applicationID
            ) { $0.containsIdentifier("journeys.screen") }

            let application = try ApplicationTarget(identifier: applicationID)
            _ = try await Self.perform(access, .element(.tap(
                application: application,
                query: try ElementQuery(accessibilityIdentifier: "list-scroll.entry")
            )))
            let baseline = try await Self.awaitApplicationSnapshot(
                access,
                applicationID: applicationID
            ) { !$0.visibleListItemIDs.isEmpty }
            let baselineMaximum = try #require(baseline.visibleListItemIDs.max())

            let dragID = "ios-pointer-drag-\(UUID().uuidString.lowercased())"
            try await access.performInteractivePointer(try InteractivePointerEvent(
                gestureID: dragID,
                sequence: 1,
                phase: .began,
                point: NormalizedPoint(x: 0.5, y: 0.78)
            ))
            for step in 1...10 {
                let progress = Double(step) / 10
                let y = 0.78 + (0.30 - 0.78) * progress
                try await access.performInteractivePointer(try InteractivePointerEvent(
                    gestureID: dragID,
                    sequence: UInt64(step + 1),
                    phase: .moved,
                    point: NormalizedPoint(x: 0.5, y: y)
                ))
                try await ContinuousClock().sleep(for: .milliseconds(16))
            }
            try await access.performInteractivePointer(try InteractivePointerEvent(
                gestureID: dragID,
                sequence: 12,
                phase: .ended,
                point: NormalizedPoint(x: 0.5, y: 0.25)
            ))

            let scrolled = try await Self.awaitApplicationSnapshot(
                access,
                applicationID: applicationID
            ) { snapshot in
                (snapshot.visibleListItemIDs.max() ?? 0) > baselineMaximum
            }
            #expect(!scrolled.visibleListItemIDs.isEmpty)

            _ = try await access.resetApplication()
            _ = try await Self.awaitApplicationSnapshot(
                access,
                applicationID: applicationID
            ) { $0.containsIdentifier("journeys.screen") }
            _ = try await Self.perform(access, .element(.tap(
                application: application,
                query: try ElementQuery(accessibilityIdentifier: "list-scroll.entry")
            )))
            let settled = try await Self.awaitApplicationSnapshot(
                access,
                applicationID: applicationID
            ) { !$0.visibleListItemIDs.isEmpty }
            let (selectedItem, selectedPoint) = try Self.centerListItemTarget(in: settled)

            let tapID = "ios-pointer-tap-\(UUID().uuidString.lowercased())"
            try await access.performInteractivePointer(try InteractivePointerEvent(
                gestureID: tapID,
                sequence: 1,
                phase: .began,
                point: selectedPoint
            ))
            try await ContinuousClock().sleep(for: .milliseconds(110))
            try await access.performInteractivePointer(try InteractivePointerEvent(
                gestureID: tapID,
                sequence: 2,
                phase: .ended,
                point: selectedPoint
            ))
            _ = try await Self.awaitApplicationSnapshot(
                access,
                applicationID: applicationID
            ) { snapshot in
                snapshot.containsIdentifier("list-scroll.detail")
                    && snapshot.containsText("Item \(selectedItem)")
            }

            await acquired.close()
            handle = nil
            let idle = try #require((await runtime.sessionSnapshots()).first)
            #expect(idle.refcount == 0)
            #expect(idle.owners.isEmpty)
            #expect(idle.claims.isEmpty)

            let shutdown = await runtime.shutdown()
            #expect(shutdown.cleanupFailures.isEmpty)
            #expect(await runtime.sessionSnapshots().isEmpty)
        } catch {
            if let handle { await handle.close() }
            _ = await runtime.shutdown()
            throw error
        }
    }

    @Test(
        "A real Simulator reboot fences the old generation without being booted by Trail",
        .enabled(if: rebootTestEnabled(ProcessInfo.processInfo.environment))
    )
    func rebootFencesOldGeneration() async throws {
        let environment = ProcessInfo.processInfo.environment
        try #require(environment["TRAIL_RUN_IOS_INTEGRATION"] == "1" && ownsSelectedSimulator(environment))

        let explicitDevice = try #require(
            environment["TRAIL_IOS_INTEGRATION_DEVICE"],
            "A lifecycle-owning integration run requires TRAIL_IOS_INTEGRATION_DEVICE."
        )
        let deviceID = try #require(DeviceID(rawValue: explicitDevice))
        try #require(deviceID.namespace == .iOSSimulator)

        let testHome = FileManager.default.temporaryDirectory.appendingPathComponent(
            "trail-ios-reboot-integration-\(UUID().uuidString.lowercased())",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: testHome) }

        let configuration = IOSSimulatorConfiguration(
            dataDirectory: testHome
        )
        let executor = SubprocessCommandExecutor()
        let adapter = IOSSimulatorAdapter(
            configuration: configuration,
            commandExecutor: executor
        )
        let initialDevice = try await Self.waitForDevice(
            deviceID,
            state: .started,
            requiringBootIdentity: true,
            adapter: adapter,
            timeout: .seconds(30)
        )
        let initialBootIdentity = try #require(initialDevice.bootIdentity)
        let runtime = try RuntimeCoordinator(
            daemonBootID: "ios-reboot-integration-\(UUID().uuidString.lowercased())",
            adapters: [adapter]
        )

        var oldHandle: SessionHandle?
        var newHandle: SessionHandle?
        do {
            let acquiredOldHandle = try await runtime.openSession(
                deviceID: deviceID,
                owner: try Self.owner(operation: "reboot-old-generation")
            )
            oldHandle = acquiredOldHandle
            let oldSessionID = acquiredOldHandle.access.sessionID
            let oldGeneration = acquiredOldHandle.access.generation
            _ = try await acquiredOldHandle.access.ping()

            try await Self.runSimctl(
                ["shutdown", deviceID.nativeIdentifier],
                configuration: configuration,
                executor: executor,
                timeoutNanoseconds: Self.simulatorLifecycleBudgetNanoseconds
            )
            _ = try await Self.waitForDevice(
                deviceID,
                state: .stopped,
                adapter: adapter,
                timeout: Self.simulatorLifecycleBudget
            )

            let disconnectError = await Self.captureTrailError {
                _ = try await acquiredOldHandle.access.ping()
            }
            // The old Session finds its Simulator shut down: the device is not ready.
            #expect(disconnectError.code == .deviceNotReady, "\(disconnectError)")

            let fencedBeforeReboot = await Self.captureTrailError {
                _ = try await acquiredOldHandle.access.ping()
            }
            #expect(fencedBeforeReboot.code == .sessionStale)

            // Admission while the device is stopped is a stronger no-auto-boot proof than
            // discovery alone: the Runtime may recover/compose a Session, but it must fail
            // without starting the Simulator itself.
            do {
                let unexpected = try await runtime.openSession(
                    deviceID: deviceID,
                    owner: try Self.owner(operation: "reboot-stopped-admission")
                )
                await unexpected.close()
                Issue.record("Trail acquired a Session while the Simulator was stopped.")
            } catch let error as TrailError {
                #expect(
                    error.code == .deviceNotReady
                        || error.code == .deviceChanged
                        || error.code == .runnerUnavailable
                        || error.code == .timeout
                )
            }

            for observation in 0..<4 {
                let stillStopped = try await adapter.resolveDevice(deviceID)
                #expect(stillStopped.observedState == .stopped)
                #expect(stillStopped.bootIdentity == nil)
                if observation < 3 {
                    try await ContinuousClock().sleep(for: .milliseconds(250))
                }
            }

            let rebootedDevice = try await Self.bootOwnedSimulator(
                deviceID: deviceID,
                configuration: configuration,
                executor: executor,
                adapter: adapter,
                rejectAlreadyStarted: true
            )
            let rebootedBootIdentity = try #require(rebootedDevice.bootIdentity)
            #expect(rebootedBootIdentity != initialBootIdentity)

            let acquiredNewHandle = try await runtime.openSession(
                deviceID: deviceID,
                owner: try Self.owner(operation: "reboot-new-generation")
            )
            newHandle = acquiredNewHandle
            #expect(acquiredNewHandle.access.generation > oldGeneration)
            #expect(acquiredNewHandle.access.sessionID != oldSessionID)
            let newPing = try await acquiredNewHandle.access.ping()
            #expect(newPing.generation == acquiredNewHandle.access.generation)

            let oldGenerationRemainsFenced = await Self.captureTrailError {
                _ = try await acquiredOldHandle.access.ping()
            }
            #expect(oldGenerationRemainsFenced.code == .sessionStale)

            await acquiredOldHandle.close()
            oldHandle = nil
            await acquiredNewHandle.close()
            newHandle = nil

            let shutdown = await runtime.shutdown()
            #expect(shutdown.cleanupFailures.isEmpty)
        } catch {
            if let error = error as? TrailError {
                Issue.record("\(error) details: \(error.details.map { "\($0.key)=\($0.value)" })")
            }
            if let oldHandle { await oldHandle.close() }
            if let newHandle { await newHandle.close() }
            do {
                try await Self.ensureSimulatorIsBooted(
                    deviceID: deviceID,
                    configuration: configuration,
                    executor: executor,
                    adapter: adapter
                )
            } catch {
                Issue.record("Could not restore the lifecycle-owned Simulator before cleanup: \(error)")
            }
            let shutdown = await runtime.shutdown()
            if !shutdown.cleanupFailures.isEmpty {
                Issue.record("Runtime cleanup failed after reboot failure: \(shutdown.cleanupFailures)")
            }
            throw error
        }
    }

    private static func owner(operation: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "ios-reboot-integration",
            operation: operation,
            correlationID: "ios-reboot-\(UUID().uuidString.lowercased())"
        )
    }

    private static func selectStartedDevice(
        _ started: [DeviceDescriptor],
        environment: [String: String]
    ) throws -> DeviceDescriptor {
        if let explicit = environment["TRAIL_IOS_INTEGRATION_DEVICE"],
           let explicitID = DeviceID(rawValue: explicit)
        {
            return try #require(started.first(where: { $0.deviceID == explicitID }))
        }
        #expect(
            started.count == 1,
            "Set TRAIL_IOS_INTEGRATION_DEVICE when multiple Simulators are booted"
        )
        return try #require(started.first)
    }

    private static func awaitApplicationSnapshot(
        _ access: DeviceSessionAccess,
        applicationID: String,
        predicate: (PerceptionSnapshot) -> Bool
    ) async throws -> PerceptionSnapshot {
        let request = try PerceptionRequest(applicationID: applicationID)
        var latestError: TrailError?
        for attempt in 0..<20 {
            do {
                let snapshot = try await access.capturePerceptionSnapshot(request)
                if predicate(snapshot) { return snapshot }
            } catch let error as TrailError
                where error.code == .targetNotFound
                    || error.code == .applicationNotForeground
            {
                latestError = error
            }
            if attempt < 19 {
                try await ContinuousClock().sleep(for: .milliseconds(100))
            }
        }
        throw latestError ?? TrailError(
            code: .timeout,
            message: "The iOS application snapshot did not reach its expected state."
        )
    }

    private static func awaitElementText(
        _ access: DeviceSessionAccess,
        applicationID: String,
        identifier: String,
        containing expected: String
    ) async throws -> PerceptionSnapshot {
        try await awaitApplicationSnapshot(access, applicationID: applicationID) { snapshot in
            snapshot.text(of: identifier)?.contains(expected) == true
        }
    }

    private static func perform(
        _ access: DeviceSessionAccess,
        _ action: InputAction
    ) async throws -> ActionReceipt {
        try await access.performInput(InputActionRequest(
            actionID: UUID().uuidString.lowercased(),
            action: action,
            completion: .dispatch
        ))
    }

    private static func point(
        of identifier: String,
        in snapshot: PerceptionSnapshot
    ) throws -> NormalizedPoint {
        let element = try #require(snapshot.element(identifier))
        let frame = element.frameInScreenPoints
        let viewport = snapshot.geometry.viewportInScreenPoints
        return try NormalizedPoint(
            x: min(max((frame.x + frame.width / 2 - viewport.x) / viewport.width, 0), 1),
            y: min(max((frame.y + frame.height / 2 - viewport.y) / viewport.height, 0), 1)
        )
    }

    private static func centerListItemTarget(
        in snapshot: PerceptionSnapshot
    ) throws -> (itemID: Int, point: NormalizedPoint) {
        let viewport = snapshot.geometry.viewportInScreenPoints
        let targets = snapshot.elements.compactMap { element -> (Int, Double, Double)? in
            guard let identifier = element.accessibilityIdentifier,
                  let marker = identifier.range(of: "list-scroll.item.", options: .backwards),
                  let itemID = Int(identifier[marker.upperBound...])
            else { return nil }
            let frame = element.frameInScreenPoints
            let normalizedX = (frame.x + frame.width / 2 - viewport.x) / viewport.width
            let normalizedY = (frame.y + frame.height / 2 - viewport.y) / viewport.height
            guard (0.2 ... 0.8).contains(normalizedX), (0.25 ... 0.70).contains(normalizedY)
            else { return nil }
            return (itemID, normalizedX, normalizedY)
        }
        let target = try #require(targets.min { lhs, rhs in
            abs(lhs.2 - 0.5) < abs(rhs.2 - 0.5)
        })
        return (
            target.0,
            try NormalizedPoint(x: target.1, y: target.2)
        )
    }

    private static func waitForDevice(
        _ deviceID: DeviceID,
        state expectedState: DeviceObservedState,
        requiringBootIdentity: Bool = false,
        adapter: IOSSimulatorAdapter,
        timeout: Duration
    ) async throws -> DeviceDescriptor {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        var lastObserved: DeviceDescriptor?
        repeat {
            let device = try await adapter.resolveDevice(deviceID)
            lastObserved = device
            if device.observedState == expectedState,
               !requiringBootIdentity || device.bootIdentity != nil
            {
                return device
            }
            try await clock.sleep(for: .milliseconds(250))
        } while clock.now < deadline

        throw TrailError(
            code: .timeout,
            message: "The selected iOS Simulator did not reach \(expectedState.rawValue)"
                + (requiringBootIdentity ? " with a boot identity." : "."),
            details: [
                .init(key: "deviceId", value: deviceID.rawValue),
                .init(key: "expectedState", value: expectedState.rawValue),
                .init(
                    key: "observedState",
                    value: lastObserved?.observedState.rawValue ?? "unknown"
                ),
                .init(
                    key: "bootIdentity",
                    value: lastObserved?.bootIdentity == nil ? "unavailable" : "available"
                ),
            ]
        )
    }

    private static func runSimctl(
        _ arguments: [String],
        configuration: IOSSimulatorConfiguration,
        executor: SubprocessCommandExecutor,
        timeoutNanoseconds: UInt64
    ) async throws {
        let result = try await executor.run(
            SimulatorCommand(
                executable: configuration.xcrunPath,
                arguments: ["simctl"] + arguments
            ),
            timeoutNanoseconds: timeoutNanoseconds
        )
        guard result.termination.succeeded else {
            let commandName = arguments.first ?? "lifecycle"
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The external simctl \(commandName) command failed with \(String(describing: result.termination)).",
                details: [
                    .init(key: "command", value: (["simctl"] + arguments).joined(separator: " ")),
                    .init(key: "termination", value: String(describing: result.termination)),
                ]
            )
        }
    }

    /// A hosted runner can spend minutes on data migration after `simctl boot` returns, so every
    /// shutdown, boot and boot wait gets this budget.
    private static let simulatorLifecycleBudget: Duration = .seconds(180)
    private static let simulatorLifecycleBudgetNanoseconds: UInt64 = 180_000_000_000

    /// Blocks until the Simulator has finished booting, the same wait the workflow does. A
    /// nonzero exit is not an error here: the caller's device polling decides readiness.
    private static func waitForFullBoot(
        _ deviceID: DeviceID,
        configuration: IOSSimulatorConfiguration,
        executor: SubprocessCommandExecutor
    ) async throws {
        _ = try await executor.run(
            SimulatorCommand(
                executable: configuration.xcrunPath,
                arguments: ["simctl", "bootstatus", deviceID.nativeIdentifier, "-b"]
            ),
            timeoutNanoseconds: simulatorLifecycleBudgetNanoseconds
        )
    }

    private static func bootOwnedSimulator(
        deviceID: DeviceID,
        configuration: IOSSimulatorConfiguration,
        executor: SubprocessCommandExecutor,
        adapter: IOSSimulatorAdapter,
        rejectAlreadyStarted: Bool
    ) async throws -> DeviceDescriptor {
        let clock = ContinuousClock()
        // `bootstatus` may use the whole lifecycle budget; the rest covers the device list
        // catching up with the booted Simulator.
        let deadline = clock.now.advanced(by: Self.simulatorLifecycleBudget + .seconds(60))
        var lastTermination: SimulatorCommandTermination?
        var didIssueExternalBoot = false
        var lastObserved: DeviceDescriptor?

        if rejectAlreadyStarted {
            didIssueExternalBoot = true
            let boot = try await executor.run(
                SimulatorCommand(
                    executable: configuration.xcrunPath,
                    arguments: ["simctl", "boot", deviceID.nativeIdentifier]
                ),
                timeoutNanoseconds: Self.simulatorLifecycleBudgetNanoseconds
            )
            lastTermination = boot.termination
            try await waitForFullBoot(
                deviceID,
                configuration: configuration,
                executor: executor
            )
        }

        repeat {
            let current = try await adapter.resolveDevice(deviceID)
            lastObserved = current
            switch current.observedState {
            case .started:
                if rejectAlreadyStarted, !didIssueExternalBoot {
                    throw TrailError(
                        code: .deviceChanged,
                        message: "The lifecycle-owned Simulator started before an external boot command was issued."
                    )
                }
                if current.bootIdentity != nil { return current }
            case .stopped:
                didIssueExternalBoot = true
                let boot = try await executor.run(
                    SimulatorCommand(
                        executable: configuration.xcrunPath,
                        arguments: ["simctl", "boot", deviceID.nativeIdentifier]
                    ),
                    timeoutNanoseconds: Self.simulatorLifecycleBudgetNanoseconds
                )
                lastTermination = boot.termination
                try await waitForFullBoot(
                    deviceID,
                    configuration: configuration,
                    executor: executor
                )
            case .transitioning:
                break
            case .unknown, .unavailable:
                throw TrailError(
                    code: .deviceNotReady,
                    message: "The lifecycle-owned Simulator cannot be booted from its observed state."
                )
            }
            try await clock.sleep(for: .milliseconds(500))
        } while clock.now < deadline

        // The last boot wait can end after the deadline; observe the device once more.
        let final = try await adapter.resolveDevice(deviceID)
        lastObserved = final
        if final.observedState == .started, final.bootIdentity != nil { return final }

        throw TrailError(
            code: .timeout,
            message: "The externally booted Simulator did not become ready with a boot identity.",
            details: [
                .init(
                    key: "lastTermination",
                    value: lastTermination.map { String(describing: $0) } ?? "not-issued"
                ),
                .init(
                    key: "observedState",
                    value: lastObserved?.observedState.rawValue ?? "unknown"
                ),
            ]
        )
    }

    private static func ensureSimulatorIsBooted(
        deviceID: DeviceID,
        configuration: IOSSimulatorConfiguration,
        executor: SubprocessCommandExecutor,
        adapter: IOSSimulatorAdapter
    ) async throws {
        var current = try await adapter.resolveDevice(deviceID)
        if current.observedState == .started { return }
        if current.observedState == .transitioning {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: Self.simulatorLifecycleBudget)
            repeat {
                try await clock.sleep(for: .milliseconds(250))
                current = try await adapter.resolveDevice(deviceID)
            } while current.observedState == .transitioning && clock.now < deadline
            if current.observedState == .started { return }
        }
        _ = try await bootOwnedSimulator(
            deviceID: deviceID,
            configuration: configuration,
            executor: executor,
            adapter: adapter,
            rejectAlreadyStarted: false
        )
    }

    /// A failing call's TrailError carries the step that failed (`operation`) and its context in
    /// its details, which the thrown error's description leaves out: record them with the failure.
    private static func reportingDetails<Value>(
        _ body: () async throws -> Value
    ) async throws -> Value {
        do {
            return try await body()
        } catch let error as TrailError {
            Issue.record("\(error) details: \(error.details.map { "\($0.key)=\($0.value)" })")
            throw error
        }
    }

    private static func captureTrailError(
        _ operation: () async throws -> Void
    ) async -> TrailError {
        do {
            try await operation()
            Issue.record("Expected the real Session operation to fail.")
            return TrailError(code: .internal, message: "missing_expected_error")
        } catch let error as TrailError {
            return error
        } catch {
            Issue.record("Expected TrailError, received \(String(reflecting: type(of: error))).")
            return TrailError(code: .internal, message: "unexpected_error_type")
        }
    }
}

private extension PerceptionSnapshot {
    func element(_ identifier: String) -> PerceptionElement? {
        elements.first { element in
            element.accessibilityIdentifier == identifier
                || element.accessibilityIdentifier?.hasSuffix("/\(identifier)") == true
        }
    }

    func text(of identifier: String) -> String? {
        guard let element = element(identifier) else { return nil }
        let fields = [element.label, element.title, element.value, element.placeholder]
            .compactMap { $0 }
        return fields.isEmpty ? nil : fields.joined(separator: " | ")
    }

    var visibleListItemIDs: [Int] {
        let viewport = geometry.viewportInScreenPoints
        return elements.compactMap { element in
            guard let identifier = element.accessibilityIdentifier,
                  let marker = identifier.range(of: "list-scroll.item.", options: .backwards),
                  let value = Int(identifier[marker.upperBound...])
            else { return nil }
            let frame = element.frameInScreenPoints
            let overlapsViewport = frame.x < viewport.x + viewport.width
                && frame.x + frame.width > viewport.x
                && frame.y < viewport.y + viewport.height
                && frame.y + frame.height > viewport.y
            return overlapsViewport ? value : nil
        }
    }

    func containsText(_ expected: String) -> Bool {
        elements.contains { element in
            [element.label, element.title, element.value, element.placeholder]
                .compactMap { $0 }
                .contains(where: { $0.contains(expected) })
        }
    }

    func containsIdentifier(_ expected: String) -> Bool {
        elements.contains { element in
            element.accessibilityIdentifier == expected
                || element.accessibilityIdentifier?.hasSuffix("/\(expected)") == true
        }
    }
}
