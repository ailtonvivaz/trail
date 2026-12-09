import Foundation
import Testing
@testable import TrailAndroidDeviceTools
import TrailAndroidShared
import TrailRuntime
import TrailTools

@Suite("Physical Android network Tool refuses as physical_unsupported")
struct AndroidDeviceNetworkToolProviderTests {
    private static func expectRefusal(_ error: TrailError) {
        #expect(error.code == .capabilityUnavailable)
        #expect(error.message == AndroidDeviceToolsProvider.networkUnsupportedMessage)
        #expect(error.details.first { $0.key == "reason" }?.value == "physical_unsupported")
        #expect(error.details.first { $0.key == "capability" }?.value == "network")
    }

    private static func refusal(_ body: () async throws -> Void) async -> TrailError? {
        do {
            try await body()
            return nil
        } catch let error as TrailError {
            return error
        } catch {
            return nil
        }
    }

    @Test("configure refuses before any adb command")
    func configureRefusesAsPhysicalUnsupported() async throws {
        let executor = CountingExecutor()
        try await withDeviceToolsFixture(executor: executor) { fixture in
            let request = try NetworkProxyConfiguration(
                port: 8080, trafficID: "t1", applicationID: "com.example.app"
            )
            let error = await Self.refusal {
                _ = try await fixture.provider.configureNetworkProxy(request, for: fixture.context)
            }
            Self.expectRefusal(try #require(error))
            #expect(await executor.count == 0)
        }
    }

    @Test("clear refuses before any adb command")
    func clearRefusesAsPhysicalUnsupported() async throws {
        let executor = CountingExecutor()
        try await withDeviceToolsFixture(executor: executor) { fixture in
            let error = await Self.refusal {
                try await fixture.provider.clearNetworkProxy(for: fixture.context)
            }
            Self.expectRefusal(try #require(error))
            #expect(await executor.count == 0)
        }
    }

    @Test("probe refuses before any adb command")
    func probeRefusesAsPhysicalUnsupported() async throws {
        let executor = CountingExecutor()
        try await withDeviceToolsFixture(executor: executor) { fixture in
            let request = try NetworkProxyProbeRequest(trafficID: "t1", applicationID: "com.example.app")
            let error = await Self.refusal {
                _ = try await fixture.provider.probeNetworkProxy(request, for: fixture.context)
            }
            Self.expectRefusal(try #require(error))
            #expect(await executor.count == 0)
        }
    }

    @Test("validate still rejects another namespace")
    func refusesOtherNamespaces() async throws {
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "ABC")
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .simulator,
            name: "iPhone",
            runtime: "iOS 27",
            observedState: .started,
            bootIdentity: "boot",
            sessionReadiness: .ready,
            observedMonotonicNanoseconds: 1
        )
        let runtime = try RuntimeCoordinator(
            daemonBootID: "android-device-network-tests",
            adapters: [ForeignNamespaceAdapter(device: device)]
        )
        let owner = try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "android-device-network-tests",
            operation: "tools.device",
            correlationID: "android-device-network-tests"
        )
        let handle = try await runtime.openSession(deviceID: deviceID, owner: owner)
        let provider = AndroidDeviceToolsProvider(
            adbExecutablePath: "/test/adb",
            dataDirectory: FileManager.default.temporaryDirectory,
            commandExecutor: AndroidDeviceToolsNoCommands(),
            crashInstances: { _ in throw TrailError(code: .deviceNotFound, message: "none") }
        )
        let context = ToolSessionContext(access: handle.access)
        let error = await Self.refusal {
            try await provider.clearNetworkProxy(for: context)
        }
        #expect(error?.code == .capabilityUnavailable)
        #expect(error?.message != AndroidDeviceToolsProvider.networkUnsupportedMessage)
        await handle.close()
        _ = await runtime.shutdown()
    }
}

private actor ForeignConnection: DeviceSessionConnection {
    func ping() {}
    func shutdown() -> SessionTeardownReport { SessionTeardownReport(resourceAbsenceProven: true) }
}

private struct ForeignNamespaceAdapter: SessionAdapter {
    let adapterID = "foreign-namespace-probe"
    let namespace = DeviceNamespace.iOSSimulator
    let device: DeviceDescriptor

    func discoverDevices() async throws -> [DeviceDescriptor] { [device] }
    func resolveDevice(_: DeviceID) async throws -> DeviceDescriptor { device }
    func createSession(
        for _: DeviceDescriptor,
        token _: GenerationToken,
        policy _: RuntimePolicy
    ) async throws -> any DeviceSessionConnection { ForeignConnection() }
    func recoverSessionAbsence(for _: DeviceID) async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }
    func shutdownAdapter() async -> [CleanupFailure] { [] }
}

actor CountingExecutor: AndroidCommandExecuting {
    private(set) var count = 0

    func run(_ command: AndroidCommand, timeoutNanoseconds _: UInt64) async throws -> AndroidCommandResult {
        count += 1
        return AndroidCommandResult(termination: .exited(0), standardOutput: "", standardError: "")
    }
}
