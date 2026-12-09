import Foundation
import Testing
import TrailIOSDevice
import TrailIOSSimulator
import TrailRuntime
import TrailTools
@testable import TrailIOSDeviceTools

// swiftlint:disable:next force_try
private let deviceID = try! DeviceID(namespace: .iOSDevice, nativeIdentifier: "00008130-001C")

private let exampleApp = IOSDeviceInstalledApp(
    bundleIdentifier: "com.example.app",
    name: "Example",
    path: "/private/var/containers/Bundle/Application/X/Example.app"
)

private func collect(
    _ subscription: LogFollowProviderSubscription,
    count: Int
) async throws -> [LogFollowProviderEvent] {
    var received: [LogFollowProviderEvent] = []
    for try await event in subscription.events {
        received.append(event)
        if received.count == count { break }
    }
    return received
}

@Suite("Physical iOS device logs")
struct IOSDeviceLogsToolProviderTests {
    @Test("Follow of the whole device streams without a pid filter and maps batches to entries")
    func followsTheWholeDevice() async throws {
        let fake = FakeIOSDeviceLogs()
        let subscription = try await IOSDeviceToolsProvider.openFollow(
            try LogFollowRequest(scope: .device),
            connection: fake,
            deviceID: deviceID
        )
        #expect(fake.calls.streamPIDs == [nil])

        try fake.push(batch: IOSDeviceLogBatch(entries: [
            .sample(level: "error", message: "boom"),
            .sample(level: "debug", message: "tick", subsystem: nil),
        ]))
        let received = try await collect(subscription, count: 2)
        guard case let .entry(first) = received[0], case let .entry(second) = received[1] else {
            Issue.record("Expected two entries")
            return
        }
        #expect(first.message == "boom")
        #expect(first.severity == .error)
        #expect(first.subsystem == "com.example.app")
        #expect(first.processID == 412)
        #expect(second.severity == .debug)
        #expect(second.tag == "net")
        await subscription.close()
        #expect(fake.channels.first?.closeCount == 1)
    }

    @Test("Counts the library reports are told before the entries of the batch")
    func tellsDropsBeforeTheBatch() async throws {
        let fake = FakeIOSDeviceLogs()
        let subscription = try await IOSDeviceToolsProvider.openFollow(
            try LogFollowRequest(scope: .device),
            connection: fake,
            deviceID: deviceID
        )
        try fake.push(batch: IOSDeviceLogBatch(entries: [.sample()], dropped: 5, malformed: 2))
        let received = try await collect(subscription, count: 3)
        #expect(received[0] == .dropped(try LogFollowDrop(count: 5, reason: .bufferOverflow)))
        #expect(received[1] == .dropped(try LogFollowDrop(count: 2, reason: .malformedSourceLine)))
        if case .entry = received[2] {} else { Issue.record("Expected the entry last") }
        await subscription.close()
    }

    @Test("An unreadable element is one malformed drop, not a failure")
    func unreadableElementIsADrop() async throws {
        let fake = FakeIOSDeviceLogs()
        let subscription = try await IOSDeviceToolsProvider.openFollow(
            try LogFollowRequest(scope: .device),
            connection: fake,
            deviceID: deviceID
        )
        fake.push(.element(Data("{\"nope\":1}".utf8)))
        let received = try await collect(subscription, count: 1)
        #expect(received == [.dropped(try LogFollowDrop(count: 1, reason: .malformedSourceLine))])
        await subscription.close()
    }

    @Test("Application follow filters on the device by the app's main process")
    func followsOneApplication() async throws {
        let fake = FakeIOSDeviceLogs(.init(
            apps: [exampleApp],
            processes: [
                .init(pid: 900, executable: "file:///private/var/containers/Bundle/Application/X/Example.app/PlugIns/Share.appex/Share"),
                .init(pid: 412, executable: "file:///private/var/containers/Bundle/Application/X/Example.app/Example"),
            ]
        ))
        let subscription = try await IOSDeviceToolsProvider.openFollow(
            try LogFollowRequest(scope: .application, applicationID: "com.example.app"),
            connection: fake,
            deviceID: deviceID
        )
        #expect(fake.calls.streamPIDs == [412])
        await subscription.close()
    }

