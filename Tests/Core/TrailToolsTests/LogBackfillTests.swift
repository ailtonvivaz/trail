import Testing
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailTools

@Suite("Trail Tools log backfill")
struct LogBackfillTests {
    private static let androidApplicationID = "com.example_app.release"

    @Test("A request has bounded defaults and scope-specific application identity")
    func requestDefaultsAndScope() throws {
        let device = try LogBackfillRequest(scope: .device)
        #expect(device.applicationID == nil)
        #expect(device.limit == LogBackfillLimits.defaultLimit)
        #expect(device.lookbackSeconds == LogBackfillLimits.defaultLookbackSeconds)

        let application = try LogBackfillRequest(
            scope: .application,
            applicationID: "com.example.SampleApp",
            limit: LogBackfillLimits.maximumLimit,
            lookbackSeconds: LogBackfillLimits.maximumLookbackSeconds,
        )
        #expect(application.applicationID == "com.example.SampleApp")

        #expect(throws: TrailError.self) {
            try LogBackfillRequest(scope: .device, applicationID: "com.example.app")
        }
        #expect(throws: TrailError.self) {
            try LogBackfillRequest(scope: .application)
        }
        #expect(throws: TrailError.self) {
            try LogBackfillRequest(scope: .application, applicationID: "com..example")
        }
        #expect(throws: TrailError.self) {
            try LogBackfillRequest(scope: .application, applicationID: " com.example.app")
        }
    }

    @Test("Logs, follow, and performance accept Android application IDs with interior underscores")
    func androidApplicationIDValidationIsShared() throws {
        let backfill = try LogBackfillRequest(
            scope: .application,
            applicationID: Self.androidApplicationID,
        )
        let follow = try LogFollowRequest(
            scope: .application,
            applicationID: Self.androidApplicationID,
        )
        let performance = try PerformanceSampleRequest(
            applicationID: Self.androidApplicationID,
        )

        #expect(backfill.applicationID == Self.androidApplicationID)
        #expect(follow.applicationID == Self.androidApplicationID)
        #expect(performance.applicationID == Self.androidApplicationID)

        let trailingUnderscore = "com.example_.release_"
        #expect(
            try LogBackfillRequest(
                scope: .application,
                applicationID: trailingUnderscore,
            ).applicationID == trailingUnderscore,
        )
    }

    @Test(
        "Logs, follow, and performance reject injection payloads and invalid labels",
        arguments: UnsafeApplicationID.allCases,
    )
    private func unsafeApplicationIDValidationIsShared(_ unsafe: UnsafeApplicationID) {
        #expect(throws: TrailError.self) {
            try LogBackfillRequest(scope: .application, applicationID: unsafe.value)
        }
        #expect(throws: TrailError.self) {
            try LogFollowRequest(scope: .application, applicationID: unsafe.value)
        }
        #expect(throws: TrailError.self) {
            try PerformanceSampleRequest(applicationID: unsafe.value)
        }
    }

    @Test("Application IDs retain the 255-byte bound")
    func applicationIDBounds() throws {
        let maximum = String(repeating: "a", count: LogBackfillLimits.maximumApplicationIDBytes)
        let oversized = maximum + "a"

        #expect(
            try LogBackfillRequest(scope: .application, applicationID: maximum).applicationID
                == maximum,
        )
        #expect(throws: TrailError.self) {
            try LogBackfillRequest(scope: .application, applicationID: oversized)
        }
        #expect(throws: TrailError.self) {
            try LogFollowRequest(scope: .application, applicationID: oversized)
        }
        #expect(throws: TrailError.self) {
            try PerformanceSampleRequest(applicationID: oversized)
        }
    }

    @Test("A request rejects values outside the finite bounds")
    func requestBounds() {
        #expect(throws: TrailError.self) {
            try LogBackfillRequest(scope: .device, limit: 0)
        }
        #expect(throws: TrailError.self) {
            try LogBackfillRequest(
                scope: .device,
                limit: LogBackfillLimits.maximumLimit + 1,
            )
        }
        #expect(throws: TrailError.self) {
            try LogBackfillRequest(scope: .device, lookbackSeconds: 0)
        }
        #expect(throws: TrailError.self) {
            try LogBackfillRequest(
                scope: .device,
                lookbackSeconds: LogBackfillLimits.maximumLookbackSeconds + 1,
            )
        }
    }

    @Test("Typed dispatch preserves provider entry order and binds the live Session identity")
    func typedDispatchAndSessionIdentity() async throws {
        let fixture = try Self.makeFixture(nativeID: "typed-dispatch")
        let probe = LogProviderProbe()
        let first = makeEntry(raw: "first", message: "first message")
        let second = makeEntry(raw: "second", message: "second message")
        let provider = FakeLogsToolProvider(
            providerID: "ios-logs",
            namespace: .iOSSimulator,
        ) { request, context in
            await probe.record(request: request, context: context)
            return LogBackfillProviderPayload(
                entries: [second, first],
                diagnostics: [SafeDiagnostic(code: "source", message: "fixture")],
            )
        }
        let toolbox = try TrailToolbox(providers: [provider])
        let request = try LogBackfillRequest(scope: .device, limit: 2)

        let result = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: Self.owner("typed-dispatch"),
        ) { access in
            try await toolbox.readLogBackfill(request, using: access)
        }

        let observation = try #require(await probe.observation())
        #expect(observation.request == request)
        #expect(observation.context.deviceID == result.deviceID)
        #expect(observation.context.sessionID == result.sessionID)
        #expect(observation.context.generation == result.generation)
        #expect(result.request == request)
        #expect(result.entries.map(\.raw) == ["second", "first"])
        #expect(result.diagnostics == [SafeDiagnostic(code: "source", message: "fixture")])
        #expect(result.truncated == false)
        #expect(result.droppedLineCount == 0)

        let snapshot = try #require(await (fixture.runtime.sessionSnapshots()).first)
        #expect(snapshot.refcount == 0)
        _ = await fixture.runtime.shutdown()
    }

    @Test("Missing namespace and missing typed provider both remain capability errors")
    func missingProvider() async throws {
        let fixture = try Self.makeFixture(nativeID: "missing-provider")
        let request = try LogBackfillRequest(scope: .device)
        let noProviders = try TrailToolbox(providers: [])
        let namespaceError = await Self.captureTrailError {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: Self.owner("no-provider"),
            ) { access in
                try await noProviders.readLogBackfill(request, using: access)
            }
        }
        #expect(namespaceError.code == .capabilityUnavailable)
        #expect(
            namespaceError.details == [
                .init(key: "namespace", value: DeviceNamespace.iOSSimulator.rawValue),
            ],
        )

        let discoveryOnly = FakeToolProvider(
            providerID: "discovery-only",
            namespace: .iOSSimulator,
        )
        let wrongType = try TrailToolbox(providers: [discoveryOnly])
        let typeError = await Self.captureTrailError {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: Self.owner("wrong-provider-type"),
            ) { access in
                try await wrongType.readLogBackfill(request, using: access)
            }
        }
        #expect(typeError.code == .capabilityUnavailable)
        #expect(typeError.details.contains(.init(key: "providerId", value: "discovery-only")))
        #expect(typeError.details.contains(.init(key: "capability", value: "logs")))
        #expect(typeError.details.contains(.init(key: "operation", value: "backfill")))

        let snapshot = try #require(await (fixture.runtime.sessionSnapshots()).first)
        #expect(snapshot.refcount == 0)
        _ = await fixture.runtime.shutdown()
    }

    @Test("Provider payload validation rejects excessive entries, invalid truncation, and bounds")
    func providerPayloadValidation() async throws {
        let fixture = try Self.makeFixture(nativeID: "payload-validation")
        let request = try LogBackfillRequest(scope: .device, limit: 1)

        let excessive = FakeLogsToolProvider(
            providerID: "excessive",
            namespace: .iOSSimulator,
        ) { _, _ in
            LogBackfillProviderPayload(entries: [makeEntry(raw: "one"), makeEntry(raw: "two")])
        }
        let excessiveError = try await Self.readError(
            toolbox: TrailToolbox(providers: [excessive]),
            fixture: fixture,
            request: request,
            correlationID: "excessive",
        )
        #expect(excessiveError.code == .invalidArgument)
        #expect(excessiveError.details.contains(.init(key: "field", value: "entries")))

        let inconsistent = FakeLogsToolProvider(
            providerID: "inconsistent",
            namespace: .iOSSimulator,
        ) { _, _ in
            LogBackfillProviderPayload(entries: [], truncated: true, droppedLineCount: 0)
        }
        let inconsistentError = try await Self.readError(
            toolbox: TrailToolbox(providers: [inconsistent]),
            fixture: fixture,
            request: request,
            correlationID: "inconsistent",
        )
        #expect(inconsistentError.code == .invalidArgument)
        #expect(inconsistentError.details.contains(.init(key: "field", value: "truncated")))

        let oversized = FakeLogsToolProvider(
            providerID: "oversized",
            namespace: .iOSSimulator,
        ) { _, _ in
            LogBackfillProviderPayload(
                entries: [
                    makeEntry(
                        raw: String(repeating: "r", count: LogBackfillLimits.maximumRawLineBytes + 1),
                    ),
                ],
            )
        }
        let oversizedError = try await Self.readError(
            toolbox: TrailToolbox(providers: [oversized]),
            fixture: fixture,
            request: request,
            correlationID: "oversized",
        )
        #expect(oversizedError.code == .invalidArgument)
        #expect(oversizedError.details.contains(.init(key: "field", value: "raw")))

        let oversizedMessage = FakeLogsToolProvider(
            providerID: "oversized-message",
            namespace: .iOSSimulator,
        ) { _, _ in
            LogBackfillProviderPayload(
                entries: [
                    makeEntry(
                        raw: "message-bound",
                        message: String(
                            repeating: "m",
                            count: LogBackfillLimits.maximumMessageBytes + 1,
                        ),
                    ),
                ],
            )
        }
        let oversizedMessageError = try await Self.readError(
            toolbox: TrailToolbox(providers: [oversizedMessage]),
            fixture: fixture,
            request: request,
            correlationID: "oversized-message",
        )
        #expect(oversizedMessageError.code == .invalidArgument)
        #expect(oversizedMessageError.details.contains(.init(key: "field", value: "message")))

        let missingTruncation = FakeLogsToolProvider(
            providerID: "missing-truncation",
            namespace: .iOSSimulator,
        ) { _, _ in
            LogBackfillProviderPayload(entries: [], truncated: false, droppedLineCount: 1)
        }
        let missingTruncationError = try await Self.readError(
            toolbox: TrailToolbox(providers: [missingTruncation]),
            fixture: fixture,
            request: request,
            correlationID: "missing-truncation",
        )
        #expect(missingTruncationError.code == .invalidArgument)
        #expect(
            missingTruncationError.details.contains(.init(key: "field", value: "truncated")),
        )

        let aggregateEntry = makeEntry(
            raw: String(repeating: "r", count: LogBackfillLimits.maximumRawLineBytes),
        )
        let aggregateOverflow = FakeLogsToolProvider(
            providerID: "aggregate-overflow",
            namespace: .iOSSimulator,
        ) { _, _ in
            LogBackfillProviderPayload(
                entries: Array(repeating: aggregateEntry, count: 65),
            )
        }
        let aggregateOverflowError = try await Self.readError(
            toolbox: TrailToolbox(providers: [aggregateOverflow]),
            fixture: fixture,
            request: LogBackfillRequest(scope: .device, limit: 65),
            correlationID: "aggregate-overflow",
        )
        #expect(aggregateOverflowError.code == .invalidArgument)
        #expect(
            aggregateOverflowError.details.contains(
                .init(key: "field", value: "aggregateRawBytes"),
            ),
        )

        let truncated = FakeLogsToolProvider(
            providerID: "truncated",
            namespace: .iOSSimulator,
        ) { _, _ in
            LogBackfillProviderPayload(
                entries: [makeEntry(raw: "tail")],
                truncated: true,
                droppedLineCount: 3,
            )
        }
        let truncatedResult = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: Self.owner("truncated"),
        ) { access in
            try await TrailToolbox(providers: [truncated]).readLogBackfill(request, using: access)
        }
        #expect(truncatedResult.truncated)
        #expect(truncatedResult.droppedLineCount == 3)

        let snapshot = try #require(await (fixture.runtime.sessionSnapshots()).first)
        #expect(snapshot.refcount == 0)
        _ = await fixture.runtime.shutdown()
    }

    @Test("Cancellation reaches a typed Logs provider and leaves no retained Session owner")
    func cancellation() async throws {
        let fixture = try Self.makeFixture(nativeID: "cancellation")
        let provider = FakeLogsToolProvider(
            providerID: "blocking",
            namespace: .iOSSimulator,
        ) { _, _ in
            try await Task.sleep(for: .seconds(60))
            return LogBackfillProviderPayload(entries: [])
        }
        let toolbox = try TrailToolbox(providers: [provider])
        let request = try LogBackfillRequest(scope: .device)
        try await closingOnExit({ _ = await fixture.runtime.shutdown() }) {
            try await fixture.runtime.withSessionHandle(
                deviceID: fixture.device.deviceID,
                owner: Self.owner("cancellation"),
            ) { handle in
                let task = Task {
                    try await toolbox.readLogBackfill(request, using: handle.access)
                }
                await Task.yield()
                task.cancel()

                do {
                    _ = try await task.value
                    Issue.record("Cancelled log backfill must not publish a result")
                } catch {
                    #expect(error is CancellationError)
                }
            }
            let snapshot = try #require(await (fixture.runtime.sessionSnapshots()).first)
            #expect(snapshot.refcount == 0)
            #expect(snapshot.owners.isEmpty)
        }
    }

    private static func readError(
        toolbox: TrailToolbox,
        fixture: Fixture,
        request: LogBackfillRequest,
        correlationID: String,
    ) async -> TrailError {
        await captureTrailError {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: owner(correlationID),
            ) { access in
                try await toolbox.readLogBackfill(request, using: access)
            }
        }
    }

    private static func makeFixture(nativeID: String) throws -> Fixture {
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: nativeID)
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .simulator,
            name: "iPhone \(nativeID)",
            runtime: "iOS",
            observedState: .started,
            bootIdentity: "boot-\(nativeID)",
            observedMonotonicNanoseconds: 1,
        )
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-\(nativeID)",
            adapters: [FakeSessionAdapter(devices: [device])],
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator(),
        )
        return Fixture(device: device, runtime: runtime)
    }

    private static func owner(_ suffix: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "log-backfill-tests",
            operation: "logs.backfill",
            correlationID: suffix,
        )
    }

    private static func captureTrailError(
        _ operation: @Sendable () async throws -> some Sendable,
    ) async -> TrailError {
        do {
            _ = try await operation()
            return TrailError(code: .internal, message: "Expected the operation to fail.")
        } catch let error as TrailError {
            return error
        } catch {
            return TrailError(
                code: .internal,
                message: "Expected TrailError, received \(error).",
            )
        }
    }

    private struct Fixture: Sendable {
        let device: DeviceDescriptor
        let runtime: RuntimeCoordinator
    }
}

