import Foundation
import Testing
import TrailRuntimeTestSupport
@testable import TrailRuntime

@Suite("Runtime Application capability")
struct ApplicationCapabilityTests {
    private static let primaryApplicationID = "com.example.primary"
    private static let secondaryApplicationID = "com.example.secondary"

    @Test("List orders user applications before system applications, then by name")
    func listOrdering() async throws {
        let applications = try [
            Self.application("android.system.zulu", name: "Zulu", isSystem: true),
            Self.application(Self.secondaryApplicationID, name: "bravo", isSystem: false),
            Self.application("android.system.alpha", name: "Alpha", isSystem: true),
            Self.application(Self.primaryApplicationID, name: "Alpha", isSystem: false),
        ]

        try await Self.withFixture(applications: applications) { fixture in
            let list = try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("list")
            ) { access in
                try await access.listApplications()
            }

            #expect(list.applications.map(\.applicationID) == [
                Self.primaryApplicationID,
                Self.secondaryApplicationID,
                "android.system.alpha",
                "android.system.zulu",
            ])
            #expect(list.selectedApplicationID == nil)
            #expect(await fixture.provider.recordedCalls() == [
                FakeApplicationCall(operation: .list),
            ])
        }
    }

    @Test("Select validates installation and has no provider-side effect")
    func selectValidation() async throws {
        let installed = try Self.application(
            Self.primaryApplicationID,
            name: "Primary",
            isSystem: false
        )

        try await Self.withFixture(applications: [installed]) { fixture in
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("select")
            ) { access in
                let receipt = try await access.selectApplication(Self.primaryApplicationID)
                #expect(receipt.operation == .select)
                #expect(receipt.applicationID == Self.primaryApplicationID)
                #expect(receipt.selectedApplicationID == Self.primaryApplicationID)
                #expect(receipt.sequence == 1)

                let error = await Self.captureTrailError {
                    try await access.selectApplication("com.example.missing")
                }
                #expect(error.code == .applicationNotInstalled)

                let list = try await access.listApplications()
                #expect(list.selectedApplicationID == Self.primaryApplicationID)
            }

            let calls = await fixture.provider.recordedCalls()
            #expect(calls.count == 3)
            #expect(calls.allSatisfy { $0.operation == .list })
        }
    }

    @Test("Selection is the fallback and survives Session retirement and recreation")
    func selectionSurvivesRecreation() async throws {
        let installed = try Self.application(
            Self.primaryApplicationID,
            name: "Primary",
            isSystem: false
        )

        try await Self.withFixture(applications: [installed]) { fixture in
            let first = try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("fallback-first")
            ) { access in
                let selected = try await access.selectApplication(Self.primaryApplicationID)
                let terminated = try await access.terminateApplication()
                return (selected, terminated)
            }
            #expect(first.0.generation == 1)
            #expect(first.1.applicationID == Self.primaryApplicationID)
            #expect(first.1.selectedApplicationID == Self.primaryApplicationID)
            #expect(first.1.sequence == 2)

            await fixture.runtime.invalidateSession(
                deviceID: fixture.device.deviceID,
                reason: TrailError(code: .deviceChanged, message: "Recreate the test Session.")
            )

            let replacement = try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("fallback-replacement")
            ) { access in
                try await access.terminateApplication()
            }
            #expect(replacement.generation == 2)
            #expect(replacement.sessionID != first.0.sessionID)
            #expect(replacement.applicationID == Self.primaryApplicationID)
            #expect(replacement.selectedApplicationID == Self.primaryApplicationID)
            #expect(replacement.sequence == 3)
            #expect(await fixture.adapter.recordedCreationCount() == 2)
            #expect(await fixture.provider.recordedCalls().map(\.operation) == [
                .list,
                .terminate,
                .terminate,
            ])
        }
    }

    @Test(
        "Launch, activate, and reset select only after provider success",
        arguments: SelectingMutation.allCases
    )
    private func selectingMutationCommitsAfterSuccess(
        _ mutation: SelectingMutation
    ) async throws {
        let applications = try [
            Self.application(Self.primaryApplicationID, name: "Primary", isSystem: false),
            Self.application(Self.secondaryApplicationID, name: "Secondary", isSystem: false),
        ]

        try await Self.withFixture(applications: applications) { fixture in
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("selecting-\(mutation.rawValue)")
            ) { access in
                _ = try await access.selectApplication(Self.primaryApplicationID)
                await fixture.provider.setFailure(
                    TrailError(
                        code: .capabilityUnavailable,
                        message: "Injected application provider failure."
                    ),
                    for: mutation.providerOperation
                )

                let error = await Self.captureTrailError {
                    try await mutation.perform(
                        using: access,
                        applicationID: Self.secondaryApplicationID
                    )
                }
                #expect(error.code == .capabilityUnavailable)
                #expect(
                    try await access.listApplications().selectedApplicationID
                        == Self.primaryApplicationID
                )

                await fixture.provider.setFailure(nil, for: mutation.providerOperation)
                let receipt = try await mutation.perform(
                    using: access,
                    applicationID: Self.secondaryApplicationID
                )
                #expect(receipt.operation == mutation.receiptOperation)
                #expect(receipt.applicationID == Self.secondaryApplicationID)
                #expect(receipt.selectedApplicationID == Self.secondaryApplicationID)
                #expect(
                    try await access.listApplications().selectedApplicationID
                        == Self.secondaryApplicationID
                )
            }

            let mutationCalls = await fixture.provider.recordedCalls().filter {
                $0.operation == mutation.providerOperation
            }
            #expect(mutationCalls.count == 2)
            #expect(mutationCalls.allSatisfy {
                $0.applicationID == Self.secondaryApplicationID
            })
        }
    }

    @Test("An agent's launch selects the app for the people's view; a failed launch and other mutations do not")
    func agentLaunchSelectsForPeople() async throws {
        let applications = try [
            Self.application(Self.primaryApplicationID, name: "Primary", isSystem: false),
            Self.application(Self.secondaryApplicationID, name: "Secondary", isSystem: false),
        ]

        try await Self.withFixture(applications: applications) { fixture in
            let person = try Self.owner("person", kind: .desktop)
            let agent = try Self.owner("agent", kind: .cli)
            try await fixture.runtime.withSession(deviceID: fixture.device.deviceID, owner: person) { access in
                _ = try await access.selectApplication(Self.primaryApplicationID)
            }

            try await fixture.runtime.withSession(deviceID: fixture.device.deviceID, owner: agent) { access in
                await fixture.provider.setFailure(
                    TrailError(code: .capabilityUnavailable, message: "Injected application provider failure."),
                    for: .launch
                )
                let error = await Self.captureTrailError {
                    try await access.launchApplication(Self.secondaryApplicationID)
                }
                #expect(error.code == .capabilityUnavailable)
                await fixture.provider.setFailure(nil, for: .launch)
            }
            #expect(await fixture.runtime.selectedApplicationID(deviceID: fixture.device.deviceID, owner: person)
                == Self.primaryApplicationID)

            try await fixture.runtime.withSession(deviceID: fixture.device.deviceID, owner: agent) { access in
                _ = try await access.selectApplication(Self.secondaryApplicationID)
            }
            #expect(await fixture.runtime.selectedApplicationID(deviceID: fixture.device.deviceID, owner: person)
                == Self.primaryApplicationID)

            try await fixture.runtime.withSession(deviceID: fixture.device.deviceID, owner: agent) { access in
                _ = try await access.launchApplication(Self.secondaryApplicationID)
            }
            #expect(await fixture.runtime.selectedApplicationID(deviceID: fixture.device.deviceID, owner: person)
                == Self.secondaryApplicationID)
        }
    }

    @Test("Terminate preserves an existing selection even when targeting another app")
    func terminatePreservesSelection() async throws {
        let applications = try [
            Self.application(Self.primaryApplicationID, name: "Primary", isSystem: false),
            Self.application(Self.secondaryApplicationID, name: "Secondary", isSystem: false),
        ]

        try await Self.withFixture(applications: applications) { fixture in
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("terminate")
            ) { access in
                _ = try await access.selectApplication(Self.primaryApplicationID)
                let receipt = try await access.terminateApplication(Self.secondaryApplicationID)
                #expect(receipt.operation == .terminate)
                #expect(receipt.applicationID == Self.secondaryApplicationID)
                #expect(receipt.selectedApplicationID == Self.primaryApplicationID)
                #expect(receipt.sequence == 2)
                #expect(
                    try await access.listApplications().selectedApplicationID
                        == Self.primaryApplicationID
                )
            }
        }
    }

    @Test("Uninstall clears the selected app only after provider success")
    func uninstallSelectedApplication() async throws {
        let installed = try Self.application(
            Self.primaryApplicationID,
            name: "Primary",
            isSystem: false
        )

        try await Self.withFixture(applications: [installed]) { fixture in
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("uninstall")
            ) { access in
                _ = try await access.selectApplication(Self.primaryApplicationID)
                await fixture.provider.setFailure(
                    TrailError(
                        code: .capabilityUnavailable,
                        message: "Injected uninstall failure."
                    ),
                    for: .uninstall
                )

                let error = await Self.captureTrailError {
                    try await access.uninstallApplication(Self.primaryApplicationID)
                }
                #expect(error.code == .capabilityUnavailable)
                let afterFailure = try await access.listApplications()
                #expect(afterFailure.selectedApplicationID == Self.primaryApplicationID)
                #expect(afterFailure.applications.map(\.applicationID) == [Self.primaryApplicationID])

                await fixture.provider.setFailure(nil, for: .uninstall)
                let receipt = try await access.uninstallApplication(Self.primaryApplicationID)
                #expect(receipt.operation == .uninstall)
                #expect(receipt.selectedApplicationID == nil)

                let afterSuccess = try await access.listApplications()
                #expect(afterSuccess.selectedApplicationID == nil)
                #expect(afterSuccess.applications.isEmpty)
            }
        }
    }

    @Test("Install receipt names the installed application and leaves the selection alone")
    func installReceiptCarriesApplicationID() async throws {
        let selected = try Self.application(Self.primaryApplicationID, name: "Primary", isSystem: false)
        try await Self.withFixture(applications: [selected]) { fixture in
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("install")
            ) { access in
                _ = try await access.selectApplication(Self.primaryApplicationID)
                let artifact = URL(fileURLWithPath: "/tmp/Secondary.app")

                await fixture.provider.setInstalledApplicationID(Self.secondaryApplicationID)
                let receipt = try await access.installApplication(at: artifact)
                #expect(receipt.operation == .install)
                #expect(receipt.applicationID == Self.secondaryApplicationID)
                #expect(receipt.selectedApplicationID == Self.primaryApplicationID)

                // A platform that cannot read the identifier still installs, with no ID.
                await fixture.provider.setInstalledApplicationID(nil)
                let unnamed = try await access.installApplication(at: artifact)
                #expect(unnamed.applicationID == nil)
            }
        }
    }

    @Test("Concurrent application mutations execute FIFO and publish ordered receipts")
    func mutationFIFO() async throws {
        try await Self.withFixture(applications: []) { fixture in
            let firstGate = FakeStageBarrier(open: false)
            await fixture.provider.setGate(firstGate, for: .launch)

            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("fifo")
            ) { access in
                let first = Task {
                    try await access.launchApplication(Self.primaryApplicationID)
                }
                await firstGate.waitForArrivals(1)

                let secondSubmitted = FakeStageBarrier()
                let second = Task {
                    await secondSubmitted.arriveAndWait()
                    return try await access.terminateApplication(Self.secondaryApplicationID)
                }
                await secondSubmitted.waitForArrivals(1)
                await Task.yield()
                #expect(await fixture.provider.recordedCalls().map(\.operation) == [.launch])

                await firstGate.open()
                let (firstReceipt, secondReceipt) = try await (first.value, second.value)
                #expect([firstReceipt.sequence, secondReceipt.sequence] == [1, 2])
                #expect(firstReceipt.operation == .launch)
                #expect(secondReceipt.operation == .terminate)
                #expect(firstReceipt.sessionID == secondReceipt.sessionID)
                #expect(firstReceipt.generation == secondReceipt.generation)
                #expect(firstReceipt.selectedApplicationID == Self.primaryApplicationID)
                #expect(secondReceipt.selectedApplicationID == Self.primaryApplicationID)
            }

            #expect(await fixture.provider.recordedCalls().map(\.operation) == [
                .launch,
                .terminate,
            ])
        }
    }

    private enum SelectingMutation: String, CaseIterable, Sendable {
        case launch
        case activate
        case reset

        var providerOperation: FakeApplicationOperation {
            switch self {
            case .launch: .launch
            case .activate: .activate
            case .reset: .reset
            }
        }

        var receiptOperation: ApplicationOperation {
            switch self {
            case .launch: .launch
            case .activate: .activate
            case .reset: .reset
            }
        }

        func perform(
            using access: DeviceSessionAccess,
            applicationID: String
        ) async throws -> ApplicationOperationReceipt {
            switch self {
            case .launch:
                try await access.launchApplication(applicationID)
            case .activate:
                try await access.activateApplication(applicationID)
            case .reset:
                try await access.resetApplication(applicationID)
            }
        }
    }

    private struct Fixture: Sendable {
        let device: DeviceDescriptor
        let provider: FakeApplicationProvider
        let adapter: FakeApplicationAdapter
        let runtime: RuntimeCoordinator

        static func make(applications: [InstalledApplication]) throws -> Fixture {
            let device = try DeviceDescriptor(
                deviceID: DeviceID(
                    namespace: .androidEmulator,
                    nativeIdentifier: "application-contract-device"
                ),
                platform: .android,
                environment: .emulator,
                name: "Application Contract Device",
                runtime: "Android",
                observedState: .started,
                bootIdentity: "application-contract-boot",
                observedMonotonicNanoseconds: 1
            )
            let provider = FakeApplicationProvider(applications: applications)
            let adapter = FakeApplicationAdapter(device: device, provider: provider)
            return Fixture(
                device: device,
                provider: provider,
                adapter: adapter,
                runtime: try RuntimeCoordinator(
                    daemonBootID: "application-contract-daemon",
                    adapters: [adapter],
                    idGenerator: FakeIDGenerator()
                )
            )
        }
    }

    private static func withFixture<Result: Sendable>(
        applications: [InstalledApplication],
        operation: @Sendable (Fixture) async throws -> Result
    ) async throws -> Result {
        let fixture = try Fixture.make(applications: applications)
        do {
            let result = try await operation(fixture)
            let report = await fixture.runtime.shutdown()
            #expect(report.cleanupFailures.isEmpty)
            #expect((await fixture.runtime.sessionSnapshots()).isEmpty)
            return result
        } catch {
            _ = await fixture.runtime.shutdown()
            throw error
        }
    }

    private static func application(
        _ applicationID: String,
        name: String,
        isSystem: Bool
    ) throws -> InstalledApplication {
        try InstalledApplication(
            applicationID: applicationID,
            name: name,
            isSystem: isSystem
        )
    }

    private static func owner(_ suffix: String, kind: SessionClientKind = .test) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: kind,
            clientInstanceID: "application-\(suffix)",
            operation: "application.contract",
            correlationID: "application-correlation-\(suffix)"
        )
    }

    private static func captureTrailError<Result: Sendable>(
        _ operation: @Sendable () async throws -> Result
    ) async -> TrailError {
        do {
            _ = try await operation()
            Issue.record("The operation should have failed with TrailError.")
            return TrailError(code: .internal, message: "Expected failure did not occur.")
        } catch let error as TrailError {
            return error
        } catch {
            Issue.record("Expected TrailError, got \(type(of: error)).")
            return TrailError(code: .internal, message: "Unexpected error type.")
        }
    }
}

