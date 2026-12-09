import Foundation
import Testing
import TrailIOSDevice
import TrailRuntime
import TrailTools
@testable import TrailIOSDeviceTools

/// P-a: a provider turns a service failure into a `TrailError` INSIDE the Session's borrow, so `SessionSlot` honours
/// `generationIntact` (only a lost tunnel retires the Session). One case per provider, over a real
/// `RuntimeCoordinator` and a physical-looking adapter whose connection throws the scripted failure.
@Suite("Physical iOS device tool call containment")
struct IOSDeviceToolCallTests {
    enum Case: String, CaseIterable, Sendable {
        case performance
        case clipboardRead
        case accessibilityRead
        case locationSet
        case logsExport
        case crashHistory

        /// A passive access (crash evidence) never retires a generation, whatever the failure.
        var retiresOnTunnelLost: Bool { self != .crashHistory }

        /// What a timeout means: a read only got no answer; a change leaves its outcome unknown.
        var timeoutCode: TrailErrorCode { self == .locationSet ? .actionOutcomeUnknown : .timeout }
    }

    @Test("A timeout is the call's own: generationIntact, the Session stays ready", arguments: Case.allCases)
    func timeoutKeepsTheSession(_ testCase: Case) async throws {
        let harness = try await Harness.make(failure: .timeout("no answer"), failServices: testCase == .crashHistory)
        let error = await harness.capture(testCase)

        #expect(error.code == testCase.timeoutCode)
        #expect(error.sparesSession)
        #expect(error.isGenerationIntact)
        #expect(await harness.state() == .ready)
        // The same generation still serves its owner.
        _ = try await harness.handle.access.ping()
        await harness.finish()
    }

    @Test("A lost tunnel is device_disconnected and retires the Session", arguments: Case.allCases)
    func tunnelLostRetires(_ testCase: Case) async throws {
        let harness = try await Harness.make(
            failure: .tunnelLost("link down"),
            failServices: testCase == .crashHistory
        )
        let error = await harness.capture(testCase)

        #expect(error.code == .deviceNotReady)
        #expect(error.isDeviceDisconnection)
        #expect(!error.sparesSession)
        if testCase.retiresOnTunnelLost {
            #expect(await harness.state() != .ready)
        } else {
            #expect(await harness.state() == .ready)
        }
        await harness.finish()
    }

    @Test("An app whose container the device refuses (Settings, a release build) names no dev server and keeps the Session")
    func refusedContainerKeepsTheSession() async throws {
        let harness = try await Harness.make(failure: .refused("ContainerLookupErrorDomain 2"), failServices: false)
        // No throw: the port is simply unknown, and the Mac's live servers are the answer.
        _ = try await IOSDeviceToolsProvider().reactNativeMetroCandidates(
            for: harness.context,
            applicationID: "com.apple.Preferences"
        )
        #expect(await harness.state() == .ready)
        _ = try await harness.handle.access.ping()
        await harness.finish()
    }
}

// MARK: - Harness

private let deviceID: DeviceID = {
    // swiftlint:disable:next force_try
    try! DeviceID(namespace: .iOSDevice, nativeIdentifier: "00008150-0001")
}()

private struct Harness {
    let runtime: RuntimeCoordinator
    let handle: SessionHandle
    let passive: PassiveSessionAccess

    var context: ToolSessionContext { ToolSessionContext(access: handle.access) }

