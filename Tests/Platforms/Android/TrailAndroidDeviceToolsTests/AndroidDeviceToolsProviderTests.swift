import Foundation
import Testing
@testable import TrailAndroidDeviceTools
import TrailAndroidShared
import TrailAndroidToolsShared
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools

@Suite("Physical Android Tools over the Session's adb route")
struct AndroidDeviceToolsProviderTests {
    @Test("the catalog offers the shared adb + Runner Tools and none of the Emulator-only ones")
    func catalogIsTheSharedSet() async throws {
        try await withDeviceToolsFixture { fixture in
            let catalog = try await fixture.provider.capabilities(for: fixture.context)
            let ids = Set(catalog.map(\.id))
            #expect(ids.isSuperset(of: [
                .logs, .performance, .screenReader, .accessibility, .clipboard,
                .permissions, .appData, .regional,
            ]))
            #expect(ids.contains(.location))
            #expect(ids.isDisjoint(with: [.camera, .biometrics]))
            let clipboard = try #require(catalog.first { $0.id == .clipboard })
            #expect(clipboard.status == .ready)
        }
    }

    @Test("network is unavailable as physical_unsupported")
    func networkCapabilityIsUnavailablePhysicalUnsupported() async throws {
        try await withDeviceToolsFixture { fixture in
            let catalog = try await fixture.provider.capabilities(for: fixture.context)
            let network = try #require(catalog.first { $0.id == .network })
            #expect(network.status == .unavailable)
            #expect(network.operations.map(\.id) == ["clear", "configure", "probe"])
            #expect(network.operations.allSatisfy { $0.status == .unavailable })
            #expect(network.diagnostic?.code == "physical_unsupported")
            #expect(network.diagnostic?.message == AndroidDeviceToolsProvider.networkUnsupportedMessage)
        }
    }

    @Test("a Tool reads the clipboard through the Session's Runner")
    func clipboardThroughTheSession() async throws {
        try await withDeviceToolsFixture(clipboard: "order 1234") { fixture in
            let text = try await fixture.provider.readClipboard(for: fixture.context)
            #expect(text == "order 1234")
        }
    }

    @Test("a clipboard write without confirmation changes nothing and records nothing")
    func clipboardWriteNeedsConfirmation() async throws {
        try await withDeviceToolsFixture(clipboard: "order 1234") { fixture in
            do {
                try await fixture.provider.writeClipboard("new text", for: fixture.context)
                Issue.record("expected confirmation_required")
            } catch let error as TrailError {
                #expect(error.code == .confirmationRequired)
                #expect(error.details.contains { $0.key == "effect" && $0.value == "clipboard.write" })
            }
            #expect(try await fixture.provider.readClipboard(for: fixture.context) == "order 1234")
            #expect(try fixture.ledger.entries(for: fixture.context.deviceID).isEmpty)
        }
    }

    @Test("a confirmed clipboard write records the text the device had, read now, before writing")
    func clipboardWriteRecordsOriginal() async throws {
        try await withDeviceToolsFixture(clipboard: "order 1234") { fixture in
            try await SessionCallConfirmation.$isConfirmed.withValue(true) {
                try await fixture.provider.writeClipboard("first", for: fixture.context)
            }
            // Confirmed once per Session; the ledger keeps the first original.
            try await fixture.provider.writeClipboard("second", for: fixture.context)
            #expect(try await fixture.provider.readClipboard(for: fixture.context) == "second")
            let entry = try #require(try fixture.ledger.entries(for: fixture.context.deviceID).first)
            #expect(entry.key == .clipboardText)
            #expect(entry.lifetime == .session)
            let original = try JSONDecoder().decode(AndroidClipboardRestore.self, from: entry.original)
            #expect(original.text == "order 1234")
        }
    }

    @Test("an accessibility change without confirmation runs no command and records nothing")
    func accessibilityChangeNeedsConfirmation() async throws {
        try await withDeviceToolsFixture { fixture in
            do {
                _ = try await fixture.provider.applyAccessibilitySetting(
                    key: .reduceMotion,
                    value: "on",
                    for: fixture.context
                )
                Issue.record("expected confirmation_required")
            } catch let error as TrailError {
                #expect(error.code == .confirmationRequired)
                #expect(error.details.contains { $0.key == "effect" && $0.value == "accessibility.settings.change" })
            }
            #expect(try fixture.ledger.entries(for: fixture.context.deviceID).isEmpty)
        }
    }

    @Test("the adb target is the Session generation's own route and boot")
    func targetComesFromTheSession() async throws {
        try await withDeviceToolsFixture { fixture in
            let instance = try await fixture.provider.requireInstance(for: fixture.context)
            #expect(instance.serial == "192.168.0.7:5555")
            #expect(instance.bootIdentity == AndroidDeviceToolsFixture.bootIdentity)
            try await fixture.provider.confirmInstance(instance, for: fixture.context)
        }
    }

    @Test("a route that reports another boot fails as deviceChanged")
    func rebootUnderTheSessionIsDeviceChanged() async throws {
        try await withDeviceToolsFixture(targetBootIdentity: "another-boot") { fixture in
            await #expect(throws: TrailError.self) {
                _ = try await fixture.provider.requireInstance(for: fixture.context)
            }
            do {
                _ = try await fixture.provider.requireInstance(for: fixture.context)
            } catch let error as TrailError {
                #expect(error.code == .deviceChanged || error.code == .sessionStale)
            }
        }
    }

    @Test("the provider serves the physical Android namespace")
    func servesThePhysicalNamespace() throws {
        let provider = AndroidDeviceToolsProvider(
            adbExecutablePath: "/test/adb",
            dataDirectory: FileManager.default.temporaryDirectory,
            commandExecutor: AndroidDeviceToolsNoCommands(),
            crashInstances: { _ in throw TrailError(code: .deviceNotFound, message: "none") }
        )
        #expect(provider.namespace == .androidDevice)
        #expect(provider.providerID == "android-device-tools")
    }

    @Test("the crash watch follows the Session the phone has, and reads the apps through it")
    func crashWatchGoesThroughTheSession() async throws {
        try await withDeviceToolsFixture { fixture in
            #expect(fixture.provider.requiresSession)
            let deviceID = fixture.context.deviceID
            var generations = fixture.runtime.sessionGenerations(deviceID: deviceID).makeAsyncIterator()
            guard case let .ready(session)? = await generations.next() else {
                Issue.record("Expected the live generation")
                return
            }
            let applications = try await fixture.provider.installedApplications(
                CrashWatchTarget(deviceID: deviceID, session: session)
            )
            #expect(applications.map(\.applicationID) == ["com.example.app"])
        }
    }

    @Test("without a Session the crash watch asks for no app list")
    func crashWatchWithoutASession() async throws {
        try await withDeviceToolsFixture { fixture in
            let target = CrashWatchTarget(deviceID: fixture.context.deviceID)
            do {
                _ = try await fixture.provider.installedApplications(target)
                Issue.record("expected device_not_ready")
            } catch let error as TrailError {
                #expect(error.code == .deviceNotReady)
            }
        }
    }

    @Test("without adb every operation is unavailable, never a crash")
    func withoutADB() async throws {
        try await withDeviceToolsFixture(adbPath: nil) { fixture in
            await #expect(throws: TrailError.self) {
                _ = try await fixture.provider.requireInstance(for: fixture.context)
            }
            let catalog = try await fixture.provider.capabilities(for: fixture.context)
            let logs = try #require(catalog.first { $0.id == .logs })
            #expect(logs.status == .unavailable)
        }
    }
}