private enum FakeApplicationOperation: String, Sendable, Hashable {
    case list
    case install
    case uninstall
    case launch
    case activate
    case terminate
    case reset
    case openURL
}

private struct FakeApplicationCall: Sendable, Hashable {
    let operation: FakeApplicationOperation
    let applicationID: String?
    let artifactURL: URL?
    let launchOptions: ApplicationLaunchOptions?
    let openedURL: URL?

    init(
        operation: FakeApplicationOperation,
        applicationID: String? = nil,
        artifactURL: URL? = nil,
        launchOptions: ApplicationLaunchOptions? = nil,
        openedURL: URL? = nil
    ) {
        self.operation = operation
        self.applicationID = applicationID
        self.artifactURL = artifactURL
        self.launchOptions = launchOptions
        self.openedURL = openedURL
    }
}

private actor FakeApplicationProvider {
    private var applications: [InstalledApplication]
    private var calls: [FakeApplicationCall] = []
    private var failures: [FakeApplicationOperation: TrailError] = [:]
    private var gates: [FakeApplicationOperation: FakeStageBarrier] = [:]
    private var installedApplicationID: String?

    init(applications: [InstalledApplication]) {
        self.applications = applications
    }

    func recordedCalls() -> [FakeApplicationCall] {
        calls
    }

    func setFailure(_ error: TrailError?, for operation: FakeApplicationOperation) {
        failures[operation] = error
    }

    func setInstalledApplicationID(_ applicationID: String?) {
        installedApplicationID = applicationID
    }

    func setGate(_ gate: FakeStageBarrier?, for operation: FakeApplicationOperation) {
        gates[operation] = gate
    }

    func listInstalledApplications() async throws -> [InstalledApplication] {
        try await admit(FakeApplicationCall(operation: .list))
        return applications
    }

    func installApplication(at artifactURL: URL) async throws -> String? {
        try await admit(FakeApplicationCall(operation: .install, artifactURL: artifactURL))
        return installedApplicationID
    }

    func uninstallApplication(_ applicationID: String) async throws {
        try await admit(FakeApplicationCall(
            operation: .uninstall,
            applicationID: applicationID
        ))
        applications.removeAll { $0.applicationID == applicationID }
    }

    func launchApplication(
        _ applicationID: String,
        options: ApplicationLaunchOptions
    ) async throws {
        try await admit(FakeApplicationCall(
            operation: .launch,
            applicationID: applicationID,
            launchOptions: options
        ))
    }

    func activateApplication(_ applicationID: String) async throws {
        try await admit(FakeApplicationCall(
            operation: .activate,
            applicationID: applicationID
        ))
    }

    func terminateApplication(_ applicationID: String) async throws {
        try await admit(FakeApplicationCall(
            operation: .terminate,
            applicationID: applicationID
        ))
    }

    func resetApplication(_ applicationID: String) async throws {
        try await admit(FakeApplicationCall(
            operation: .reset,
            applicationID: applicationID
        ))
    }

    func openApplicationURL(_ url: URL) async throws {
        try await admit(FakeApplicationCall(operation: .openURL, openedURL: url))
    }

    private func admit(_ call: FakeApplicationCall) async throws {
        calls.append(call)
        let failure = failures[call.operation]
        let gate = gates[call.operation]
        if let gate {
            await gate.arriveAndWait()
        }
        if let failure {
            throw failure
        }
    }
}