    static func make(failure: IOSDeviceServiceFailure, failServices: Bool) async throws -> Harness {
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .physical,
            name: "iPhone",
            runtime: "iOS 27.2",
            observedState: .started,
            bootIdentity: "boot-physical",
            physicalConnection: PhysicalDeviceConnection(
                transports: [.usb],
                activeTransport: .usb,
                hardwareModel: "iPhone18,1"
            ),
            observedMonotonicNanoseconds: 1
        )
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-tool-call",
            adapters: [ToolsAdapter(device: device, failure: failure, failServices: failServices)]
        )
        var generations = runtime.sessionGenerations(deviceID: deviceID).makeAsyncIterator()
        let handle = try await runtime.openSession(
            deviceID: deviceID,
            owner: try SessionOwnerRequest(
                clientKind: .test,
                clientInstanceID: "tool-call",
                operation: "tool-call.test",
                correlationID: "correlation-tool-call"
            )
        )
        guard case let .ready(passive)? = await generations.next() else {
            throw TrailError(code: .internal, message: "The Session generation was not announced.")
        }
        return Harness(runtime: runtime, handle: handle, passive: passive)
    }

    func state() async -> SessionLifecycleState? {
        await runtime.sessionSnapshots().first { $0.deviceID == deviceID }?.state
    }

    func finish() async {
        await handle.close()
        _ = await runtime.shutdown()
    }

    /// Runs the provider call of `testCase` against the failing device and returns the error it threw.
    func capture(_ testCase: IOSDeviceToolCallTests.Case) async -> TrailError {
        let provider = IOSDeviceToolsProvider()
        let context = context
        let passive = passive
        switch testCase {
        case .performance:
            return await Self.captureTrailError {
                _ = try await provider.samplePerformance(try PerformanceSampleRequest(processID: 1234), for: context)
            }
        case .clipboardRead:
            return await Self.captureTrailError { _ = try await provider.readClipboard(for: context) }
        case .accessibilityRead:
            return await Self.captureTrailError {
                _ = try await provider.accessibilitySettings(mode: .full, for: context)
            }
        case .locationSet:
            return await Self.captureTrailError {
                try await SessionCallConfirmation.$isConfirmed.withValue(true) {
                    try await provider.setLocation(
                        try LocationCoordinates(latitude: -23.55, longitude: -46.63),
                        for: context
                    )
                }
            }
        case .logsExport:
            return await Self.captureTrailError {
                // The backfill reads the in-memory ring; the export is the logs call that reaches the device.
                _ = try await provider.exportLogArchive(
                    try LogArchiveExportRequest(destinationDirectory: NSTemporaryDirectory()),
                    for: context
                )
            }
        case .crashHistory:
            return await Self.captureTrailError {
                _ = try await provider.history(CrashWatchTarget(deviceID: deviceID, session: passive))
            }
        }
    }

    static func captureTrailError(_ body: @Sendable () async throws -> Void) async -> TrailError {
        do {
            try await body()
            Issue.record("Expected a TrailError")
        } catch let error as TrailError {
            return error
        } catch {
            Issue.record("Expected a TrailError, got \(error)")
        }
        return TrailError(code: .internal, message: "No TrailError thrown.")
    }
}

/// A physical-looking adapter whose Session connection serves the device tools and fails every call with `failure`.
private struct ToolsAdapter: SessionAdapter {
    let device: DeviceDescriptor
    let failure: IOSDeviceServiceFailure
    /// `deviceServices()` itself throws (the crash provider borrows only that).
    let failServices: Bool

    var adapterID: String { "tool-call-ios-device" }
    var namespace: DeviceNamespace { .iOSDevice }

    func discoverDevices() async throws -> [DeviceDescriptor] { [device] }

    func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor {
        guard deviceID == device.deviceID else {
            throw TrailError(code: .deviceNotFound, message: "Unknown device.")
        }
        return device
    }

    func createSession(
        for device: DeviceDescriptor,
        token: GenerationToken,
        policy: RuntimePolicy
    ) async throws -> any DeviceSessionConnection {
        var state = FakeIOSDeviceState.Script()
        state.failure = failure
        var logs = FakeIOSDeviceLogs.Script()
        logs.failure = failure
        return ToolsConnection(
            state: FakeIOSDeviceState(state),
            logs: FakeIOSDeviceLogs(logs),
            servicesFailure: failServices ? failure : nil
        )
    }

    func recoverSessionAbsence(for deviceID: DeviceID) async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }

    func shutdownAdapter() async -> [CleanupFailure] { [] }
}

/// One connection for every tool domain, over the scripted fakes. `DeviceRestoring` because a location change writes
/// the restore ledger before it changes anything.
private struct ToolsConnection: DeviceRestoring, IOSDeviceStateToolsConnection, IOSDeviceLogsConnection,
    IOSDeviceCrashConnection
{
    let state: FakeIOSDeviceState
    let logs: FakeIOSDeviceLogs
    let servicesFailure: IOSDeviceServiceFailure?
    // Both the logs and the state protocols default `attachments` (and logs/crash default the rest); one witness
    // here removes the ambiguity.
    let activity = IOSDeviceActivitySignal()
    let attachments = IOSDeviceGenerationAttachments()
    func selectedApplicationID() async -> String? { nil }

    func ping() async throws {}
    func shutdown() async -> SessionTeardownReport { SessionTeardownReport(resourceAbsenceProven: true) }
    func restore(_ entry: DeviceRestoreEntry) async throws {}

    func deviceServices() throws -> any IOSDeviceServices {
        if let servicesFailure { throw servicesFailure }
        return logs
    }

    func logServices() throws -> any IOSDeviceLogServices { logs }
    func locationServices() throws -> any IOSDeviceLocationServices { try state.locationServices() }
    func clipboardServices() throws -> any IOSDeviceClipboardServices { try state.clipboardServices() }
    func configurationServices() throws -> any IOSDeviceConfigurationServices { try state.configurationServices() }
    func performanceServices() throws -> any IOSDevicePerformanceServices { try state.performanceServices() }
    func sendTouchContacts(_ contacts: [IOSDeviceTouchContact]) async throws {
        try await state.sendTouchContacts(contacts)
    }
    var offeredServices: [String] { state.offeredServices }
    var expectedExits: IOSDeviceExpectedExits { IOSDeviceExpectedExits() }
}
