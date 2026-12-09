import Foundation
import Testing
import TrailRuntime

@testable import TrailAndroidEmulator
@testable import TrailAndroidShared

@Suite(
    "Android Emulator Input integration",
    .serialized,
    .enabled(if: ProcessInfo.processInfo.environment["TRAIL_RUN_ANDROID_INTEGRATION"] == "1")
)
struct AndroidEmulatorInputIntegrationTests {
    private static let applicationID = "com.trail.sample.nativeandroid"
    private static let assertionAttempts = 40

    @Test("Interactive pointer reaches the real Android application and tears down")
    func realInteractivePointerConformance() async throws {
        let environment = ProcessInfo.processInfo.environment
        let testHome = FileManager.default.temporaryDirectory.appendingPathComponent(
            "trail-android-pointer-integration-\(UUID().uuidString.lowercased())",
            isDirectory: true
        )
        defer {
            if FileManager.default.fileExists(atPath: testHome.path) {
                do {
                    try FileManager.default.removeItem(at: testHome)
                } catch {
                    Issue.record("Could not remove the Android pointer integration directory: \(error)")
                }
            }
        }

        let defaults = AndroidEmulatorConfiguration.developmentDefault(environment: [:])
        let configuration = AndroidEmulatorConfiguration(
            dataDirectory: testHome,
            developmentArtifactDirectory: defaults.developmentArtifactDirectory,
            packagedArtifactDirectory: defaults.packagedArtifactDirectory,
            guestPort: defaults.guestPort
        )
        let tools = try AndroidHostToolResolver().resolve()
        let commands = AndroidSubprocessCommandExecutor()
        let adapter = AndroidEmulatorAdapter(
            tools: tools,
            configuration: configuration,
            commandExecutor: commands
        )
        let ready = try await adapter.discoverDevices().filter {
            $0.observedState == .started && $0.sessionReadiness == .ready
        }
        let device = try Self.selectDevice(ready, environment: environment)
        let instance = try await AndroidEmulatorInstanceResolver(
            adbPath: tools.adb.executablePath,
            executor: commands
        ).resolve(device.deviceID, expectedBootIdentity: device.bootIdentity)
        try await Self.openProbe(
            .taps,
            serial: instance.serial,
            adbPath: tools.adb.executablePath,
            commands: commands
        )

        let runtime = try RuntimeCoordinator(
            daemonBootID: "android-pointer-integration-\(UUID().uuidString.lowercased())",
            adapters: [adapter]
        )
        var handle: SessionHandle?
        do {
            let acquired = try await runtime.openSession(
                deviceID: device.deviceID,
                owner: try SessionOwnerRequest(
                    clientKind: .test,
                    clientInstanceID: "android-pointer-integration",
                    operation: "conformance.android-pointer",
                    correlationID: "android-pointer-integration"
                )
            )
            handle = acquired
            let baseline = try await Self.assertSnapshot(acquired.access, case: .taps) {
                $0.containsText("TAP=0;DOUBLE=0;LONG=0")
            }
            let point = try Self.point(of: "input.taps.tap", in: baseline)
            let gestureID = UUID().uuidString.lowercased()
            try await acquired.access.performInteractivePointer(InteractivePointerEvent(
                gestureID: gestureID,
                sequence: 1,
                phase: .began,
                point: point
            ))
            try await acquired.access.performInteractivePointer(InteractivePointerEvent(
                gestureID: gestureID,
                sequence: 2,
                phase: .ended,
                point: point
            ))
            _ = try await Self.assertSnapshot(acquired.access, case: .taps) {
                $0.containsText("TAP=1;DOUBLE=0;LONG=0")
            }

            try await Self.openAndAwait(
                .motion,
                access: acquired.access,
                serial: instance.serial,
                adbPath: tools.adb.executablePath,
                commands: commands
            )
            let motion = try await Self.assertSnapshot(
                acquired.access,
                case: .motion,
                diagnosticIdentifier: "input.motion.readout"
            ) {
                $0.containsText("SWIPE=0;DRAG=0")
            }
            let path = try Self.horizontalPath(of: "input.motion.swipe", in: motion)
            let motionGestureID = UUID().uuidString.lowercased()
            try await acquired.access.performInteractivePointer(InteractivePointerEvent(
                gestureID: motionGestureID,
                sequence: 1,
                phase: .began,
                point: path.start
            ))
            for step in 1...12 {
                let progress = Double(step) / 13
                try await acquired.access.performInteractivePointer(InteractivePointerEvent(
                    gestureID: motionGestureID,
                    sequence: UInt64(step + 1),
                    phase: .moved,
                    point: try NormalizedPoint(
                        x: path.start.x + (path.end.x - path.start.x) * progress,
                        y: path.start.y + (path.end.y - path.start.y) * progress
                    )
                ))
                try await Task.sleep(for: .milliseconds(16))
            }
            try await acquired.access.performInteractivePointer(InteractivePointerEvent(
                gestureID: motionGestureID,
                sequence: 14,
                phase: .ended,
                point: path.end
            ))
            _ = try await Self.assertSnapshot(acquired.access, case: .motion) {
                $0.containsText("SWIPE=1;DRAG=0")
            }

            await acquired.close()
            handle = nil
            let idle = try #require((await runtime.sessionSnapshots()).first)
            #expect(idle.refcount == 0)
            #expect(idle.owners.isEmpty)
            #expect(idle.claims.isEmpty)
            let shutdown = await runtime.shutdown()
            #expect(shutdown.cleanupFailures.isEmpty)
            #expect(await adapter.shutdownAdapter().isEmpty)
        } catch {
            if let handle { await handle.close() }
            _ = await runtime.shutdown()
            throw error
        }
    }