// MARK: Fixture

struct AndroidDeviceToolsNoCommands: AndroidCommandExecuting {
    func run(_ command: AndroidCommand, timeoutNanoseconds _: UInt64) async throws -> AndroidCommandResult {
        AndroidCommandResult(termination: .exited(0), standardOutput: "", standardError: "")
    }
}

actor AndroidDeviceToolsProbeConnection:
    DeviceSessionConnection,
    AndroidToolsTargetConnection,
    AndroidRunnerClipboardToolsConnection,
    ApplicationConnection,
    DeviceRestoring
{
    private let instance: AndroidRunningInstance
    private var clipboard: String

    init(instance: AndroidRunningInstance, clipboard: String) {
        self.instance = instance
        self.clipboard = clipboard
    }

    func ping() {}

    func shutdown() -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }

    func androidToolsTarget() -> AndroidRunningInstance { instance }

    func confirmAndroidToolsTarget(_ expected: AndroidRunningInstance) throws {
        guard expected == instance else {
            throw TrailError(code: .deviceChanged, message: "changed", retryable: true)
        }
    }

    /// The restore itself is covered by the connection's own tests; the Tool only has to record.
    func restore(_: DeviceRestoreEntry) {}

    func listInstalledApplications() throws -> [InstalledApplication] {
        [try InstalledApplication(applicationID: "com.example.app", name: "Example App", isSystem: false)]
    }

    func applicationIcon(_: String) throws -> ApplicationIcon { throw Self.unused }
    func installApplication(at _: URL) throws -> String? { throw Self.unused }
    func uninstallApplication(_: String) throws { throw Self.unused }
    func launchApplication(_: String, options _: ApplicationLaunchOptions) throws { throw Self.unused }
    func activateApplication(_: String) throws { throw Self.unused }
    func terminateApplication(_: String) throws { throw Self.unused }
    func resetApplication(_: String) throws { throw Self.unused }
    func applicationDetails(_: String, includeDataSize _: Bool) throws -> ApplicationDetails { throw Self.unused }
    func clearApplicationData(_: String) throws { throw Self.unused }
    func exportApplication(_: String, to _: URL) throws -> [URL] { throw Self.unused }
    func openApplicationURL(_: URL) throws { throw Self.unused }

    private static let unused = TrailError(code: .capabilityUnavailable, message: "The probe does not serve it.")

    func supportsClipboardTools() -> Bool { true }
    func supportsClipboardWrite() -> Bool { true }
    func readClipboard() -> String { clipboard }
    func writeClipboard(_ text: String) -> Int {
        clipboard = text
        return text.utf8.count
    }
}

