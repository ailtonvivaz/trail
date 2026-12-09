import Foundation
import Testing
import TrailRuntime
import TrailRuntimeTestSupport

@testable import TrailAndroidEmulator

@Suite(
    "Android Emulator integration",
    .serialized,
    .enabled(if: ProcessInfo.processInfo.environment["TRAIL_RUN_ANDROID_INTEGRATION"] == "1")
)
struct AndroidEmulatorIntegrationTests {
    private static let sampleApplicationID = "com.trail.sample.nativeandroid"
    private static let privacySecret = "TRAIL-OUTPUT-SECRET-7Q9"

    private enum OutputCase: String {
        case baseline
        case privacy
        case windows
        case truncation
    }

    @Test("Installed Android Emulator fleet has canonical identity and readiness")
    func discoversInstalledFleet() async throws {
        let provider = AndroidEmulatorAdapter()
        let devices = try await provider.discoverDevices()

        #expect(!devices.isEmpty)
        for device in devices {
            #expect(device.deviceID.namespace == .androidEmulator)
            #expect(device.platform == .android)
            #expect(device.environment == .emulator)
            if device.sessionReadiness == .ready {
                #expect(device.observedState == .started)
                #expect(device.bootIdentity != nil)
            }
        }
    }

    @Test("Runner installs, authenticates, stays warm, and tears down completely")
    func opensAuthenticatedSession() async throws {
        let adapter = AndroidEmulatorAdapter()
        let devices = try await adapter.discoverDevices()
        let device = try #require(devices.first(where: {
            $0.observedState == .started && $0.sessionReadiness == .ready
        }))
        let bootIdentity = try #require(device.bootIdentity)
        let token = GenerationToken(
            daemonBootID: "integration-\(UUID().uuidString.lowercased())",
            deviceID: device.deviceID,
            bootIdentity: bootIdentity,
            ordinal: 1,
            sessionID: "integration-\(UUID().uuidString.lowercased())"
        )

        let connection: any DeviceSessionConnection
        do {
            connection = try await adapter.createSession(
                for: device,
                token: token,
                policy: .default
            )
        } catch let failure as SessionSetupFailure {
            Issue.record(
                "Android Session setup failed with details: \(failure.error.details)"
            )
            throw failure
        }
        try await connection.ping()
        try await connection.ping()
        let report = await connection.shutdown()

        #expect(report.resourceAbsenceProven)
        #expect(report.failures.isEmpty)
        #expect(await adapter.shutdownAdapter().isEmpty)
    }

    @Test("Real adapter captures Screen, PNG, and app-scoped sample perception")
    func realOutputConformance() async throws {
        let environment = ProcessInfo.processInfo.environment
        let applicationID = environment["TRAIL_ANDROID_INTEGRATION_APP"]
            .flatMap { $0.isEmpty ? nil : $0 } ?? Self.sampleApplicationID
        let outputCase = try #require(
            OutputCase(rawValue: environment["TRAIL_ANDROID_OUTPUT_CASE"] ?? "baseline"),
            "TRAIL_ANDROID_OUTPUT_CASE must be baseline, privacy, windows, or truncation"
        )
        let testHome = FileManager.default.temporaryDirectory.appendingPathComponent(
            "trail-android-output-integration-\(UUID().uuidString.lowercased())",
            isDirectory: true
        )
        defer {
            if FileManager.default.fileExists(atPath: testHome.path) {
                do {
                    try FileManager.default.removeItem(at: testHome)
                } catch {
                    Issue.record("Could not remove the Android Output integration directory: \(error)")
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
        let device: DeviceDescriptor
        if let explicit = environment["TRAIL_ANDROID_INTEGRATION_DEVICE"],
           let explicitID = DeviceID(rawValue: explicit)
        {
            #expect(explicitID.namespace == .androidEmulator)
            device = try #require(ready.first(where: { $0.deviceID == explicitID }))
        } else {
            #expect(
                ready.count == 1,
                "Set TRAIL_ANDROID_INTEGRATION_DEVICE when multiple Android Emulators are ready"
            )
            device = try #require(ready.first)
        }

        let runtime = try RuntimeCoordinator(
            daemonBootID: "android-output-integration-\(UUID().uuidString.lowercased())",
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
            #expect(result.screen.sessionID == result.screenshot.sessionID)
            #expect(result.screen.sessionID == result.perception.sessionID)
            #expect(result.perception.applicationID == applicationID)
            #expect(!result.perception.elements.isEmpty)
            #expect(result.perception.elements.first?.parentElementID == nil)
            Self.expectFixture(outputCase, in: result.perception)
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
        "A stopped Emulator starts through Runtime and converges to screen and H.264",
        .enabled(if: ProcessInfo.processInfo.environment[
            "TRAIL_ANDROID_INTEGRATION_DEVICE_OWNED"
        ] == "1")
    )
    func realPowerOnConformance() async throws {
        let environment = ProcessInfo.processInfo.environment
        let explicitDevice = try #require(
            environment["TRAIL_ANDROID_INTEGRATION_DEVICE"],
            "A lifecycle-owning Android run requires TRAIL_ANDROID_INTEGRATION_DEVICE."
        )
        let deviceID = try #require(DeviceID(rawValue: explicitDevice))
        try #require(deviceID.namespace == .androidEmulator)

        let testHome = FileManager.default.temporaryDirectory.appendingPathComponent(
            "trail-android-power-integration-\(UUID().uuidString.lowercased())",
            isDirectory: true
        )
        defer {
            if FileManager.default.fileExists(atPath: testHome.path) {
                do {
                    try FileManager.default.removeItem(at: testHome)
                } catch {
                    Issue.record("Could not remove the Android power integration directory: \(error)")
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
        let initial = try await adapter.resolveDevice(deviceID)
        try #require(initial.observedState == .started)
        try #require(initial.sessionReadiness == .ready)

        let runtime = try RuntimeCoordinator(
            daemonBootID: "android-power-integration-\(UUID().uuidString.lowercased())",
            adapters: [adapter]
        )
        var handle: SessionHandle?
        var stream: ScreenStream?
        var deviceWasStopped = false

        do {
            let stopped = try await runtime.stopDevice(deviceID: deviceID)
            deviceWasStopped = true
            #expect(!stopped.alreadyStopped)
            #expect(stopped.device.observedState == .stopped)
            #expect(stopped.device.bootIdentity == nil)

            let stoppedDiscovery = try await adapter.resolveDevice(deviceID)
            #expect(stoppedDiscovery.observedState == .stopped)
            #expect(stoppedDiscovery.sessionReadiness != .ready)

            let started = try await runtime.startDevice(deviceID: deviceID)
            deviceWasStopped = false
            #expect(!started.alreadyStarted)
            #expect(started.device.observedState == .started)
            #expect(started.device.sessionReadiness == .ready)
            #expect(started.device.bootIdentity != nil)

            let acquired = try await runtime.openSession(
                deviceID: deviceID,
                owner: try SessionOwnerRequest(
                    clientKind: .test,
                    clientInstanceID: "android-power-integration",
                    operation: "conformance.android-power-on",
                    correlationID: "android-power-integration"
                )
            )
            handle = acquired
            _ = try await acquired.access.ping()
            let screen = try await acquired.access.screenGeometry()
            #expect(!screen.geometry.viewportInScreenPoints.isEmpty)
            #expect(screen.geometry.pixelSize != nil)

            let screenshot = try await acquired.access.captureScreenshot()
            #expect(!screenshot.png.isEmpty)
            #expect(screenshot.geometry == screen.geometry)

            let openedStream = try await acquired.access.openScreenStream()
            stream = openedStream
            let synchronization = try await Self.nextSynchronizationPoint(from: openedStream)
            #expect(synchronization.configuration.codec == .h264)
            #expect([.annexB, .avcc].contains(synchronization.configuration.format))
            #expect(synchronization.keyframe.format == synchronization.configuration.format)
            #expect(synchronization.configuration.epoch == synchronization.keyframe.epoch)
            #expect(!synchronization.configuration.payload.isEmpty)
            #expect(!synchronization.keyframe.payload.isEmpty)

            await openedStream.close()
            stream = nil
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
            if let stream { await stream.close() }
            if let handle { await handle.close() }
            if deviceWasStopped {
                do {
                    _ = try await runtime.startDevice(deviceID: deviceID)
                } catch {
                    Issue.record("Could not restore the lifecycle-owned Android Emulator: \(error)")
                }
            }
            _ = await runtime.shutdown()
            throw error
        }
    }

    private static func expectFixture(
        _ outputCase: OutputCase,
        in snapshot: PerceptionSnapshot
    ) {
        switch outputCase {
        case .baseline:
            #expect(snapshot.containsText("TRAIL-OUTPUT-BASELINE"))
            #expect(snapshot.containsIdentifier(suffix: "output.case.marker"))
            #expect(snapshot.containsIdentifier(suffix: "output.compose.label"))
            #expect(snapshot.containsIdentifier(suffix: "output_native_label"))

        case .privacy:
            #expect(snapshot.containsText("TRAIL-OUTPUT-PRIVACY"))
            #expect(!snapshot.allText.contains(where: { $0.contains(Self.privacySecret) }))
            let secureFields = snapshot.elements.filter { $0.role == .secureTextField }
            #expect(!secureFields.isEmpty)
            for field in secureFields {
                #expect([
                    field.accessibilityIdentifier,
                    field.label,
                    field.title,
                    field.value,
                    field.placeholder,
                ].allSatisfy { $0 == nil })
            }

        case .windows:
            #expect(snapshot.containsText("TRAIL-OUTPUT-DIALOG-WINDOW"))
            let windows = snapshot.elements.filter { $0.role == .window }
            #expect(!windows.isEmpty)
            #expect(windows.contains { $0.frameInScreenPoints != snapshot.geometry.viewportInScreenPoints })

        case .truncation:
            #expect(snapshot.containsText("TRAIL-OUTPUT-TRUNCATION"))
            #expect(snapshot.truncated)
            #expect(snapshot.quality == .truncated)
            #expect(snapshot.truncationReason != nil)
            #expect(snapshot.elements.count == PerceptionLimits.maximumNodes)
        }
    }

    private static func nextSynchronizationPoint(
        from stream: ScreenStream,
        maximumEvents: Int = 120
    ) async throws -> (configuration: EncodedScreenChunk, keyframe: EncodedScreenChunk) {
        var configuration: EncodedScreenChunk?
        for _ in 0..<maximumEvents {
            guard let event = try await stream.next() else {
                throw TrailError(
                    code: .cancelled,
                    message: "Android screen stream closed before its first H.264 synchronization point."
                )
            }
            guard case let .chunk(chunk) = event else { continue }
            switch chunk.kind {
            case .configuration:
                configuration = chunk
            case .keyframe:
                if let configuration, configuration.epoch == chunk.epoch {
                    return (configuration, chunk)
                }
            case .delta:
                continue
            }
        }
        throw TrailError(
            code: .timeout,
            message: "Android screen stream did not emit bounded H.264 configuration plus keyframe."
        )
    }
}

private extension PerceptionSnapshot {
    var allText: [String] {
        elements.flatMap { element in
            [
                element.accessibilityIdentifier,
                element.label,
                element.title,
                element.value,
                element.placeholder,
            ].compactMap { $0 }
        }
    }

    func containsText(_ expected: String) -> Bool {
        allText.contains(where: { $0.contains(expected) })
    }

    func containsIdentifier(suffix: String) -> Bool {
        elements.contains { $0.accessibilityIdentifier?.hasSuffix(suffix) == true }
    }
}
