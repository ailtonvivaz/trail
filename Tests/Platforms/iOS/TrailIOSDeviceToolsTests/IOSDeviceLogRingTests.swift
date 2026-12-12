import Foundation
import Synchronization
import Testing
import TrailIOSDevice
import TrailIOSSimulator
import TrailRuntime
import TrailTools
@testable import TrailIOSDeviceTools

// swiftlint:disable:next force_try
private let deviceID = try! DeviceID(namespace: .iOSDevice, nativeIdentifier: "00008130-001C")

/// A clock the test moves.
private final class TestClock: Sendable {
    private let current: Mutex<Date>
    init(_ start: Date) { current = Mutex(start) }
    var now: Date { current.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { current.withLock { $0 = $0.addingTimeInterval(seconds) } }
}

private let start = Date(timeIntervalSince1970: 1_764_000_000)

private func batch(_ messages: [String], pid: UInt32 = 412) -> IOSDeviceLogBatch {
    IOSDeviceLogBatch(entries: messages.enumerated().map { index, message in
        IOSDeviceLogEntry(
            pid: pid,
            threadId: 7,
            timestampMicros: 1_764_000_000_000_000 + Int64(index) * 1_000,
            level: "info",
            process: "Example",
            message: message
        )
    })
}

private func makeRing(_ clock: TestClock, lines: Int = 20_000, bytes: Int = 16 * 1_024 * 1_024) -> IOSDeviceLogRing {
    IOSDeviceLogRing(maximumLines: lines, maximumBytes: bytes, now: { clock.now })
}

@Suite("Physical iOS device log ring")
struct IOSDeviceLogRingTests {
    @Test("A 300 s backfill over a ring that covers 40 s returns those lines, coverageStart and the partial diagnostic")
    func partialCoverage() throws {
        let clock = TestClock(start)
        let ring = makeRing(clock)
        _ = ring.begin(pid: nil)
        ring.append(batch: batch(["a"]))
        clock.advance(20)
        ring.append(batch: batch(["b"]))
        clock.advance(19)
        ring.append(batch: batch(["c"]))
        clock.advance(1)

        let request = try LogBackfillRequest(scope: .device, lookbackSeconds: 300)
        let since = clock.now.addingTimeInterval(-300)
        let read = ring.read(since: since, processID: nil, limit: request.limit)
        let payload = IOSDeviceToolsProvider.backfillPayload(read, request: request, since: since)

        #expect(payload.entries.map(\.message) == ["a", "b", "c"])
        #expect(payload.coverageStart == start)
        #expect(!payload.truncated)
        let partial = try #require(payload.diagnostics.first { $0.code == "ios_device_log_backfill_partial" })
        #expect(partial.fields.contains(.init(key: "requestedSeconds", value: "300")))
        #expect(partial.fields.contains(.init(key: "coveredSeconds", value: "40")))
    }

    @Test("A lookback inside the coverage is not partial")
    func fullCoverage() throws {
        let clock = TestClock(start)
        let ring = makeRing(clock)
        _ = ring.begin(pid: nil)
        ring.append(batch: batch(["a"]))
        clock.advance(60)
        let request = try LogBackfillRequest(scope: .device, lookbackSeconds: 30)
        let since = clock.now.addingTimeInterval(-30)
        let payload = IOSDeviceToolsProvider.backfillPayload(
            ring.read(since: since, processID: nil, limit: request.limit), request: request, since: since
        )
        #expect(payload.entries.isEmpty)
        #expect(payload.diagnostics.isEmpty)
        #expect(payload.coverageStart == start)
    }

    @Test("With no feed open the ring sees nothing now: coverage starts at the read")
    func noFeed() throws {
        let clock = TestClock(start)
        let ring = makeRing(clock)
        let feed = ring.begin(pid: nil)
        ring.append(batch: batch(["a"]))
        ring.end(feed)
        clock.advance(10)
        let read = ring.read(since: start, processID: nil, limit: 10)
        #expect(read.entries.map(\.message) == ["a"])
        #expect(read.coverageStart == clock.now)
    }