private enum UnsafeApplicationID: CaseIterable, Sendable {
    case semicolon
    case commandSubstitution
    case whitespace
    case emptyLabel
    case leadingUnderscore
    case trailingHyphen

    var value: String {
        switch self {
        case .semicolon:
            "com.example;id"
        case .commandSubstitution:
            "com.example$(id)"
        case .whitespace:
            "com.example app"
        case .emptyLabel:
            "com..example"
        case .leadingUnderscore:
            "com._example"
        case .trailingHyphen:
            "com.example-"
        }
    }
}

private actor LogProviderProbe {
    private var latest: (request: LogBackfillRequest, context: ToolSessionContext)?

    func record(request: LogBackfillRequest, context: ToolSessionContext) {
        latest = (request, context)
    }

    func observation() -> (request: LogBackfillRequest, context: ToolSessionContext)? {
        latest
    }
}

private struct FakeLogsToolProvider: LogsToolProvider {
    let providerID: String
    let namespace: DeviceNamespace
    let operation: @Sendable (LogBackfillRequest, ToolSessionContext) async throws
        -> LogBackfillProviderPayload

    init(
        providerID: String,
        namespace: DeviceNamespace,
        operation: @escaping @Sendable (LogBackfillRequest, ToolSessionContext) async throws
            -> LogBackfillProviderPayload,
    ) {
        self.providerID = providerID
        self.namespace = namespace
        self.operation = operation
    }

    func capabilities(
        for _: ToolSessionContext,
    ) async throws -> [ToolCapabilityAvailability] {
        [
            ToolCapabilityAvailability(
                id: .logs,
                status: .ready,
                operations: [ToolOperationAvailability(id: "backfill", status: .ready)],
            ),
        ]
    }

    func readLogBackfill(
        _ request: LogBackfillRequest,
        for context: ToolSessionContext,
    ) async throws -> LogBackfillProviderPayload {
        try await operation(request, context)
    }
}

private struct FakeToolProvider: ToolProvider {
    let providerID: String
    let namespace: DeviceNamespace

    func capabilities(
        for _: ToolSessionContext,
    ) async throws -> [ToolCapabilityAvailability] {
        []
    }
}

private func makeEntry(
    raw: String,
    severity: LogSeverity = .info,
    message: String = "message",
) -> LogEntry {
    LogEntry(
        raw: raw,
        severity: severity,
        sourceTimestamp: "2026-08-02T00:00:00Z",
        sourceLevel: "info",
        message: message,
        tag: "Trail",
        process: "Trail Runner",
        subsystem: "app.vivaz.trail",
        category: "test",
        processID: 123,
        threadID: 456,
    )
}