    @Test("One warm Session performs Android Input and tears down completely")
    func realInputConformance() async throws {
        let environment = ProcessInfo.processInfo.environment
        let testHome = FileManager.default.temporaryDirectory.appendingPathComponent(
            "trail-android-input-integration-\(UUID().uuidString.lowercased())",
            isDirectory: true
        )
        defer {
            if FileManager.default.fileExists(atPath: testHome.path) {
                do {
                    try FileManager.default.removeItem(at: testHome)
                } catch {
                    Issue.record("Could not remove the Android Input integration directory: \(error)")
                }
            }
        }

        let defaults = AndroidEmulatorConfiguration.developmentDefault(environment: [:])
        let configuration = AndroidEmulatorConfiguration(
            dataDirectory: testHome,
            developmentArtifactDirectory: defaults.developmentArtifactDirectory,
            packagedArtifactDirectory: defaults.packagedArtifactDirectory,
            guestPort: defaults.guestPort
        )
        let tools = try AndroidHostToolResolver().resolve()
        let commands = AndroidSubprocessCommandExecutor()
        let adapter = AndroidEmulatorAdapter(
            tools: tools,
            configuration: configuration,
            commandExecutor: commands
        )
        let ready = try await adapter.discoverDevices().filter {
            $0.observedState == .started && $0.sessionReadiness == .ready
        }
        let device = try Self.selectDevice(ready, environment: environment)
        let instance = try await AndroidEmulatorInstanceResolver(
            adbPath: tools.adb.executablePath,
            executor: commands
        ).resolve(device.deviceID, expectedBootIdentity: device.bootIdentity)

        try await Self.openProbe(
            .taps,
            serial: instance.serial,
            adbPath: tools.adb.executablePath,
            commands: commands
        )

        let runtime = try RuntimeCoordinator(
            daemonBootID: "android-input-integration-\(UUID().uuidString.lowercased())",
            adapters: [adapter]
        )
        var handle: SessionHandle?
        do {
            let acquired = try await runtime.openSession(
                deviceID: device.deviceID,
                owner: try SessionOwnerRequest(
                    clientKind: .test,
                    clientInstanceID: "android-input-integration",
                    operation: "conformance.android-input",
                    correlationID: "android-input-integration"
                )
            )
            handle = acquired
            var receipts: [ActionReceipt] = []

            try await Self.exerciseTaps(acquired.access, receipts: &receipts)
            try await Self.openAndAwait(
                .motion,
                access: acquired.access,
                serial: instance.serial,
                adbPath: tools.adb.executablePath,
                commands: commands
            )
            try await Self.exerciseMotion(acquired.access, receipts: &receipts)
            try await Self.openAndAwait(
                .textKeys,
                access: acquired.access,
                serial: instance.serial,
                adbPath: tools.adb.executablePath,
                commands: commands
            )
            try await Self.exerciseTextAndKeys(acquired.access, receipts: &receipts)
            try await Self.openAndAwait(
                .targets,
                access: acquired.access,
                serial: instance.serial,
                adbPath: tools.adb.executablePath,
                commands: commands
            )
            try await Self.exerciseMovedAndDisabledTargets(acquired.access, receipts: &receipts)
            try await Self.openAndAwait(
                .system,
                access: acquired.access,
                serial: instance.serial,
                adbPath: tools.adb.executablePath,
                commands: commands
            )
            try await Self.exerciseBackAndHome(
                acquired.access,
                receipts: &receipts,
                serial: instance.serial,
                adbPath: tools.adb.executablePath,
                commands: commands
            )

            #expect(!receipts.isEmpty)
            #expect(zip(receipts, receipts.dropFirst()).allSatisfy { $0.sequence < $1.sequence })
            #expect(receipts.map(\.kind) == [
                .tap, .doubleTap, .longPress, .swipe, .drag,
                .tap, .type, .pressKey, .type, .type, .pressKey,
                .tap, .tap, .back, .home,
            ])
            #expect(Set(receipts.map(\.actionID)).count == receipts.count)
            #expect(Set(receipts.map(\.sessionID)) == [acquired.access.sessionID])
            #expect(Set(receipts.map(\.generation)) == [acquired.access.generation])
            #expect(receipts.allSatisfy { $0.outcome == .performed })
            #expect(receipts.allSatisfy { $0.synchronization == nil })