    @Test("A process feed covers its own pid only; a device-wide feed covers every pid")
    func feedScope() {
        let clock = TestClock(start)
        let ring = makeRing(clock)
        _ = ring.begin(pid: 412)
        clock.advance(5)
        #expect(ring.read(since: start, processID: 412, limit: 1).coverageStart == start)
        #expect(ring.read(since: start, processID: 999, limit: 1).coverageStart == clock.now)
        #expect(ring.read(since: start, processID: nil, limit: 1).coverageStart == clock.now)
        _ = ring.begin(pid: nil)
        #expect(ring.read(since: start, processID: 999, limit: 1).coverageStart == clock.now)
    }

    @Test("The ring keeps the newest lines within its bounds and coverage moves past what it dropped")
    func eviction() {
        let clock = TestClock(start)
        let ring = makeRing(clock, lines: 3)
        _ = ring.begin(pid: nil)
        clock.advance(1)
        for message in ["1", "2", "3"] {
            ring.append(batch: batch([message]))
            clock.advance(1)
        }
        ring.append(batch: batch(["4"]))
        let read = ring.read(since: start, processID: nil, limit: 10)
        #expect(read.entries.map(\.message) == ["2", "3", "4"])
        #expect(read.coverageStart > start)
    }

    @Test("The limit keeps the newest entries and counts the rest as dropped")
    func limit() throws {
        let clock = TestClock(start)
        let ring = makeRing(clock)
        _ = ring.begin(pid: nil)
        ring.append(batch: batch((1 ... 5).map(String.init)))
        let request = try LogBackfillRequest(scope: .device, limit: 2)
        let since = clock.now.addingTimeInterval(-30)
        let payload = IOSDeviceToolsProvider.backfillPayload(
            ring.read(since: since, processID: nil, limit: request.limit), request: request, since: since
        )
        #expect(payload.entries.map(\.message) == ["4", "5"])
        #expect(payload.droppedLineCount == 3)
        #expect(payload.truncated)
    }

    @Test("The same line from two feeds is kept once")
    func duplicates() {
        let clock = TestClock(start)
        let ring = makeRing(clock)
        _ = ring.begin(pid: nil)
        _ = ring.begin(pid: 412)
        ring.append(batch: batch(["same"]))
        ring.append(batch: batch(["same"]))
        #expect(ring.read(since: start, processID: nil, limit: 10).entries.count == 1)
    }

    @Test("A line over the public bounds is counted as dropped, not returned")
    func oversizedLine() throws {
        let clock = TestClock(start)
        let ring = makeRing(clock)
        _ = ring.begin(pid: nil)
        ring.append(batch: batch([String(repeating: "x", count: LogBackfillLimits.maximumMessageBytes + 1), "ok"]))
        let request = try LogBackfillRequest(scope: .device)
        let since = clock.now.addingTimeInterval(-30)
        let payload = IOSDeviceToolsProvider.backfillPayload(
            ring.read(since: since, processID: nil, limit: request.limit), request: request, since: since
        )
        #expect(payload.entries.map(\.message) == ["ok"])
        #expect(payload.droppedLineCount == 1)
    }

    @Test("An open follow feeds the ring, and no archive is requested from the device")
    func followFeedsTheRingWithoutTheArchive() async throws {
        let clock = TestClock(start)
        let fake = FakeIOSDeviceLogs()
        let policy = IOSDeviceToolsPolicy()
        let ring = IOSDeviceLogRing.of(fake, policy: policy, now: { clock.now })
        let subscription = try await IOSDeviceToolsProvider.openFollow(
            try LogFollowRequest(scope: .device),
            connection: fake,
            deviceID: deviceID,
            ring: ring
        )
        try fake.push(batch: batch(["one", "two"]))
        clock.advance(40)

        let request = try LogBackfillRequest(scope: .device, lookbackSeconds: 300)
        let since = clock.now.addingTimeInterval(-300)
        let payload = IOSDeviceToolsProvider.backfillPayload(
            ring.read(since: since, processID: nil, limit: request.limit), request: request, since: since
        )
        #expect(payload.entries.map(\.message) == ["one", "two"])
        #expect(payload.diagnostics.map(\.code) == ["ios_device_log_backfill_partial"])
        #expect(fake.calls.archives.isEmpty)

        await subscription.close()
        // After the follow closed the ring stops claiming to see the device.
        clock.advance(5)
        #expect(ring.read(since: since, processID: nil, limit: 10).coverageStart == clock.now)
        #expect(fake.calls.archives.isEmpty)
    }

