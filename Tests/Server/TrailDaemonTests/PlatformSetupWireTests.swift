import Foundation
import Synchronization
import Testing
import TrailAPITypes
import TrailRuntime
import TrailRuntimeTestSupport

@testable import TrailDaemon

/// Platform setup on the wire: the contract mapping (every enum value), the four routes and the
/// `platformSetup` topic, all over a fake provider (no Xcode, no download).
@Suite("Platform setup wire", .timeLimit(.minutes(1)))
struct PlatformSetupWireTests {
    // MARK: Mapping

    @Test("Every reason, step, phase, outcome and block maps to the wire and survives JSON")
    func mappingCoversEveryValue() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000.25)
        let end = Date(timeIntervalSince1970: 1_800_000_060.5)
        var jobs: [PlatformSetupJobState] = []
        for phase in PlatformSetupPhase.allCases {
            jobs.append(PlatformSetupJobState(
                id: "job-\(phase.rawValue)",
                platform: .iOS,
                steps: PlatformSetupStepKind.allCases,
                phase: phase,
                bytesDone: 10,
                bytesTotal: 100,
                bytesPerSecond: 2.5,
                consecutiveFailures: 1,
                startedAt: start,
                updatedAt: end,
                stepIndex: 1,
                resumable: true,
                bytesResumedFrom: 4_000
            ))
        }
        var outcomes: [PlatformSetupOutcome] = [.succeeded, .cancelled, .interrupted]
        outcomes += PlatformSetupFailureClass.allCases.map { .failed($0) }
        for (index, outcome) in outcomes.enumerated() {
            jobs.append(PlatformSetupJobState(
                id: "done-\(index)",
                platform: .android,
                steps: [.download],
                phase: .preparing,
                outcome: outcome,
                startedAt: start,
                updatedAt: end
            ))
        }
        var entries: [PlatformSetupEntry] = []
        for (index, reason) in PlatformSetupReason.allCases.enumerated() {
            entries.append(PlatformSetupEntry(
                platform: index.isMultiple(of: 2) ? .iOS : .android,
                status: PlatformSetupStatus.allCases[index % PlatformSetupStatus.allCases.count],
                reason: reason,
                toolchain: PlatformToolchainFact(name: "Xcode", version: "27.2", path: "/Applications/Xcode.app"),
                system: PlatformSystemFact(name: "iOS", version: "27.2", build: "24B114", installed: false),
                device: PlatformDeviceFact(name: "iPhone 18 Pro", modelID: "com.apple.CoreSimulator.X", exists: false),
                plan: [
                    PlatformSetupStep(
                        kind: .download,
                        downloadBytes: 9_000_000_000,
                        peakDiskBytes: 11_900_000_000,
                        blockedBy: .insufficientDisk(needBytes: 11_900_000_000, freeBytes: 9_000_000_000)
                    ),
                    PlatformSetupStep(kind: .install, blockedBy: .toolchain(reason: reason)),
                    PlatformSetupStep(kind: .createDevice),
                    PlatformSetupStep(
                        kind: .install,
                        blockedBy: .deviceInUse(deviceID: "emulator-5554"),
                        component: "platform-tools"
                    ),
                ],
                job: jobs[index % jobs.count],
                licenses: [PlatformSetupLicense(id: "android-sdk-license", accepted: index.isMultiple(of: 2))],
                components: [
                    PlatformComponentFact(
                        id: "platform-tools", installed: true, version: "37.0.1", path: "/opt/homebrew/bin/adb"),
                    PlatformComponentFact(id: "emulator", installed: false),
                ]
            ))
        }
        entries.append(PlatformSetupEntry(platform: .iOS, status: .ready))
        let snapshot = PlatformSetupSnapshot(
            platforms: entries,
            disk: HostDiskSpace(freeBytes: 123_456_789_012, volume: "/")
        )

        let wire = DaemonPlatformSetupWire.response(snapshot, correlationID: "c", protocolVersion: .current)
        #expect(wire.platforms.count == entries.count)
        #expect(wire.disk.freeBytes == 123_456_789_012)
        #expect(wire.platforms[0].reason?.rawValue == PlatformSetupReason.allCases[0].rawValue)
        #expect(wire.platforms[0].plan[0].blockedBy?.kind.rawValue == "insufficient_disk")
        #expect(wire.platforms[0].plan[0].blockedBy?.needBytes == 11_900_000_000)
        #expect(wire.platforms[0].plan[1].blockedBy?.kind.rawValue == "toolchain")
        #expect(wire.platforms.last?.reason == nil)
        #expect(wire.platforms[0].plan[3].blockedBy?.kind.rawValue == "device_in_use")
        #expect(wire.platforms[0].plan[3].blockedBy?.deviceId == "emulator-5554")
        #expect(wire.platforms[0].plan[3].component == "platform-tools")
        #expect(wire.platforms[0].plan[0].component == nil)
        #expect(wire.platforms[0].licenses == [.init(id: "android-sdk-license", accepted: true)])
        #expect(wire.platforms.last?.licenses == [])
        // Components travel as {id, installed, version?, path?}; an entry without any sends an empty list.
        #expect(wire.platforms[0].components == [
            .init(id: "platform-tools", installed: true, version: "37.0.1", path: "/opt/homebrew/bin/adb"),
            .init(id: "emulator", installed: false),
        ])
        #expect(wire.platforms.last?.components == [])

        // Every job the mapping can produce encodes and decodes as the generated schema.
        let encoded = try JSONEncoder().encode(wire)
        let decoded = try JSONDecoder().decode(Components.Schemas.PlatformSetupResponse.self, from: encoded)
        #expect(decoded == wire)

        for job in jobs {
            let mapped = DaemonPlatformSetupWire.job(job)
            #expect(mapped.id == job.id)
            #expect(mapped.phase.rawValue == job.phase.rawValue)
            #expect(mapped.startedAtMilliseconds == 1_800_000_000_250)
            #expect(mapped.updatedAtMilliseconds == 1_800_000_060_500)
            #expect(mapped.stepIndex == job.stepIndex)
            #expect(mapped.resumable == job.resumable)
            #expect(mapped.bytesResumedFrom == job.bytesResumedFrom)
            switch job.outcome {
            case nil:
                #expect(mapped.outcome == nil && mapped.failureClass == nil)
            case .succeeded:
                #expect(mapped.outcome?.rawValue == "succeeded" && mapped.failureClass == nil)
            case .cancelled:
                #expect(mapped.outcome?.rawValue == "cancelled" && mapped.failureClass == nil)
            case .interrupted:
                #expect(mapped.outcome?.rawValue == "interrupted" && mapped.failureClass == nil)
            case let .failed(failure):
                #expect(mapped.outcome?.rawValue == "failed")
                #expect(mapped.failureClass?.rawValue == failure.rawValue)
            }
        }
    }

    // MARK: Routes

    @Test("GET answers the detected entry and the disk")
    func getSnapshot() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let output = try await fixture.handler.getPlatformSetup(.init(headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText)))
        guard case let .ok(ok) = output else { throw Failure.unexpected(output) }
        let body = try ok.body.json
        #expect(body.platforms.count == 1)
        #expect(body.platforms[0].platform == .ios)
        #expect(body.platforms[0].status.rawValue == "needs_action")
        #expect(body.platforms[0].reason?.rawValue == "runtime_missing")
        #expect(body.platforms[0].plan.map(\.kind.rawValue) == ["download", "install", "create_device"])
        #expect(body.disk.freeBytes == Fixture.freeBytes)
        #expect(body.metadata.correlationId == "corr-platform-setup")
    }

    @Test("Start without confirm refuses with the plan; with confirm it makes one job, a second start answers the same")
    func startConfirmAndIdempotence() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let headers = Operations.StartPlatformSetup.Input.Headers(xTrailProtocolVersion: DaemonWireProtocol.currentText)

        let refused = try await fixture.handler.startPlatformSetup(.init(
            headers: headers,
            body: .json(.init(platform: .ios, confirm: false))
        ))
        guard case let .default(_, failure) = refused else { throw Failure.unexpected(refused) }
        let error = try failure.body.json.error
        #expect(error.code.rawValue == "confirmation_required")
        #expect(error.details.contains { $0.key == "downloadBytes" && $0.value == "9000000000" })
        #expect(error.details.contains { $0.key == "steps" && $0.value == "download,install,create_device" })

        let started = try await fixture.handler.startPlatformSetup(.init(
            headers: headers,
            body: .json(.init(platform: .ios, confirm: true, build: "24B114", model: "com.apple.CoreSimulator.X"))
        ))
        guard case let .ok(first) = started else { throw Failure.unexpected(started) }
        let job = try first.body.json.job
        #expect(job.platform == .ios)
        #expect(job.outcome == nil)
        #expect(job.steps.map(\.rawValue) == ["download", "install", "create_device"])

        let again = try await fixture.handler.startPlatformSetup(.init(
            headers: headers,
            body: .json(.init(platform: .ios, confirm: true, build: "24B114", model: "com.apple.CoreSimulator.X"))
        ))
        guard case let .ok(second) = again else { throw Failure.unexpected(again) }
        #expect(try second.body.json.job.id == job.id)

        // Another request while this one runs is refused, never silently joined.
        let other = try await fixture.handler.startPlatformSetup(.init(
            headers: headers,
            body: .json(.init(platform: .ios, confirm: true))
        ))
        guard case let .default(_, otherFailure) = other else { throw Failure.unexpected(other) }
        let otherError = try otherFailure.body.json.error
        #expect(otherError.code.rawValue == "capability_unavailable")
        #expect(otherError.details.contains { $0.key == "reason" && $0.value == "setup_already_running" })

        let cancelled = try await fixture.handler.cancelPlatformSetup(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(platform: .ios))
        ))
        guard case let .ok(done) = cancelled else { throw Failure.unexpected(cancelled) }
        let ended = try #require(try done.body.json.job)
        #expect(ended.id == job.id)
        #expect(ended.outcome?.rawValue == "cancelled")

        let nothing = try await fixture.handler.cancelPlatformSetup(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(platform: .android))
        ))
        guard case let .ok(none) = nothing else { throw Failure.unexpected(nothing) }
        #expect(try none.body.json.job == nil)
        await fixture.application.platformSetup.cancelAllForShutdown()
    }

    @Test("Start carries acceptedLicenses and systemVersion; a missing license refuses with license_required")
    func startLicensesAndSystemVersion() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        fixture.provider.set(PlatformSetupEntry(
            platform: .iOS,
            status: .needsAction,
            reason: .toolsMissing,
            plan: [PlatformSetupStep(kind: .download, component: "platform-tools")],
            licenses: [PlatformSetupLicense(id: "android-sdk-license", accepted: false)]
        ))
        let headers = Operations.StartPlatformSetup.Input.Headers(xTrailProtocolVersion: DaemonWireProtocol.currentText)

        let refused = try await fixture.handler.startPlatformSetup(.init(
            headers: headers,
            body: .json(.init(platform: .ios, confirm: true))
        ))
        guard case let .default(_, failure) = refused else { throw Failure.unexpected(refused) }
        let error = try failure.body.json.error
        #expect(error.code.rawValue == "license_required")
        #expect(error.details.contains { $0.key == "licenses" && $0.value == "android-sdk-license" })

        let started = try await fixture.handler.startPlatformSetup(.init(
            headers: headers,
            body: .json(.init(
                platform: .ios,
                confirm: true,
                acceptedLicenses: ["android-sdk-license"],
                systemVersion: "36"
            ))
        ))
        guard case .ok = started else { throw Failure.unexpected(started) }
        // The job runs in the daemon's own task: wait for the provider to be called.
        for _ in 0..<200 where fixture.provider.lastInput == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(fixture.provider.lastInput?.acceptedLicenses == ["android-sdk-license"])
        #expect(fixture.provider.lastInput?.systemVersion == "36")
        await fixture.application.platformSetup.cancelAllForShutdown()
    }

    @Test("The license route answers the provider's text; an unknown id is target_not_found")
    func licenseRoute() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        fixture.provider.licenses = ["android-sdk-license": "Terms and conditions"]

        let found = try await fixture.handler.getPlatformSetupLicense(.init(
            path: .init(id: "android-sdk-license"),
            query: .init(platform: .ios),
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText)
        ))
        guard case let .ok(ok) = found else { throw Failure.unexpected(found) }
        let body = try ok.body.json
        #expect(body.id == "android-sdk-license")
        #expect(body.text == "Terms and conditions")
        #expect(body.metadata.correlationId == "corr-platform-setup")

        let missing = try await fixture.handler.getPlatformSetupLicense(.init(
            path: .init(id: "nope"),
            query: .init(platform: .ios),
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText)
        ))
        guard case let .default(_, failure) = missing else { throw Failure.unexpected(missing) }
        #expect(try failure.body.json.error.code.rawValue == "target_not_found")
    }

    @Test("Detect reads the provider again now")
    func detectReadsAgain() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let headers = Operations.GetPlatformSetup.Input.Headers(xTrailProtocolVersion: DaemonWireProtocol.currentText)
        _ = try await fixture.handler.getPlatformSetup(.init(headers: headers))
        fixture.provider.set(PlatformSetupEntry(platform: .iOS, status: .ready))

        let output = try await fixture.handler.detectPlatformSetup(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText)
        ))
        guard case let .ok(ok) = output else { throw Failure.unexpected(output) }
        #expect(try ok.body.json.platforms[0].status.rawValue == "ready")
    }

    // MARK: Topic

    @Test("The topic is global state, sends the snapshot, then the change when a job starts")
    func topicSnapshotThenChange() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let registry = ObservationTopicRegistry.standard(application: fixture.application)
        let descriptor = try #require(registry.descriptor(named: "platformSetup"))
        #expect(descriptor.topicClass == .state)
        #expect(descriptor.scope == .global)

        let feed = try await descriptor.makeFeed(
            ObservationKey(topic: "platformSetup"),
            ObservationClientIdentity(kind: "test", instanceID: "platform-setup")
        )
        let (bodies, continuation) = AsyncStream<Data>.makeStream()
        let task = Task {
            try await feed.run { continuation.yield($0) }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        defer { task.cancel() }
        var iterator = bodies.makeAsyncIterator()

        let first = try Self.object(await iterator.next())
        let firstEntries = try #require(first["platforms"] as? [[String: Any]])
        #expect(firstEntries.first?["status"] as? String == "needs_action")
        #expect(firstEntries.first?["job"] == nil)

        try await fixture.application.platformSetup.start(platform: .iOS, confirm: true)

        // The job is announced by the service's own signal; no timer reads it.
        var sawJob = false
        for _ in 0..<20 where !sawJob {
            let body = try Self.object(await iterator.next())
            let entries = try #require(body["platforms"] as? [[String: Any]])
            sawJob = entries.first?["job"] != nil
        }
        #expect(sawJob)
        await fixture.application.platformSetup.cancelAllForShutdown()
    }

    private static func object(_ body: Data?) throws -> [String: Any] {
        let body = try #require(body)
        return try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    // MARK: Fixture

    private enum Failure: Error { case unexpected(Any) }

    private struct FixedCorrelation: DaemonCorrelationIDGenerating {
        func makeCorrelationID() -> String { "corr-platform-setup" }
    }

    /// A provider that detects what the test says and "downloads" until cancelled.
    private final class StubProvider: PlatformSetupProvider, @unchecked Sendable {
        let platform: DevicePlatform = .iOS
        private let entry: Mutex<PlatformSetupEntry>
        private let input = Mutex<PlatformSetupRunInput?>(nil)
        private let licenseTexts = Mutex<[String: String]>([:])

        init(entry: PlatformSetupEntry) { self.entry = Mutex(entry) }

        var lastInput: PlatformSetupRunInput? { input.withLock { $0 } }
        var licenses: [String: String] {
            get { licenseTexts.withLock { $0 } }
            set { licenseTexts.withLock { $0 = newValue } }
        }

        func licenseText(id: String) async throws -> String {
            guard let text = licenseTexts.withLock({ $0[id] }) else {
                throw TrailError(code: .targetNotFound, message: "No such license.")
            }
            return text
        }

        func set(_ entry: PlatformSetupEntry) { self.entry.withLock { $0 = entry } }
        func detect() async -> PlatformSetupEntry { entry.withLock { $0 } }
        func changes() -> AsyncStream<Void> { AsyncStream { $0.finish() } }

        func run(
            _ step: PlatformSetupStepKind,
            input: PlatformSetupRunInput,
            progress: @escaping @Sendable (PlatformSetupProgress) -> Void
        ) async throws {
            self.input.withLock { $0 = input }
            progress(PlatformSetupProgress(phase: .downloading, bytesDone: 10, bytesTotal: 100))
            while true { try await Task.sleep(for: .seconds(3600)) }
        }
    }

    /// Never reports a change: the watchdog's network leg stays quiet.
    private struct QuietNetwork: PlatformSetupNetworkMonitoring {
        func reachability() -> AsyncStream<Bool> { AsyncStream { _ in } }
    }

    private struct Fixture {
        static let freeBytes: Int64 = 100_000_000_000

        let root: URL
        let provider: StubProvider
        let application: DaemonApplication
        let handler: DaemonOpenAPIHandler

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("trail-platform-setup-\(UUID().uuidString)", isDirectory: true)
            provider = StubProvider(entry: PlatformSetupEntry(
                platform: .iOS,
                status: .needsAction,
                reason: .runtimeMissing,
                toolchain: PlatformToolchainFact(name: "Xcode", version: "27.2"),
                system: PlatformSystemFact(name: "iOS", version: "27.2", build: "24B114", installed: false),
                device: PlatformDeviceFact(name: "iPhone 18 Pro", exists: false),
                plan: [
                    PlatformSetupStep(kind: .download, downloadBytes: 9_000_000_000, peakDiskBytes: 11_900_000_000),
                    PlatformSetupStep(kind: .install),
                    PlatformSetupStep(kind: .createDevice),
                ]
            ))
            let service = PlatformSetupService(
                providers: [provider],
                store: PlatformSetupJobStore(dataDirectory: root),
                network: QuietNetwork(),
                diskSpace: { HostDiskSpace(freeBytes: Fixture.freeBytes, volume: "/") }
            )
            let runtime = try DaemonRuntimeService(
                daemonBootID: UUID().uuidString,
                adapters: [],
                clock: FakeRuntimeClock(now: 1_000),
                idGenerator: FakeIDGenerator()
            )
            application = DaemonApplication(
                runtimeService: runtime,
                productDataDirectory: root.appendingPathComponent("data", isDirectory: true),
                platformSetupService: service
            )
            handler = DaemonOpenAPIHandler(application: application, correlationGenerator: FixedCorrelation())
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }
}
