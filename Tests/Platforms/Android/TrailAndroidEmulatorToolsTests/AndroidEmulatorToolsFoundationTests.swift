import Testing
import TrailAndroidEmulator
import TrailAndroidShared
@testable import TrailAndroidEmulatorTools
@testable import TrailAndroidToolsShared
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools

struct AndroidEmulatorToolsFoundationTests {
    @Test("Provider identity is stable without requiring Android host tools")
    func stableProviderIdentity() {
        let provider = AndroidEmulatorToolsProvider(
            environment: AndroidHostEnvironment(variables: [:]),
        )

        #expect(provider.providerID == "android-emulator-tools")
        #expect(provider.namespace == .androidEmulator)
        #expect(provider.tools == nil)
        #expect(provider.hostToolDiagnostic?.code == "android_host_tool_not_found")
    }

    @Test("Foundation policy keeps command and stream deadlines positive")
    func positiveDeadlines() {
        let policy = AndroidToolsPolicy()

        #expect(policy.commandTimeoutNanoseconds > 0)
        #expect(policy.streamTerminationTimeoutNanoseconds > 0)
    }

    @Test("Platform connection borrow is fenced to the active lease and nominal capability")
    func platformConnectionBorrowIsFenced() async throws {
        let deviceID = try DeviceID(
            namespace: .androidEmulator,
            nativeIdentifier: "Pixel_9_API_36",
        )
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .android,
            environment: .emulator,
            name: "Pixel 9",
            runtime: "Android 16",
            observedState: .started,
            bootIdentity: "boot-android-tools",
            sessionReadiness: .ready,
            observedMonotonicNanoseconds: 1,
        )
        let adapter = FoundationProbeAdapter(device: device)
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-android-tools-foundation",
            adapters: [adapter],
        )
        let owner = try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "android-tools-foundation",
            operation: "tools.foundation",
            correlationID: "correlation-android-tools-foundation",
        )
        let handle = try await runtime.openSession(deviceID: deviceID, owner: owner)
        try await closingOnExit({
            await handle.close()
            _ = await runtime.shutdown()
        }) {
            let access = handle.access

            let value = try await access.withPlatformConnection(
                as: (any FoundationProbeCapability).self,
            ) { connection in
                await connection.probeValue()
            }
            #expect(value == "same-session-connection")

            let toolbox = try TrailToolbox(providers: [
                AndroidEmulatorToolsProvider(
                    environment: AndroidHostEnvironment(variables: [:]),
                ),
            ])
            let report = try await toolbox.capabilities(using: access)
            #expect(report.providerID == "android-emulator-tools")
            #expect(report.deviceID == deviceID)
            #expect(report.sessionID == access.sessionID)
            #expect(report.generation == access.generation)
            #expect(report.capabilities.map(\.id) == [
                .accessibility,
                .appData,
                .biometrics,
                .camera,
                .clipboard,
                .location,
                .logs,
                .network,
                .performance,
                .permissions,
                .regional,
                .screenReader,
            ])
            #expect(report.capabilities.map(\.status) == [
                .unavailable,
                .unavailable,
                .unavailable,
                .unavailable,
                .unavailable,
                .unavailable,
                .unavailable,
                .unavailable,
                .unavailable,
                .unavailable,
                .unavailable,
                .unavailable,
            ])

            await #expect(throws: TrailError.self) {
                try await access.withPlatformConnection(
                    as: (any FoundationMissingCapability).self,
                ) { connection in
                    await connection.unavailableValue()
                }
            }

            await handle.close()
            do {
                _ = try await access.withPlatformConnection(
                    as: (any FoundationProbeCapability).self,
                ) { connection in
                    await connection.probeValue()
                }
                Issue.record("A released lease must not borrow the platform connection")
            } catch let error as TrailError {
                #expect(error.code == .sessionStale)
            }

            let shutdown = await runtime.shutdown()
            #expect(shutdown.cleanupFailures.isEmpty)
        }
    }

    @Test("Capability discovery probes Runner protocols on the active Session")
    func capabilityDiscoveryProbesRunnerProtocols() async throws {
        try await withAccessibilityClipboardSessionFixture { fixture in
            let toolbox = try TrailToolbox(providers: [
                AndroidEmulatorToolsProvider(
                    environment: AndroidHostEnvironment(variables: [:]),
                ),
            ])

            let report = try await toolbox.capabilities(using: fixture.handle.access)
            let accessibility = try #require(
                report.capabilities.first(where: { $0.id == .accessibility }),
            )
            let clipboard = try #require(
                report.capabilities.first(where: { $0.id == .clipboard }),
            )

            #expect(accessibility.status == .degraded)
            #expect(accessibility.operations.first(where: { $0.id == "tree" })?.status == .ready)
            #expect(accessibility.operations.first(where: { $0.id == "hitTest" })?.status == .ready)
            #expect(
                accessibility.operations.first(where: { $0.id == "settings.read" })?.status
                    == .unavailable,
            )
            #expect(clipboard.status == .ready)
            #expect(clipboard.operations.allSatisfy { $0.status == .ready })

        }
    }
}

private protocol FoundationProbeCapability: Sendable {
    func probeValue() async -> String
}

private protocol FoundationMissingCapability: Sendable {
    func unavailableValue() async -> String
}

private actor FoundationProbeConnection: DeviceSessionConnection, FoundationProbeCapability {
    func probeValue() -> String { "same-session-connection" }
    func ping() {}
    func shutdown() -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }
}

private struct FoundationProbeAdapter: SessionAdapter {
    let adapterID = "android-tools-foundation-probe"
    let namespace = DeviceNamespace.androidEmulator
    let device: DeviceDescriptor
    let connection = FoundationProbeConnection()

    func discoverDevices() async throws -> [DeviceDescriptor] { [device] }

    func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor {
        guard deviceID == device.deviceID else {
            throw TrailError(code: .deviceNotFound, message: "Probe device not found.")
        }
        return device
    }

    func createSession(
        for _: DeviceDescriptor,
        token _: GenerationToken,
        policy _: RuntimePolicy,
    ) async throws -> any DeviceSessionConnection {
        connection
    }

    func recoverSessionAbsence(for _: DeviceID) async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }

    func shutdownAdapter() async -> [CleanupFailure] { [] }
}