    @Test("The ring belongs to the connection's generation: same connection, same ring")
    func ringIsPerConnection() {
        let clock = TestClock(start)
        let fake = FakeIOSDeviceLogs()
        let policy = IOSDeviceToolsPolicy()
        let first = IOSDeviceLogRing.of(fake, policy: policy, now: { clock.now })
        let second = IOSDeviceLogRing.of(fake, policy: policy, now: { clock.now })
        let other = IOSDeviceLogRing.of(FakeIOSDeviceLogs(), policy: policy, now: { clock.now })
        #expect(first === second)
        #expect(first !== other)
    }

    @Test("An application backfill still returns captured lines after the process exits, excluding extensions and other apps")
    func closedApplicationBackfill() throws {
        let clock = TestClock(start)
        let ring = makeRing(clock)
        let appBundle = "/private/var/containers/Bundle/Application/X/Example.app"
        let appFeed = ring.begin(pid: 412)
        ring.append(batch: IOSDeviceLogBatch(entries: [
            IOSDeviceLogEntry(
                pid: 412,
                threadId: 1,
                timestampMicros: 1_764_000_000_000_000,
                level: "info",
                process: "Example",
                processPath: "\(appBundle)/Example",
                message: "before exit"
            ),
            IOSDeviceLogEntry(
                pid: 900,
                threadId: 2,
                timestampMicros: 1_764_000_000_001_000,
                level: "info",
                process: "Share",
                processPath: "\(appBundle)/PlugIns/Share.appex/Share",
                message: "extension line"
            ),
            IOSDeviceLogEntry(
                pid: 901,
                threadId: 3,
                timestampMicros: 1_764_000_000_002_000,
                level: "info",
                process: "Other",
                processPath: "/private/var/containers/Bundle/Application/Y/Other.app/Other",
                message: "other app line"
            ),
        ]))
        clock.advance(20)
        // The process exited, so the companion ended its pid feed.
        ring.end(appFeed)
        clock.advance(5)

        let request = try LogBackfillRequest(scope: .application, applicationID: "com.example.app", lookbackSeconds: 300)
        let since = clock.now.addingTimeInterval(-300)
        let read = ring.read(since: since, processID: nil, bundlePath: appBundle, limit: request.limit)
        let payload = IOSDeviceToolsProvider.backfillPayload(read, request: request, since: since)

        #expect(payload.entries.map(\.message) == ["before exit"])
        #expect(payload.coverageStart == clock.now)
        #expect(payload.diagnostics.map(\.code) == ["ios_device_log_backfill_partial"])
    }

    @Test("An application backfill includes lines from an earlier crashed pid when the app relaunched")
    func crashedAndRelaunchedApplicationBackfill() throws {
        let clock = TestClock(start)
        let ring = makeRing(clock)
        let appBundle = "/private/var/containers/Bundle/Application/X/Example.app"
        let firstFeed = ring.begin(pid: 412)
        ring.append(batch: IOSDeviceLogBatch(entries: [
            IOSDeviceLogEntry(
                pid: 412,
                threadId: 1,
                timestampMicros: 1_764_000_000_000_000,
                level: "fault",
                process: "Example",
                processPath: "\(appBundle)/Example",
                message: "crashing line"
            ),
        ]))
        ring.end(firstFeed)
        clock.advance(2)
        _ = ring.begin(pid: 500)
        ring.append(batch: IOSDeviceLogBatch(entries: [
            IOSDeviceLogEntry(
                pid: 500,
                threadId: 1,
                timestampMicros: 1_764_000_002_000_000,
                level: "info",
                process: "Example",
                processPath: "\(appBundle)/Example",
                message: "relaunched line"
            ),
        ]))

        let since = clock.now.addingTimeInterval(-30)
        let read = ring.read(since: since, processID: 500, bundlePath: appBundle, limit: 10)
        #expect(read.entries.map(\.message) == ["crashing line", "relaunched line"])
        #expect(read.coverageStart == start.addingTimeInterval(2))
    }