            await acquired.close()
            handle = nil
            let idle = try #require((await runtime.sessionSnapshots()).first)
            #expect(idle.refcount == 0)
            #expect(idle.owners.isEmpty)
            #expect(idle.claims.isEmpty)

            let shutdown = await runtime.shutdown()
            #expect(shutdown.cleanupFailures.isEmpty)
            #expect(await runtime.sessionSnapshots().isEmpty)
            #expect(await adapter.shutdownAdapter().isEmpty)
        } catch {
            if let handle { await handle.close() }
            _ = await runtime.shutdown()
            throw error
        }
    }

    @Test("AppContext drives foreground semantic input, Home, and physical Back")
    func realApplicationContextConformance() async throws {
        let environment = ProcessInfo.processInfo.environment
        let testHome = FileManager.default.temporaryDirectory.appendingPathComponent(
            "trail-android-app-context-integration-\(UUID().uuidString.lowercased())",
            isDirectory: true
        )
        defer {
            if FileManager.default.fileExists(atPath: testHome.path) {
                do {
                    try FileManager.default.removeItem(at: testHome)
                } catch {
                    Issue.record("Could not remove the Android AppContext integration directory: \(error)")
                }
            }
        }

        let defaults = AndroidEmulatorConfiguration.developmentDefault(environment: [:])
        let configuration = AndroidEmulatorConfiguration(
            dataDirectory: testHome,
            developmentArtifactDirectory: defaults.developmentArtifactDirectory,
            packagedArtifactDirectory: defaults.packagedArtifactDirectory,
            guestPort: defaults.guestPort
        )
        let tools = try AndroidHostToolResolver().resolve()
        let commands = AndroidSubprocessCommandExecutor()
        let adapter = AndroidEmulatorAdapter(
            tools: tools,
            configuration: configuration,
            commandExecutor: commands
        )
        let ready = try await adapter.discoverDevices().filter {
            $0.observedState == .started && $0.sessionReadiness == .ready
        }
        let device = try Self.selectDevice(ready, environment: environment)
        let instance = try await AndroidEmulatorInstanceResolver(
            adbPath: tools.adb.executablePath,
            executor: commands
        ).resolve(device.deviceID, expectedBootIdentity: device.bootIdentity)

        try await Self.openProbe(
            .targets,
            serial: instance.serial,
            adbPath: tools.adb.executablePath,
            commands: commands
        )

        let runtime = try RuntimeCoordinator(
            daemonBootID: "android-app-context-integration-\(UUID().uuidString.lowercased())",
            adapters: [adapter]
        )
        var handle: SessionHandle?
        do {
            let acquired = try await runtime.openSession(
                deviceID: device.deviceID,
                owner: try SessionOwnerRequest(
                    clientKind: .test,
                    clientInstanceID: "android-app-context-integration",
                    operation: "conformance.android-app-context",
                    correlationID: "android-app-context-integration"
                )
            )
            handle = acquired
            var receipts: [ActionReceipt] = []
            let target = try ElementQuery(accessibilityIdentifier: "input.targets.movable")

            _ = try await Self.assertSnapshot(acquired.access, case: .targets) {
                $0.containsText("TARGET=0;TRAP=0;SIDE=LEFT")
            }
            receipts.append(try await Self.perform(acquired.access, .element(.tap(
                application: .foreground,
                query: target
            ))))
            _ = try await Self.assertSnapshot(acquired.access, case: .targets) {
                $0.containsText("TARGET=1;TRAP=0;SIDE=RIGHT")
            }

            receipts.append(try await Self.perform(acquired.access, .physical(.home)))
            try await Self.resumeExistingProbe(
                serial: instance.serial,
                adbPath: tools.adb.executablePath,
                commands: commands
            )
            receipts.append(try await Self.perform(acquired.access, .element(.tap(
                application: .foreground,
                query: target
            ))))
            _ = try await Self.assertSnapshot(acquired.access, case: .targets) {
                $0.containsText("TARGET=2;TRAP=0;SIDE=LEFT")
            }

            try await Self.openAndAwait(
                .system,
                access: acquired.access,
                serial: instance.serial,
                adbPath: tools.adb.executablePath,
                commands: commands
            )
            _ = try await Self.assertSnapshot(acquired.access, case: .system) {
                $0.containsText("BACK=0;LEAVE=0")
            }
            receipts.append(try await Self.perform(
                acquired.access,
                .physical(.back(bestEffort: false))
            ))
            _ = try await Self.assertSnapshot(acquired.access, case: .system) {
                $0.containsText("BACK=1;LEAVE=0")
            }

            #expect(receipts.map(\.kind) == [.tap, .home, .tap, .back])
            #expect(receipts.allSatisfy { $0.outcome == .performed })
            #expect(Set(receipts.map(\.sessionID)) == [acquired.access.sessionID])
            #expect(Set(receipts.map(\.generation)) == [acquired.access.generation])

            await acquired.close()
            handle = nil
            let idle = try #require((await runtime.sessionSnapshots()).first)
            #expect(idle.refcount == 0)
            #expect(idle.owners.isEmpty)
            #expect(idle.claims.isEmpty)

            let shutdown = await runtime.shutdown()
            #expect(shutdown.cleanupFailures.isEmpty)
            #expect(await runtime.sessionSnapshots().isEmpty)
            #expect(await adapter.shutdownAdapter().isEmpty)
        } catch {
            if let handle { await handle.close() }
            _ = await runtime.shutdown()
            throw error
        }
    }

    @Test(
        "Application lifecycle, deep link, install, and uninstall share one real Session",
        .enabled(if: ProcessInfo.processInfo.environment[
            "TRAIL_ANDROID_INTEGRATION_APP_ARTIFACT"
        ]?.isEmpty == false)
    )
    func realApplicationLifecycleConformance() async throws {
        let environment = ProcessInfo.processInfo.environment
        let artifactPath = try #require(
            environment["TRAIL_ANDROID_INTEGRATION_APP_ARTIFACT"],
            "Set TRAIL_ANDROID_INTEGRATION_APP_ARTIFACT to the sample APK"
        )
        let artifactURL = URL(fileURLWithPath: artifactPath)
        let testHome = FileManager.default.temporaryDirectory.appendingPathComponent(
            "trail-android-application-integration-\(UUID().uuidString.lowercased())",
            isDirectory: true
        )
        defer {
            if FileManager.default.fileExists(atPath: testHome.path) {
                do {
                    try FileManager.default.removeItem(at: testHome)
                } catch {
                    Issue.record("Could not remove the Android Application integration directory: \(error)")
                }
            }
        }

        let defaults = AndroidEmulatorConfiguration.developmentDefault(environment: [:])
        let configuration = AndroidEmulatorConfiguration(
            dataDirectory: testHome,
            developmentArtifactDirectory: defaults.developmentArtifactDirectory,
            packagedArtifactDirectory: defaults.packagedArtifactDirectory,
            guestPort: defaults.guestPort
        )
        let adapter = AndroidEmulatorAdapter(configuration: configuration)
        let ready = try await adapter.discoverDevices().filter {
            $0.observedState == .started && $0.sessionReadiness == .ready
        }
        let device = try Self.selectDevice(ready, environment: environment)
        let runtime = try RuntimeCoordinator(
            daemonBootID: "android-application-integration-\(UUID().uuidString.lowercased())",
            adapters: [adapter]
        )
        var handle: SessionHandle?
        var applicationInstalled = true
        do {
            let acquired = try await runtime.openSession(
                deviceID: device.deviceID,
                owner: try SessionOwnerRequest(
                    clientKind: .test,
                    clientInstanceID: "android-application-integration",
                    operation: "conformance.android-application",
                    correlationID: "android-application-integration"
                )
            )
            handle = acquired
            let access = acquired.access
            var receipts: [ApplicationOperationReceipt] = []

            receipts.append(try await access.installApplication(at: artifactURL))
            let installed = try await access.listApplications()
            #expect(installed.applications.contains { $0.applicationID == Self.applicationID })

            receipts.append(try await access.selectApplication(Self.applicationID))
            receipts.append(try await access.launchApplication(
                options: ApplicationLaunchOptions(relaunch: true)
            ))
            _ = try await Self.awaitApplicationSnapshot(access) { snapshot in
                !snapshot.elements.isEmpty
            }

            _ = try await Self.perform(access, .physical(.home))
            receipts.append(try await access.activateApplication())
            _ = try await Self.awaitApplicationSnapshot(access) { snapshot in
                !snapshot.elements.isEmpty
            }

            receipts.append(try await access.terminateApplication())
            receipts.append(try await access.resetApplication())
            _ = try await Self.awaitApplicationSnapshot(access) { snapshot in
                !snapshot.elements.isEmpty
            }

            let deepLink = try #require(URL(
                string: "trail-native-android://fixtures/deep-link?value=TRAIL-DEEP-LINK-V1"
            ))
            receipts.append(try await access.openURL(deepLink))
            _ = try await Self.awaitApplicationSnapshot(access) { snapshot in
                snapshot.containsText("TRAIL-DEEP-LINK-V1")
                    && snapshot.containsIdentifier("deep-link.destination")
            }

            receipts.append(try await access.uninstallApplication(Self.applicationID))
            applicationInstalled = false
            let uninstalled = try await access.listApplications()
            #expect(!uninstalled.applications.contains { $0.applicationID == Self.applicationID })
            #expect(uninstalled.selectedApplicationID == nil)

            receipts.append(try await access.installApplication(at: artifactURL))
            applicationInstalled = true
            let reinstalled = try await access.listApplications()
            #expect(reinstalled.applications.contains { $0.applicationID == Self.applicationID })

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
            #expect(await adapter.shutdownAdapter().isEmpty)
        } catch {
            if !applicationInstalled, let handle {
                do {
                    _ = try await handle.access.installApplication(at: artifactURL)
                } catch {
                    Issue.record("Could not restore the Android sample application: \(error)")
                }
            }
            if let handle { await handle.close() }
            _ = await runtime.shutdown()
            throw error
        }
    }
}