    @Test("An application that is not running, or not installed, is its own error")
    func applicationNotRunningOrInstalled() async throws {
        let notRunning = FakeIOSDeviceLogs(.init(apps: [exampleApp]))
        await #expect(throws: TrailError.self) {
            _ = try await IOSDeviceToolsProvider.openFollow(
                try LogFollowRequest(scope: .application, applicationID: "com.example.app"),
                connection: notRunning,
                deviceID: deviceID
            )
        }
        do {
            _ = try await IOSDeviceToolsProvider.resolveProcessID(
                "com.example.app", connection: notRunning, deviceID: deviceID
            )
            Issue.record("Expected application_not_running")
        } catch let error as TrailError {
            #expect(error.code == .applicationNotRunning)
        }
        do {
            _ = try await IOSDeviceToolsProvider.resolveProcessID(
                "com.other.app", connection: notRunning, deviceID: deviceID
            )
            Issue.record("Expected application_not_installed")
        } catch let error as TrailError {
            #expect(error.code == .applicationNotInstalled)
        }
        #expect(notRunning.calls.streamPIDs.isEmpty)
    }

    @Test("The channel ending with a failure ends the stream with a Trail error")
    func endedWithFailure() async throws {
        let fake = FakeIOSDeviceLogs()
        let subscription = try await IOSDeviceToolsProvider.openFollow(
            try LogFollowRequest(scope: .device),
            connection: fake,
            deviceID: deviceID
        )
        fake.push(.ended(.unavailable("tunnel gone")))
        do {
            for try await _ in subscription.events {}
            Issue.record("Expected the stream to throw")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
            #expect(error.retryable)
            #expect(error.isGenerationIntact)
        }
        await subscription.close()
    }

    @Test("A failed open surfaces the service failure")
    func failedOpen() async throws {
        let fake = FakeIOSDeviceLogs(.init(failure: .unsupported("no relay")))
        do {
            _ = try await IOSDeviceToolsProvider.openFollow(
                try LogFollowRequest(scope: .device),
                connection: fake,
                deviceID: deviceID
            )
            Issue.record("Expected a failure")
        } catch let failure as IOSDeviceServiceFailure {
            #expect(failure == .unsupported("no relay"))
            let mapped = IOSDeviceLogsErrors.trailError(failure, operation: "log follow", deviceID: deviceID)
            #expect(mapped.code == .capabilityUnavailable)
        }
    }

    @Test("The export asks the device for the archive of the lookback window and nothing else")
    func exportsTheArchive() async throws {
        let fake = FakeIOSDeviceLogs(.init(archiveBytes: 2_048))
        let destination = URL(fileURLWithPath: "/tmp/trail-test.tar")
        let since = Date(timeIntervalSince1970: 1_764_000_000)
        let bytes = try await IOSDeviceToolsProvider.exportArchive(
            connection: fake,
            since: since,
            destination: destination,
            sizeLimitBytes: 4_096
        )
        #expect(bytes == 2_048)
        #expect(fake.calls.archives.count == 1)
        #expect(fake.calls.archives[0].since == since)
        #expect(fake.calls.archives[0].sizeLimit == 4_096)
        #expect(fake.calls.archives[0].destination == destination)
    }

    @Test("An application-scoped backfill resolves installed apps whether running or closed, and rejects missing apps")
    func resolvesTheBackfillTarget() async throws {
        let running = FakeIOSDeviceLogs(.init(
            apps: [exampleApp],
            processes: [.init(pid: 412, executable: "/private/var/containers/Bundle/Application/X/Example.app/Example")]
        ))
        let runningTarget = try await IOSDeviceToolsProvider.backfillTarget(
            try LogBackfillRequest(scope: .application, applicationID: "com.example.app"),
            connection: running,
            deviceID: deviceID
        )
        #expect(runningTarget == .init(processID: 412, bundlePath: exampleApp.path))

        let closed = FakeIOSDeviceLogs(.init(apps: [exampleApp]))
        let closedTarget = try await IOSDeviceToolsProvider.backfillTarget(
            try LogBackfillRequest(scope: .application, applicationID: "com.example.app"),
            connection: closed,
            deviceID: deviceID
        )
        #expect(closedTarget == .init(processID: nil, bundlePath: exampleApp.path))

        do {
            _ = try await IOSDeviceToolsProvider.backfillTarget(
                try LogBackfillRequest(scope: .application, applicationID: "com.missing.app"),
                connection: closed,
                deviceID: deviceID
            )
            Issue.record("Expected application_not_installed")
        } catch let error as TrailError {
            #expect(error.code == .applicationNotInstalled)
        }

        let deviceTarget = try await IOSDeviceToolsProvider.backfillTarget(
            try LogBackfillRequest(scope: .device),
            connection: running,
            deviceID: deviceID
        )
        #expect(deviceTarget == .init(processID: nil, bundlePath: nil))
        #expect(running.calls.archives.isEmpty)
    }

    @Test("Backfill of an installed application that exited returns captured lines from the generation's ring")
    func backfillsClosedApplicationFromRing() async throws {
        let now = Date(timeIntervalSince1970: 1_764_000_050)
        let fake = FakeIOSDeviceLogs(.init(apps: [exampleApp]))
        let policy = IOSDeviceToolsPolicy()
        let ring = IOSDeviceLogRing.of(fake, policy: policy, now: { now })
        let subscription = try await IOSDeviceToolsProvider.openFollow(
            try LogFollowRequest(scope: .device),
            connection: fake,
            deviceID: deviceID,
            ring: ring
        )
        try fake.push(batch: IOSDeviceLogBatch(entries: [
            .sample(pid: 412, level: "fault", message: "crash reason"),
            IOSDeviceLogEntry(
                pid: 901,
                threadId: 9,
                timestampMicros: 1_764_000_000_200_000,
                level: "info",
                process: "Other",
                processPath: "/private/var/containers/Bundle/Application/Y/Other.app/Other",
                message: "noise"
            ),
        ]))
        // Drain the follow stream so the pump has finished appending both entries to the ring.
        _ = try await collect(subscription, count: 2)

        let request = try LogBackfillRequest(scope: .application, applicationID: "com.example.app", lookbackSeconds: 300)
        let target = try await IOSDeviceToolsProvider.backfillTarget(request, connection: fake, deviceID: deviceID)
        let since = now.addingTimeInterval(-TimeInterval(request.lookbackSeconds))
        let read = ring.read(since: since, processID: target.processID, bundlePath: target.bundlePath, limit: request.limit)
        let payload = IOSDeviceToolsProvider.addingRedactionDiagnostic(
            to: IOSDeviceToolsProvider.backfillPayload(read, request: request, since: since)
        )

        #expect(payload.entries.map(\.message) == ["crash reason"])
        #expect(payload.coverageStart == now)
        #expect(payload.diagnostics.map(\.code) == ["ios_device_log_backfill_partial"])
        await subscription.close()
    }

    @Test("A backfill that read <private> values says so")
    func redactionDiagnostic() throws {
        let redacted = IOSDeviceLogRecordMapper.entry(from: .sample(message: "user <private> signed in"))
        let plain = IOSDeviceLogRecordMapper.entry(from: .sample(message: "ok"))
        let payload = IOSDeviceToolsProvider.addingRedactionDiagnostic(
            to: LogBackfillProviderPayload(entries: [redacted, plain, redacted])
        )
        #expect(payload.diagnostics.map(\.code) == ["ios_device_log_values_redacted"])
        #expect(payload.diagnostics.first?.fields == [.init(key: "count", value: "2")])
        let untouched = IOSDeviceToolsProvider.addingRedactionDiagnostic(
            to: LogBackfillProviderPayload(entries: [plain])
        )
        #expect(untouched.diagnostics.isEmpty)
    }
}