    @Test("A closed application with no captured entries returns an empty payload with coverageStart")
    func closedApplicationWithNoEntries() throws {
        let clock = TestClock(start)
        let ring = makeRing(clock)
        let request = try LogBackfillRequest(scope: .application, applicationID: "com.example.app", lookbackSeconds: 60)
        let since = clock.now.addingTimeInterval(-60)

        let read = ring.read(
            since: since,
            processID: nil,
            bundlePath: "/private/var/containers/Bundle/Application/X/Example.app",
            limit: request.limit
        )
        let payload = IOSDeviceToolsProvider.backfillPayload(read, request: request, since: since)
        #expect(payload.entries.isEmpty)
        #expect(payload.coverageStart == clock.now)
        #expect(payload.diagnostics.map(\.code) == ["ios_device_log_backfill_partial"])
    }
}

// MARK: - Export

/// Answers the `tar` unpack the way the host does: creates nothing itself (the reader makes the directory).
private final class RecordingExecutor: SimulatorCommandExecuting, Sendable {
    private let commands = Mutex<[SimulatorCommand]>([])
    var runs: [SimulatorCommand] { commands.withLock { $0 } }

    func run(_ command: SimulatorCommand, timeoutNanoseconds: UInt64) async throws -> SimulatorCommandResult {
        commands.withLock { $0.append(command) }
        return SimulatorCommandResult(termination: .exited(0), standardOutput: "", standardError: "")
    }

    func start(_ command: SimulatorCommand) -> any SimulatorRunningCommand {
        fatalError("The export never starts a long-running command.")
    }
}

@Suite("Physical iOS device log export")
struct IOSDeviceLogExportTests {
    @Test("The export writes the archive directory through the device's archive, once")
    func writesTheLogArchive() async throws {
        let fake = FakeIOSDeviceLogs(.init(archiveBytes: 4_096))
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-export-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let archive = try IOSDeviceToolsProvider.availableArchiveURL(in: directory, deviceID: deviceID, at: start)
        #expect(archive.lastPathComponent.hasPrefix("device-00008130-001C-"))
        #expect(archive.pathExtension == "logarchive")

        let tar = directory.appendingPathComponent("device.tar")
        let bytes = try await IOSDeviceToolsProvider.exportArchive(
            connection: fake,
            since: Date(timeIntervalSince1970: 0),
            destination: tar,
            sizeLimitBytes: 1_024 * 1_024
        )
        let executor = RecordingExecutor()
        try await HostLogArchiveReader(executor: executor)
            .unpack(archiveTar: tar, into: archive, timeoutNanoseconds: 1_000_000_000)

        #expect(bytes == 4_096)
        #expect(fake.calls.archives.count == 1)
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: archive.path, isDirectory: &isDirectory) && isDirectory.boolValue)
        #expect(executor.runs.first?.arguments == ["-xf", tar.path, "-C", archive.path])
    }

    @Test("An export never replaces an earlier one: the name is numbered")
    func numbersTheName() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-export-name-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try IOSDeviceToolsProvider.availableArchiveURL(in: directory, deviceID: deviceID, at: start)
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        let second = try IOSDeviceToolsProvider.availableArchiveURL(in: directory, deviceID: deviceID, at: start)
        #expect(first != second)
        #expect(second.lastPathComponent.hasSuffix("-2.logarchive"))
    }

    @Test("The request refuses a relative destination and a lookback below one second")
    func validatesTheRequest() {
        #expect(throws: TrailError.self) { try LogArchiveExportRequest(destinationDirectory: "relative/dir") }
        #expect(throws: TrailError.self) { try LogArchiveExportRequest(lookbackSeconds: 0, destinationDirectory: "/tmp") }
        #expect((try? LogArchiveExportRequest(lookbackSeconds: 5, destinationDirectory: "/tmp")) != nil)
    }
}

// MARK: - Companion