private extension AndroidEmulatorInputIntegrationTests {
    enum ProbeCase: String {
        case taps
        case motion
        case textKeys = "text-keys"
        case targets
        case system

        var rootIdentifier: String { "input.root.\(rawValue)" }
    }

    static func selectDevice(
        _ ready: [DeviceDescriptor],
        environment: [String: String]
    ) throws -> DeviceDescriptor {
        if let explicit = environment["TRAIL_ANDROID_INTEGRATION_DEVICE"],
           let explicitID = DeviceID(rawValue: explicit)
        {
            return try #require(ready.first(where: { $0.deviceID == explicitID }))
        }
        #expect(
            ready.count == 1,
            "Set TRAIL_ANDROID_INTEGRATION_DEVICE when multiple Android Emulators are ready"
        )
        return try #require(ready.first)
    }

    static func exerciseTaps(
        _ access: DeviceSessionAccess,
        receipts: inout [ActionReceipt]
    ) async throws {
        let baseline = try await assertSnapshot(access, case: .taps) {
            $0.containsText("TAP=0;DOUBLE=0;LONG=0")
        }
        let tap = try point(of: "input.taps.tap", in: baseline)
        let doubleTap = try point(of: "input.taps.double-tap", in: baseline)
        let longPress = try point(of: "input.taps.long-press", in: baseline)

        receipts.append(try await perform(access, .physical(.tap(point: tap))))
        receipts.append(try await perform(access, .physical(.doubleTap(point: doubleTap))))
        receipts.append(try await perform(access, .physical(.longPress(
            point: longPress,
            duration: try InputDuration(milliseconds: 650)
        ))))

        _ = try await assertSnapshot(access, case: .taps) {
            $0.containsText("TAP=1;DOUBLE=1;LONG=1")
        }
    }

    static func exerciseMotion(
        _ access: DeviceSessionAccess,
        receipts: inout [ActionReceipt]
    ) async throws {
        let baseline = try await assertSnapshot(
            access,
            case: .motion,
            diagnosticIdentifier: "input.motion.readout"
        ) {
            $0.containsText("SWIPE=0;DRAG=0")
        }
        let swipe = try horizontalPath(of: "input.motion.swipe", in: baseline)
        let drag = try horizontalPath(of: "input.motion.drag", in: baseline)

        let swipeReceipt = try await perform(access, .physical(.swipe(
            from: swipe.start,
            to: swipe.end,
            duration: try InputDuration(milliseconds: 300)
        )))
        receipts.append(swipeReceipt)
        _ = try await assertSnapshot(
            access,
            case: .motion,
            diagnosticIdentifier: "input.motion.readout"
        ) {
            $0.containsText("SWIPE=1;DRAG=0")
        }
        receipts.append(try await perform(access, .physical(.drag(
            from: drag.start,
            to: drag.end,
            holdDuration: try InputDuration(milliseconds: 400),
            moveDuration: try InputDuration(milliseconds: 450)
        ))))

        _ = try await assertSnapshot(
            access,
            case: .motion,
            diagnosticIdentifier: "input.motion.readout"
        ) {
            $0.containsText("SWIPE=1;DRAG=1")
        }
    }

    static func exerciseTextAndKeys(
        _ access: DeviceSessionAccess,
        receipts: inout [ActionReceipt]
    ) async throws {
        _ = try await assertSnapshot(
            access,
            case: .textKeys,
            diagnosticIdentifier: "input.text.key-readout"
        ) { snapshot in
            snapshot.containsIdentifier("input.text.ascii")
                && snapshot.containsIdentifier("input.text.unicode")
        }
        let application = try ApplicationTarget(identifier: applicationID)
        let asciiQuery = try ElementQuery(accessibilityIdentifier: "input.text.ascii")
        let unicodeQuery = try ElementQuery(accessibilityIdentifier: "input.text.unicode")

        receipts.append(try await perform(access, .element(.tap(
            application: application,
            query: asciiQuery
        ))))
        _ = try await assertSnapshot(
            access,
            case: .textKeys,
            diagnosticIdentifier: "input.text.key-readout"
        ) { snapshot in
            snapshot.elements.contains { element in
                (element.accessibilityIdentifier == "input.text.ascii"
                    || element.accessibilityIdentifier?.hasSuffix("/input.text.ascii") == true)
                    && element.focused == true
            }
        }
        receipts.append(try await perform(access, .physical(.typeFocused(text: "trail"))))
        _ = try await assertTextReadout(
            access,
            expected: "ASCII=trail\nUNICODE=\nLAST_KEY=40"
        )
        receipts.append(try await perform(access, .physical(.pressKey(.space))))
        _ = try await assertTextReadout(
            access,
            expected: "ASCII=trail \nUNICODE=\nLAST_KEY=62"
        )
        receipts.append(try await perform(access, .physical(.typeFocused(text: "input"))))
        _ = try await assertTextReadout(
            access,
            expected: "ASCII=trail input\nUNICODE=\nLAST_KEY=48"
        )
        receipts.append(try await perform(access, .element(.type(
            application: application,
            query: unicodeQuery,
            text: "Olá 世界 🚀"
        ))))
        _ = try await assertTextReadout(
            access,
            expected: "ASCII=trail input\nUNICODE=Olá 世界 🚀\nLAST_KEY=48"
        )
        receipts.append(try await perform(access, .physical(.pressKey(.return))))
        _ = try await assertTextReadout(
            access,
            expected: "ASCII=trail input\nUNICODE=Olá 世界 🚀\nLAST_KEY=66"
        )
    }

    static func exerciseMovedAndDisabledTargets(
        _ access: DeviceSessionAccess,
        receipts: inout [ActionReceipt]
    ) async throws {
        let application = try ApplicationTarget(identifier: applicationID)
        let target = try ElementQuery(accessibilityIdentifier: "input.targets.movable")
        let baseline = try await assertSnapshot(access, case: .targets) {
            $0.containsText("TARGET=0;TRAP=0;SIDE=LEFT")
        }
        let initialFrame = try element("input.targets.movable", in: baseline).frameInScreenPoints

        let first = try await perform(access, .element(.tap(
            application: application,
            query: target
        )))
        receipts.append(first)
        let moved = try await assertSnapshot(access, case: .targets) {
            $0.containsText("TARGET=1;TRAP=0;SIDE=RIGHT")
        }
        let movedFrame = try element("input.targets.movable", in: moved).frameInScreenPoints
        #expect(initialFrame != movedFrame)

        let second = try await perform(access, .element(.tap(
            application: application,
            query: target
        )))
        receipts.append(second)
        #expect(first.resolution?.method == .nativeElement)
        #expect(second.resolution?.method == .nativeElement)
        let firstResolvedFrame = try #require(first.resolution?.frameInScreenPoints)
        let secondResolvedFrame = try #require(second.resolution?.frameInScreenPoints)
        #expect(firstResolvedFrame != secondResolvedFrame)
        _ = try await assertSnapshot(access, case: .targets) {
            $0.containsText("TARGET=2;TRAP=0;SIDE=LEFT")
        }

        let disabled = try ElementQuery(accessibilityIdentifier: "input.targets.disabled")
        let generation = access.generation
        let error = await captureTrailError {
            try await perform(access, .element(.tap(
                application: application,
                query: disabled
            )))
        }
        #expect(error.code == .targetNotActionable)
        #expect((try await access.ping()).generation == generation)
    }

    static func exerciseBackAndHome(
        _ access: DeviceSessionAccess,
        receipts: inout [ActionReceipt],
        serial: String,
        adbPath: String,
        commands: any AndroidCommandExecuting
    ) async throws {
        _ = try await assertSnapshot(access, case: .system) {
            $0.containsText("BACK=0;LEAVE=0")
        }
        receipts.append(try await perform(access, .physical(.back(bestEffort: false))))
        _ = try await assertSnapshot(access, case: .system) {
            $0.containsText("BACK=1;LEAVE=0")
        }

        receipts.append(try await perform(access, .physical(.home)))
        try await resumeExistingProbe(
            serial: serial,
            adbPath: adbPath,
            commands: commands
        )
        _ = try await assertSnapshot(access, case: .system) {
            $0.containsText("BACK=1;LEAVE=1")
        }
    }

    static func resumeExistingProbe(
        serial: String,
        adbPath: String,
        commands: any AndroidCommandExecuting
    ) async throws {
        let result = try await commands.run(
            AndroidCommand(
                executable: adbPath,
                arguments: [
                    "-s", serial, "shell", "am", "start", "-W",
                    "-a", "android.intent.action.MAIN",
                    "-c", "android.intent.category.LAUNCHER",
                    "-n", "\(applicationID)/.MainActivity",
                ],
                outputLimitBytes: 64 * 1_024
            ),
            timeoutNanoseconds: 15_000_000_000
        )
        guard result.termination.succeeded else {
            throw TrailError(
                code: .runnerUnavailable,
                message: "Could not resume the existing Android Input probe task."
            )
        }
    }

    static func openAndAwait(
        _ probeCase: ProbeCase,
        access: DeviceSessionAccess,
        serial: String,
        adbPath: String,
        commands: any AndroidCommandExecuting
    ) async throws {
        try await openProbe(
            probeCase,
            serial: serial,
            adbPath: adbPath,
            commands: commands
        )
        // `am start -W` can report drawn before Android finishes the window input transition.
        // Keep this fixture-only readiness allowance until R6-F can express the boundary via Sync.
        try await ContinuousClock().sleep(for: .milliseconds(500))
        _ = try await assertSnapshot(access, case: probeCase) { _ in true }
    }

    static func openProbe(
        _ probeCase: ProbeCase,
        serial: String,
        adbPath: String,
        commands: any AndroidCommandExecuting
    ) async throws {
        let uri = "trail-native-android://fixtures/runtime-input?case=\(probeCase.rawValue)"
        let result = try await commands.run(
            AndroidCommand(
                executable: adbPath,
                arguments: [
                    "-s", serial, "shell", "am", "start", "-W",
                    "-a", "android.intent.action.VIEW", "-d", uri,
                    applicationID,
                ],
                outputLimitBytes: 64 * 1_024
            ),
            timeoutNanoseconds: 15_000_000_000
        )
        guard result.termination.succeeded else {
            throw TrailError(
                code: .runnerUnavailable,
                message: "Could not open the deterministic Android Input probe.",
                details: [.init(key: "case", value: probeCase.rawValue)]
            )
        }
    }

    static func perform(
        _ access: DeviceSessionAccess,
        _ action: InputAction
    ) async throws -> ActionReceipt {
        try await access.performInput(InputActionRequest(
            actionID: UUID().uuidString.lowercased(),
            action: action,
            completion: .dispatch
        ))
    }

    static func assertSnapshot(
        _ access: DeviceSessionAccess,
        case probeCase: ProbeCase,
        diagnosticIdentifier: String? = nil,
        predicate: (PerceptionSnapshot) -> Bool
    ) async throws -> PerceptionSnapshot {
        let request = try PerceptionRequest(applicationID: applicationID)
        var latest: PerceptionSnapshot?
        for attempt in 0..<assertionAttempts {
            do {
                let snapshot = try await access.capturePerceptionSnapshot(request)
                latest = snapshot
                if snapshot.containsIdentifier(probeCase.rootIdentifier), predicate(snapshot) {
                    return snapshot
                }
            } catch let error as TrailError
                where error.code == .targetNotFound
                    || error.code == .applicationNotForeground
            {
                // `am start` and Home have short, bounded foreground transitions.
            }
            if attempt + 1 < assertionAttempts {
                try await ContinuousClock().sleep(for: .milliseconds(50))
            }
        }
        let observedReadout = diagnosticIdentifier.flatMap { identifier in
            latest?.diagnosticText(identifier: identifier)
        } ?? "<unavailable>"
        throw TrailError(
            code: .timeout,
            message: "The bounded Android Input assertion for \(probeCase.rawValue) did not reach its expected state; latest readout: \(observedReadout)",
            details: [
                .init(key: "case", value: probeCase.rawValue),
                .init(key: "latestReadout", value: observedReadout),
            ]
        )
    }

    static func assertTextReadout(
        _ access: DeviceSessionAccess,
        expected: String
    ) async throws -> PerceptionSnapshot {
        try await assertSnapshot(
            access,
            case: .textKeys,
            diagnosticIdentifier: "input.text.key-readout"
        ) { snapshot in
            let observed = snapshot.diagnosticText(identifier: "input.text.key-readout") ?? ""
            return expected.split(separator: "\n", omittingEmptySubsequences: false)
                .map(String.init)
                .filter { !$0.isEmpty }
                .allSatisfy(observed.contains)
        }
    }

    static func awaitApplicationSnapshot(
        _ access: DeviceSessionAccess,
        predicate: (PerceptionSnapshot) -> Bool
    ) async throws -> PerceptionSnapshot {
        let request = try PerceptionRequest(applicationID: applicationID)
        var latestError: TrailError?
        for attempt in 0..<assertionAttempts {
            do {
                let snapshot = try await access.capturePerceptionSnapshot(request)
                if predicate(snapshot) { return snapshot }
            } catch let error as TrailError
                where error.code == .targetNotFound
                    || error.code == .applicationNotForeground
            {
                latestError = error
            }
            if attempt + 1 < assertionAttempts {
                try await ContinuousClock().sleep(for: .milliseconds(50))
            }
        }
        throw latestError ?? TrailError(
            code: .timeout,
            message: "The Android application snapshot did not reach its expected state."
        )
    }

    static func element(
        _ identifier: String,
        in snapshot: PerceptionSnapshot
    ) throws -> PerceptionElement {
        try #require(snapshot.elements.first(where: {
            $0.accessibilityIdentifier == identifier
                || $0.accessibilityIdentifier?.hasSuffix("/\(identifier)") == true
        }))
    }

    static func point(
        of identifier: String,
        in snapshot: PerceptionSnapshot
    ) throws -> NormalizedPoint {
        let frame = try element(identifier, in: snapshot).frameInScreenPoints
        return try normalizedPoint(
            x: frame.x + frame.width / 2,
            y: frame.y + frame.height / 2,
            geometry: snapshot.geometry
        )
    }

    static func horizontalPath(
        of identifier: String,
        in snapshot: PerceptionSnapshot
    ) throws -> (start: NormalizedPoint, end: NormalizedPoint) {
        let frame = try element(identifier, in: snapshot).frameInScreenPoints
        let y = frame.y + frame.height / 2
        return try (
            normalizedPoint(
                x: frame.x + frame.width * 0.2,
                y: y,
                geometry: snapshot.geometry
            ),
            normalizedPoint(
                x: frame.x + frame.width * 0.8,
                y: y,
                geometry: snapshot.geometry
            )
        )
    }

    static func normalizedPoint(
        x: Double,
        y: Double,
        geometry: ScreenGeometry
    ) throws -> NormalizedPoint {
        let viewport = geometry.viewportInScreenPoints
        return try NormalizedPoint(
            x: min(max((x - viewport.x) / viewport.width, 0), 1),
            y: min(max((y - viewport.y) / viewport.height, 0), 1)
        )
    }

    static func captureTrailError<Result: Sendable>(
        _ operation: () async throws -> Result
    ) async -> TrailError {
        do {
            _ = try await operation()
            Issue.record("The Android Input operation should have failed with TrailError.")
            return TrailError(code: .internal, message: "Expected failure did not occur.")
        } catch let error as TrailError {
            return error
        } catch {
            Issue.record("Expected TrailError, got \(type(of: error)).")
            return TrailError(code: .internal, message: "Unexpected error type.")
        }
    }
}

private extension PerceptionSnapshot {
    func diagnosticText(identifier: String) -> String? {
        guard let element = elements.first(where: {
            $0.accessibilityIdentifier == identifier
                || $0.accessibilityIdentifier?.hasSuffix("/\(identifier)") == true
        }) else {
            return nil
        }
        let fields = [element.label, element.title, element.value, element.placeholder]
            .compactMap { $0 }
        return fields.isEmpty ? "<empty>" : fields.joined(separator: " | ")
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