@Suite("Physical iOS device log mapping")
struct IOSDeviceLogMappingTests {
    @Test("A record maps to the neutral model with an ISO timestamp and the device's levels")
    func mapsARecord() {
        let entry = IOSDeviceLogRecordMapper.entry(from: .sample(level: "fault"))
        #expect(entry.severity == .critical)
        #expect(entry.sourceLevel == "fault")
        #expect(entry.processID == 412)
        #expect(entry.threadID == 7)
        #expect(entry.process == "Example")
        #expect(entry.sourceTimestamp?.hasPrefix("2025-11-24T") == true)
        #expect(entry.raw.contains("\"message\":\"hello\""))
        #expect(IOSDeviceLogRecordMapper.severity(level: "other") == .unknown)
        #expect(IOSDeviceLogRecordMapper.severity(level: "notice") == .notice)
    }

    @Test("The main process is the one whose executable sits directly in the app directory")
    func resolvesTheMainProcess() {
        let apps = [exampleApp]
        let processes = [
            IOSDeviceProcess(pid: 30, executable: "file:///private/var/containers/Bundle/Application/X/Example.app/PlugIns/W.appex/W"),
            IOSDeviceProcess(pid: 20, executable: "file:///var/containers/Bundle/Application/X/Example.app/Example"),
            IOSDeviceProcess(pid: 10, executable: "file:///private/var/containers/Bundle/Application/Y/Other.app/Other"),
            IOSDeviceProcess(pid: 5, executable: nil),
        ]
        let found = IOSDeviceApplicationProcessResolver.resolve(
            bundleIdentifier: "com.example.app", apps: apps, processes: processes
        )
        #expect(found.pid == 20)
        #expect(found.isInstalled)
        let missing = IOSDeviceApplicationProcessResolver.resolve(
            bundleIdentifier: "com.nope", apps: apps, processes: processes
        )
        #expect(missing.pid == nil)
        #expect(!missing.isInstalled)
        #expect(IOSDeviceApplicationProcessResolver.normalized("file:///private/var/a%20b/") == "/var/a b")
    }

    @Test("The policy keeps the raw tail within the request and the maximum")
    func policyBounds() throws {
        let policy = IOSDeviceToolsPolicy()
        let small = try LogBackfillRequest(scope: .device, limit: 10)
        #expect(policy.rawTailCapacity(for: small) == 1_000)
        let large = try LogBackfillRequest(scope: .device, limit: LogBackfillLimits.maximumLimit)
        #expect(policy.rawTailCapacity(for: large) == LogBackfillLimits.maximumLimit + 2)
        #expect(policy.logArchiveSizeLimitBytes == 64 * 1_024 * 1_024)
    }

    @Test("A batch decodes from the library's JSON")
    func decodesABatch() throws {
        let json = """
        {"entries":[{"pid":1,"threadId":2,"timestampMicros":3,"level":"info","process":"p","processPath":"/x/p",\
        "image":"i","subsystem":null,"category":null,"message":"m","truncated":true}],"dropped":4,"malformed":0}
        """
        let batch = try IOSDeviceLogBatch.decode(Data(json.utf8))
        #expect(batch.dropped == 4)
        #expect(batch.entries.first?.truncated == true)
        #expect(batch.entries.first?.subsystem == nil)
    }
}