private final class CompanionTestConnection: DeviceSessionConnection, IOSDeviceLogsConnection, IOSDeviceServices,
    IOSDeviceLogServices, Sendable
{
    private struct State: Sendable {
        var selectedApplicationID: String?
        var selectedApplicationReads = 0
        var apps: [IOSDeviceInstalledApp] = []
        var processes: [IOSDeviceProcess] = []
        var installedAppsReads = 0
        var runningProcessesReads = 0
        var resolveFailure: IOSDeviceServiceFailure?
        var streamPIDs: [UInt32?] = []
        var logChannels: [FakeIOSDeviceLogs.Channel] = []
    }

    private let state = Mutex(State())
    let attachments = IOSDeviceGenerationAttachments()
    let activity = IOSDeviceActivitySignal()
    let channels = FakeIOSDeviceChannels()

    init(
        selectedApplicationID: String? = nil,
        apps: [IOSDeviceInstalledApp] = [],
        processes: [IOSDeviceProcess] = [],
        resolveFailure: IOSDeviceServiceFailure? = nil
    ) {
        state.withLock {
            $0.selectedApplicationID = selectedApplicationID
            $0.apps = apps
            $0.processes = processes
            $0.resolveFailure = resolveFailure
        }
    }

    var selectedApplicationReads: Int { state.withLock { $0.selectedApplicationReads } }
    var installedAppsReads: Int { state.withLock { $0.installedAppsReads } }
    var runningProcessesReads: Int { state.withLock { $0.runningProcessesReads } }
    var streamPIDs: [UInt32?] { state.withLock { $0.streamPIDs } }
    var logChannels: [FakeIOSDeviceLogs.Channel] { state.withLock { $0.logChannels } }

    func update(
        selectedApplicationID: String?? = nil,
        apps: [IOSDeviceInstalledApp]? = nil,
        processes: [IOSDeviceProcess]? = nil,
        resolveFailure: IOSDeviceServiceFailure?? = nil
    ) {
        state.withLock { state in
            if let selectedApplicationID { state.selectedApplicationID = selectedApplicationID }
            if let apps { state.apps = apps }
            if let processes { state.processes = processes }
            if let resolveFailure { state.resolveFailure = resolveFailure }
        }
    }

    func ping() async throws {}
    func shutdown() async -> SessionTeardownReport { SessionTeardownReport(resourceAbsenceProven: true) }

    func selectedApplicationID() async -> String? {
        state.withLock { state in
            state.selectedApplicationReads += 1
            return state.selectedApplicationID
        }
    }

    func deviceServices() throws -> any IOSDeviceServices { self }
    func logServices() throws -> any IOSDeviceLogServices { self }

    func openLogStream(
        pid: UInt32?,
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel {
        let channel = FakeIOSDeviceLogs.Channel()
        state.withLock { state in
            state.streamPIDs.append(pid)
            state.logChannels.append(channel)
        }
        return channel
    }

    func writeLogArchive(since: Date, sizeLimitBytes: UInt64, to destination: URL) async throws -> Int {
        throw IOSDeviceServiceFailure.unsupported("unused in companion tests")
    }

    func installedApps(includeHidden: Bool) async throws -> [IOSDeviceInstalledApp] {
        try state.withLock { state in
            state.installedAppsReads += 1
            if let failure = state.resolveFailure { throw failure }
            return state.apps
        }
    }

    func runningProcesses() async throws -> [IOSDeviceProcess] {
        try state.withLock { state in
            state.runningProcessesReads += 1
            if let failure = state.resolveFailure { throw failure }
            return state.processes
        }
    }

    func openTerminationMonitor(
        pid: UInt32,
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel {
        try await channels.openTerminationMonitor(pid: pid, events: events)
    }

    func launchApp(
        bundleIdentifier: String,
        arguments: [String],
        environment: [String: String],
        terminateExisting: Bool
    ) async throws -> IOSDeviceLaunchedProcess {
        throw IOSDeviceServiceFailure.unsupported("unused in companion tests")
    }

    func signalProcess(pid: UInt32, signal: IOSDeviceSignal) async throws -> IOSDeviceSignalDelivery {
        throw IOSDeviceServiceFailure.unsupported("unused in companion tests")
    }

    func uninstallApp(bundleIdentifier: String) async throws {
        throw IOSDeviceServiceFailure.unsupported("unused in companion tests")
    }

    func installApp(at url: URL) async throws {
        throw IOSDeviceServiceFailure.unsupported("unused in companion tests")
    }

    func appDetails(bundleIdentifier: String) async throws -> IOSDeviceAppDetails {
        throw IOSDeviceServiceFailure.unsupported("unused in companion tests")
    }

    func appIcon(bundleIdentifier: String, side: Int) async throws -> IOSDeviceAppIcon {
        throw IOSDeviceServiceFailure.unsupported("unused in companion tests")
    }

    func listFiles(domain: IOSDeviceFileDomain, path: String) async throws -> [String] {
        throw IOSDeviceServiceFailure.unsupported("unused in companion tests")
    }

    func pullFile(domain: IOSDeviceFileDomain, path: String, to destination: URL) async throws -> Int {
        throw IOSDeviceServiceFailure.unsupported("unused in companion tests")
    }
}

private struct CompanionTestAdapter: SessionAdapter {
    let device: DeviceDescriptor
    let connection: CompanionTestConnection

    var adapterID: String { "log-companion-test" }
    var namespace: DeviceNamespace { .iOSDevice }

    func discoverDevices() async throws -> [DeviceDescriptor] { [device] }

    func resolveDevice(_ target: DeviceID) async throws -> DeviceDescriptor {
        guard target == device.deviceID else {
            throw TrailError(code: .deviceNotFound, message: "Unknown device.")
        }
        return device
    }

    func createSession(
        for device: DeviceDescriptor,
        token: GenerationToken,
        policy: RuntimePolicy
    ) async throws -> any DeviceSessionConnection {
        connection
    }

    func recoverSessionAbsence(for deviceID: DeviceID) async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }

    func shutdownAdapter() async -> [CleanupFailure] { [] }
}

private struct CompanionHarness {
    struct ClockRead: Equatable {
        let elapsed: TimeInterval
        let installedAppsReads: Int
    }

    let clock: TestClock
    let connection: CompanionTestConnection
    let runtime: RuntimeCoordinator
    let handle: SessionHandle
    let companionTask: Task<Void, Never>

    static func make(
        selectedApplicationID: String? = "com.example.app",
        apps: [IOSDeviceInstalledApp] = [
            IOSDeviceInstalledApp(
                bundleIdentifier: "com.example.app",
                name: "Example",
                path: "/private/var/containers/Bundle/Application/X/Example.app"
            ),
        ],
        processes: [IOSDeviceProcess] = [],
        resolveFailure: IOSDeviceServiceFailure? = nil,
        failureCooldown: TimeInterval = 10,
        clockReads: AsyncStream<ClockRead>.Continuation? = nil
    ) async throws -> CompanionHarness {
        let clock = TestClock(start)
        let connection = CompanionTestConnection(
            selectedApplicationID: selectedApplicationID,
            apps: apps,
            processes: processes,
            resolveFailure: resolveFailure
        )
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .physical,
            name: "iPhone",
            runtime: "iOS 27.3",
            observedState: .started,
            bootIdentity: "boot-companion",
            physicalConnection: PhysicalDeviceConnection(
                transports: [.usb],
                activeTransport: .usb,
                hardwareModel: "iPhone16,1"
            ),
            observedMonotonicNanoseconds: 1
        )
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-companion-test",
            adapters: [CompanionTestAdapter(device: device, connection: connection)]
        )
        let companion = IOSDeviceLogCompanion(failureCooldown: failureCooldown) { [weak connection] in
            let instant = clock.now
            if let clockReads, let connection {
                clockReads.yield(ClockRead(
                    elapsed: instant.timeIntervalSince(start),
                    installedAppsReads: connection.installedAppsReads
                ))
            }
            return instant
        }
        let generations = runtime.sessionGenerations(deviceID: deviceID)
        let companionTask = Task { await companion.run(generations: generations) }
        let handle = try await runtime.openSession(
            deviceID: deviceID,
            owner: try SessionOwnerRequest(
                clientKind: .test,
                clientInstanceID: "companion-test",
                operation: "logs.companion.test",
                correlationID: "correlation-companion-test"
            )
        )
        return CompanionHarness(
            clock: clock,
            connection: connection,
            runtime: runtime,
            handle: handle,
            companionTask: companionTask
        )
    }

    func eventually(timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    func finish() async {
        await handle.close()
        _ = await runtime.shutdown()
        companionTask.cancel()
        await companionTask.value
    }
}