private struct FakeApplicationConnection: ApplicationConnection {
    let provider: FakeApplicationProvider

    func ping() async throws {}

    func shutdown() async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }

    func listInstalledApplications() async throws -> [InstalledApplication] {
        try await provider.listInstalledApplications()
    }

    func applicationIcon(_ applicationID: String) async throws -> ApplicationIcon {
        try ApplicationIcon(applicationID: applicationID, unavailable: .providerUnavailable)
    }

    func installApplication(at bundleURL: URL) async throws -> String? {
        try await provider.installApplication(at: bundleURL)
    }

    func uninstallApplication(_ applicationID: String) async throws {
        try await provider.uninstallApplication(applicationID)
    }

    func launchApplication(
        _ applicationID: String,
        options: ApplicationLaunchOptions
    ) async throws {
        try await provider.launchApplication(applicationID, options: options)
    }

    func activateApplication(_ applicationID: String) async throws {
        try await provider.activateApplication(applicationID)
    }

    func terminateApplication(_ applicationID: String) async throws {
        try await provider.terminateApplication(applicationID)
    }

    func resetApplication(_ applicationID: String) async throws {
        try await provider.resetApplication(applicationID)
    }

    func openApplicationURL(_ url: URL) async throws {
        try await provider.openApplicationURL(url)
    }
}

private actor FakeApplicationAdapter: SessionAdapter {
    nonisolated let adapterID = "fake-application-adapter"
    nonisolated let namespace: DeviceNamespace = .androidEmulator

    private let device: DeviceDescriptor
    private let provider: FakeApplicationProvider
    private var creationCount = 0

    init(device: DeviceDescriptor, provider: FakeApplicationProvider) {
        self.device = device
        self.provider = provider
    }

    func recordedCreationCount() -> Int {
        creationCount
    }

    func discoverDevices() async throws -> [DeviceDescriptor] {
        [device]
    }

    func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor {
        guard deviceID == device.deviceID else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The fake application device was not found."
            )
        }
        return device
    }

    func createSession(
        for device: DeviceDescriptor,
        token: GenerationToken,
        policy: RuntimePolicy
    ) async throws -> any DeviceSessionConnection {
        creationCount += 1
        return FakeApplicationConnection(provider: provider)
    }

    func recoverSessionAbsence(for deviceID: DeviceID) async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }

    func shutdownAdapter() async -> [CleanupFailure] {
        []
    }
}

extension FakeApplicationConnection {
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