struct AndroidDeviceToolsProbeAdapter: SessionAdapter {
    let adapterID = "android-device-tools-probe"
    let namespace = DeviceNamespace.androidDevice
    let device: DeviceDescriptor
    let connection: AndroidDeviceToolsProbeConnection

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
        policy _: RuntimePolicy
    ) async throws -> any DeviceSessionConnection {
        connection
    }

    func recoverSessionAbsence(for _: DeviceID) async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }

    func shutdownAdapter() async -> [CleanupFailure] { [] }
}

func withDeviceToolsFixture(
    clipboard: String = "seed",
    targetBootIdentity: String = AndroidDeviceToolsFixture.bootIdentity,
    adbPath: String? = "/test/adb",
    executor: any AndroidCommandExecuting = AndroidDeviceToolsNoCommands(),
    _ body: (AndroidDeviceToolsFixture) async throws -> Void
) async throws {
    let fixture = try await AndroidDeviceToolsFixture.make(
        clipboard: clipboard,
        targetBootIdentity: targetBootIdentity,
        adbPath: adbPath,
        executor: executor
    )
    try await closingOnExit(fixture.close) { try await body(fixture) }
}

struct AndroidDeviceToolsFixture {
    static let bootIdentity = "6c1f0b6e-0c2d-4f3e-9a8b-7d6e5f4a3b2c"

    let runtime: RuntimeCoordinator
    let handle: SessionHandle
    let provider: AndroidDeviceToolsProvider
    let ledger: InMemoryDeviceRestoreLedger

    var context: ToolSessionContext { ToolSessionContext(access: handle.access) }

    fileprivate static func make(
        clipboard: String,
        targetBootIdentity: String,
        adbPath: String?,
        executor: any AndroidCommandExecuting
    ) async throws -> Self {
        let deviceID = try DeviceID(namespace: .androidDevice, nativeIdentifier: "ZY22K3LMNP")
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .android,
            environment: .physical,
            name: "moto g54",
            runtime: "Android 15",
            observedState: .started,
            bootIdentity: bootIdentity,
            sessionReadiness: .ready,
            physicalConnection: PhysicalDeviceConnection(
                transports: [.network],
                activeTransport: .network,
                hardwareModel: "moto g54 5G"
            ),
            observedMonotonicNanoseconds: 1
        )
        let connection = AndroidDeviceToolsProbeConnection(
            instance: AndroidRunningInstance(
                deviceID: deviceID,
                serial: "192.168.0.7:5555",
                bootIdentity: targetBootIdentity
            ),
            clipboard: clipboard
        )
        let ledger = InMemoryDeviceRestoreLedger()
        let runtime = try RuntimeCoordinator(
            daemonBootID: "android-device-tools-tests",
            adapters: [AndroidDeviceToolsProbeAdapter(device: device, connection: connection)],
            restoreLedger: ledger
        )
        let owner = try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "android-device-tools-tests",
            operation: "tools.device",
            correlationID: "android-device-tools-tests"
        )
        let handle = try await runtime.openSession(deviceID: deviceID, owner: owner)
        let provider = AndroidDeviceToolsProvider(
            adbExecutablePath: adbPath,
            dataDirectory: FileManager.default.temporaryDirectory
                .appendingPathComponent("android-device-tools-\(UUID().uuidString)", isDirectory: true),
            commandExecutor: executor,
            crashInstances: { _ in throw TrailError(code: .deviceNotFound, message: "none") }
        )
        return Self(runtime: runtime, handle: handle, provider: provider, ledger: ledger)
    }

    func close() async {
        await handle.close()
        _ = await runtime.shutdown()
    }
}