@Suite("Physical iOS device log companion")
struct IOSDeviceLogCompanionTests {
    @Test("With a stream open for the selected app, activity.fire() does not re-read installedApps or runningProcesses")
    func activityDoesNotReResolveWhileStreamIsOpen() async throws {
        let harness = try await CompanionHarness.make(
            processes: [
                .init(pid: 412, executable: "file:///private/var/containers/Bundle/Application/X/Example.app/Example"),
            ]
        )

        #expect(try await harness.eventually { harness.connection.streamPIDs == [412] })
        #expect(harness.connection.installedAppsReads == 1)
        #expect(harness.connection.runningProcessesReads == 1)

        for _ in 0..<3 {
            let before = harness.connection.selectedApplicationReads
            harness.connection.activity.fire()
            #expect(try await harness.eventually { harness.connection.selectedApplicationReads > before })
        }

        #expect(harness.connection.installedAppsReads == 1)
        #expect(harness.connection.runningProcessesReads == 1)
        #expect(harness.connection.streamPIDs == [412])
        #expect(harness.connection.logChannels.first?.closeCount == 0)
        await harness.finish()
    }

    @Test("Clearing selectedApplicationID closes the open stream without calling installedApps or runningProcesses")
    func clearingSelectedApplicationClosesStreamLocally() async throws {
        let harness = try await CompanionHarness.make(
            processes: [
                .init(pid: 412, executable: "file:///private/var/containers/Bundle/Application/X/Example.app/Example"),
            ]
        )

        #expect(try await harness.eventually { harness.connection.streamPIDs == [412] })
        harness.connection.update(selectedApplicationID: .some(nil))
        harness.connection.activity.fire()

        #expect(try await harness.eventually { harness.connection.logChannels.first?.closeCount == 1 })
        #expect(harness.connection.installedAppsReads == 1)
        #expect(harness.connection.runningProcessesReads == 1)
        await harness.finish()
    }

