import Foundation
import Testing
@testable import TrailRuntime

@Suite("Runtime Application capability")
struct RuntimeApplicationCapabilityTests {
    @Test("Install accepts a local platform artifact and rejects a non-local URL")
    func installValidatesOnlyLocalityAtTheSharedBoundary() async throws {
        let device = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .androidEmulator, nativeIdentifier: "install-boundary"),
            platform: .android,
            environment: .emulator,
            name: "Android Emulator",
            runtime: "Android",
            observedState: .started,
            bootIdentity: "boot-install-boundary",
            observedMonotonicNanoseconds: 1
        )
        let connection = InstallRecordingApplicationConnection()
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-install-boundary",
            adapters: [InstallApplicationAdapter(device: device, connection: connection)]
        )
        try await runtime.withSession(
            deviceID: device.deviceID,
            owner: try SessionOwnerRequest(
                clientKind: .test,
                clientInstanceID: "runtime-application-test",
                operation: "application.install",
                correlationID: "install-boundary"
            )
        ) { access in
            let apkURL = URL(fileURLWithPath: "/tmp/trail-runtime-install-boundary.apk")
            let receipt = try await access.installApplication(at: apkURL)

            #expect(receipt.operation == .install)
            #expect(await connection.installedURLs == [apkURL])

            let remoteURL = try #require(URL(string: "https://example.com/sample.apk"))
            do {
                _ = try await access.installApplication(at: remoteURL)
                Issue.record("A non-local Application artifact should be rejected.")
            } catch let error as TrailError {
                #expect(error.code == .invalidArgument)
                #expect(error.message == "Application installation requires a local application artifact.")
                #expect(error.details == [.init(key: "field", value: "bundlePath")])
            }
            #expect(await connection.installedURLs == [apkURL])
        }

        #expect((await runtime.shutdown()).cleanupFailures.isEmpty)
    }
}

private struct InstallApplicationAdapter: SessionAdapter {
    let adapterID = "install-application-test"
    let namespace = DeviceNamespace.androidEmulator
    let device: DeviceDescriptor
    let connection: InstallRecordingApplicationConnection

    func discoverDevices() async throws -> [DeviceDescriptor] {
        [device]
    }

    func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor {
        guard deviceID == device.deviceID else {
            throw TrailError(code: .deviceNotFound, message: "Unexpected test device.")
        }
        return device
    }

    func createSession(
        for device: DeviceDescriptor,
        token: GenerationToken,
        policy: RuntimePolicy
    ) async throws -> any DeviceSessionConnection {
        _ = policy
        guard device.deviceID == self.device.deviceID, token.deviceID == device.deviceID else {
            throw TrailError(code: .deviceChanged, message: "Unexpected test generation.")
        }
        return connection
    }

    func recoverSessionAbsence(for deviceID: DeviceID) async -> SessionTeardownReport {
        _ = deviceID
        return SessionTeardownReport(resourceAbsenceProven: true)
    }

    func shutdownAdapter() async -> [CleanupFailure] {
        []
    }
}

private actor InstallRecordingApplicationConnection: ApplicationConnection {
    private(set) var installedURLs: [URL] = []

    func ping() async throws {}

    func shutdown() async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }

    func listInstalledApplications() async throws -> [InstalledApplication] {
        []
    }

    func applicationIcon(_ applicationID: String) async throws -> ApplicationIcon {
        try ApplicationIcon(applicationID: applicationID, unavailable: .providerUnavailable)
    }

    func installApplication(at bundleURL: URL) async throws -> String? {
        installedURLs.append(bundleURL)
        return nil
    }

    func uninstallApplication(_ applicationID: String) async throws {
        throw unexpectedOperation(applicationID)
    }

    func launchApplication(
        _ applicationID: String,
        options: ApplicationLaunchOptions
    ) async throws {
        _ = options
        throw unexpectedOperation(applicationID)
    }

    func activateApplication(_ applicationID: String) async throws {
        throw unexpectedOperation(applicationID)
    }

    func terminateApplication(_ applicationID: String) async throws {
        throw unexpectedOperation(applicationID)
    }

    func resetApplication(_ applicationID: String) async throws {
        throw unexpectedOperation(applicationID)
    }

    func openApplicationURL(_ url: URL) async throws {
        throw unexpectedOperation(url.absoluteString)
    }

    private func unexpectedOperation(_ value: String) -> TrailError {
        TrailError(
            code: .internal,
            message: "Unexpected Application test operation: \(value)"
        )
    }
}

extension InstallRecordingApplicationConnection {
    func applicationDetails(_ applicationID: String, includeDataSize: Bool) async throws -> ApplicationDetails {
        throw TrailError(code: .capabilityUnavailable, message: "Not used by this test.")
    }

    func clearApplicationData(_ applicationID: String) async throws {
        throw TrailError(code: .capabilityUnavailable, message: "Not used by this test.")
    }

    func exportApplication(_ applicationID: String, to directory: URL) async throws -> [URL] {
        throw TrailError(code: .capabilityUnavailable, message: "Not used by this test.")
    }
}