    @Test(
        "After a resolvedPID failure, activity.fire() within the cooldown does not retry until the clock advances",
        .timeLimit(.minutes(1))
    )
    func failureCooldownThrottlesRetries() async throws {
        let clockReads = AsyncStream<CompanionHarness.ClockRead>.makeStream()
        var reads = clockReads.stream.makeAsyncIterator()
        let harness = try await CompanionHarness.make(
            resolveFailure: .timeout("appservice timed out"),
            failureCooldown: 10,
            clockReads: clockReads.continuation
        )

        // The companion samples the clock when it records the failure and checks each activity.
        #expect(await reads.next() == .init(elapsed: 0, installedAppsReads: 1))

        harness.clock.advance(5)
        harness.connection.activity.fire()
        #expect(await reads.next() == .init(elapsed: 5, installedAppsReads: 1))

        harness.clock.advance(5)
        harness.connection.update(
            processes: [
                .init(pid: 412, executable: "file:///private/var/containers/Bundle/Application/X/Example.app/Example"),
            ],
            resolveFailure: .some(nil)
        )
        harness.connection.activity.fire()
        #expect(await reads.next() == .init(elapsed: 10, installedAppsReads: 1))

        #expect(try await harness.eventually { harness.connection.streamPIDs == [412] })
        #expect(harness.connection.installedAppsReads == 2)
        #expect(harness.connection.runningProcessesReads == 1)
        await harness.finish()
    }

    @Test("When the followed process terminates, the companion closes the old stream and resolves the relaunched pid")
    func terminationMonitorTriggersReResolve() async throws {
        let harness = try await CompanionHarness.make(
            processes: [
                .init(pid: 412, executable: "file:///private/var/containers/Bundle/Application/X/Example.app/Example"),
            ]
        )

        #expect(try await harness.eventually {
            harness.connection.streamPIDs == [412] && harness.connection.channels.watchedPids == [412]
        })

        harness.connection.update(processes: [
            .init(pid: 500, executable: "file:///private/var/containers/Bundle/Application/X/Example.app/Example"),
        ])
        harness.connection.channels.terminate(pid: 412, signal: 9)

        #expect(try await harness.eventually { harness.connection.streamPIDs == [412, 500] })
        #expect(harness.connection.logChannels[0].closeCount == 1)
        #expect(harness.connection.installedAppsReads == 2)
        #expect(harness.connection.runningProcessesReads == 2)
        await harness.finish()
    }
}
