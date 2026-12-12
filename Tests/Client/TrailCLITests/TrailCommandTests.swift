import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("Trail CLI")
struct TrailCommandTests {
    @Test("daemon status and stop never ensure or spawn the daemon")
    func daemonInspectionDoesNotEnsure() async throws {
        let statusOutput = CapturedCommandOutput()
        let statusBackend = FakeCommandBackend(status: .stopped)
        try await TrailCommand.execute(
            arguments: ["daemon", "status"],
            environment: await statusBackend.environment(output: statusOutput)
        )
        #expect(await statusBackend.recordedCalls() == ["daemonStatus"])
        #expect(statusOutput.standardOutput == "Trail daemon is stopped.\n")

        let stopOutput = CapturedCommandOutput()
        let stopBackend = FakeCommandBackend(status: .stopped, shutdownResult: nil)
        try await TrailCommand.execute(
            arguments: ["daemon", "stop"],
            environment: await stopBackend.environment(output: stopOutput)
        )
        #expect(await stopBackend.recordedCalls() == ["shutdownDaemon"])
        #expect(stopOutput.standardOutput == "Trail daemon is already stopped.\n")
    }

    @Test("daemon stop --shutdown-devices shuts the devices down with the daemon")
    func daemonStopShutsDownDevices() async throws {
        let output = CapturedCommandOutput()
        let backend = FakeCommandBackend()
        try await TrailCommand.execute(
            arguments: ["daemon", "stop", "--shutdown-devices"],
            environment: await backend.environment(output: output)
        )
        #expect(await backend.recordedCalls() == ["shutdownDaemonAndDevices"])
        #expect(output.standardOutput == "Trail daemon shutdown was accepted.\n")
    }

    @Test("daemon status and stop emit one JSON envelope with --json")
    func daemonJSON() async throws {
        let statusOutput = CapturedCommandOutput()
        try await TrailCommand.execute(
            arguments: ["daemon", "status", "--json"],
            environment: await FakeCommandBackend(status: .stopped).environment(output: statusOutput)
        )
        let status = try decodeObject(statusOutput.standardOutput)
        #expect(status["command"] as? String == "daemon.status")
        #expect((status["data"] as? [String: Any])?["state"] as? String == "stopped")

        let stopOutput = CapturedCommandOutput()
        try await TrailCommand.execute(
            arguments: ["daemon", "stop", "--json"],
            environment: await FakeCommandBackend(status: .stopped, shutdownResult: nil)
                .environment(output: stopOutput)
        )
        let stop = try decodeObject(stopOutput.standardOutput)
        #expect((stop["data"] as? [String: Any])?["state"] as? String == "already_stopped")
    }

    @Test("daemon start delegates to ensureDaemon")
    func daemonStartEnsures() async throws {
        let output = CapturedCommandOutput()
        let backend = FakeCommandBackend()

        try await TrailCommand.execute(
            arguments: ["daemon", "start"],
            environment: await backend.environment(output: output)
        )

        #expect(await backend.recordedCalls() == ["ensureDaemon"])
        #expect(output.standardOutput.contains("Trail daemon is running."))
        #expect(output.standardError.isEmpty)
    }

    @Test("finite JSON uses one stable stdout envelope and diagnostics use stderr")
    func finiteJSONAndDiagnostics() async throws {
        let output = CapturedCommandOutput()
        let backend = FakeCommandBackend(
            deviceList: makeDeviceList(
                devices: [makeDevice(id: "ios:one", state: .started)],
                diagnostics: [
                    SafeDiagnostic(
                        code: "adapter_degraded",
                        message: "One adapter is degraded.",
                        fields: [.init(key: "adapterId", value: "android")]
                    )
                ]
            )
        )

        try await TrailCommand.execute(
            arguments: ["devices", "--json"],
            environment: await backend.environment(output: output)
        )

        #expect(await backend.recordedCalls() == ["devices"])
        let lines = output.standardOutput.split(separator: "\n")
        #expect(lines.count == 1)
        let envelope = try decodeObject(String(lines[0]))
        #expect(envelope["schemaVersion"] as? Int == 1)
        #expect(envelope["command"] as? String == "devices")
        #expect(envelope["status"] as? String == "success")
        #expect(envelope["data"] is [String: Any])
        #expect(output.standardError.contains("diagnostic [adapter_degraded]"))
    }

    @Test("devices list --json data is the DeviceListBrief; --detail is not an option any more")
    func devicesListBriefJSON() async throws {
        let list = makeDeviceList(devices: [makeDevice(id: "ios:one", state: .started)])

        let brief = CapturedCommandOutput()
        try await TrailCommand.execute(
            arguments: ["devices", "list", "--json"],
            environment: await FakeCommandBackend(deviceList: list).environment(output: brief)
        )
        let briefData = try #require(try decodeObject(brief.standardOutput)["data"] as? [String: Any])
        #expect(Set(briefData.keys) == ["devices"])
        let device = try #require((briefData["devices"] as? [[String: Any]])?.first)
        #expect(device["ref"] as? String == "ios:one")
        #expect(device["state"] as? String == "on")
        #expect(device["use"] as? String == "free")
        #expect(device["deviceID"] == nil && device["bootIdentity"] == nil && device["runtime"] == nil)

        await #expect(throws: (any Error).self) {
            try await TrailCommand.execute(
                arguments: ["devices", "--json", "--detail", "full"],
                environment: await FakeCommandBackend(deviceList: list).environment(output: CapturedCommandOutput())
            )
        }
    }

    @Test("devices list text is a compact table")
    func devicesListText() async throws {
        let brief = DeviceListBrief(
            devices: [
                DeviceBrief(
                    ref: "iPhone-1", name: "iPhone 17", platform: .ios, environment: .physical,
                    state: .on, use: .thisTrail, lock: .locked, transport: .wifi, screenReader: .voiceOver
                ),
                DeviceBrief(
                    ref: "emu", name: "Pixel", platform: .android, environment: .simulator,
                    state: .off, use: .free
                ),
            ],
            notConfigured: [HostPlatformSetup(adapterID: "android", platform: .android, reason: .androidSDKNotFound)]
        )
        let text = deviceListBriefDescription(brief)
        let lines = text.split(separator: "\n").map(String.init)
        #expect(lines[0] == "iPhone-1\ton\tios/physical(wifi)\tthisTrail\tiPhone 17\tvoiceOver on\tlocked", "\(text)")
        #expect(lines[1] == "emu\toff\tandroid/simulator\tfree\tPixel", "\(text)")
        #expect(lines[2].hasPrefix("Android: not configured"), "\(text)")
        #expect(deviceListBriefDescription(DeviceListBrief(devices: [])) == "No devices discovered.")

        let list = makeDeviceList(devices: [makeDevice(id: "ios:one", state: .started)])
        let output = CapturedCommandOutput()
        try await TrailCommand.execute(
            arguments: ["devices", "list"],
            environment: await FakeCommandBackend(deviceList: list).environment(output: output)
        )
        #expect(output.standardOutput == "ios:one\ton\tios/simulator\tfree\tios:one\n", "\(output.standardOutput)")
    }

    @Test("explicit --device wins over TRAIL_DEVICE")
    func explicitDeviceWins() async throws {
        let output = CapturedCommandOutput()
        let backend = FakeCommandBackend(
            deviceList: makeDeviceList(devices: [
                makeDevice(id: "ios:explicit", state: .started),
                makeDevice(id: "ios:environment", state: .started),
            ])
        )

        try await TrailCommand.execute(
            arguments: ["session", "probe", "--device", "ios:explicit"],
            environment: await backend.environment(
                variables: ["TRAIL_DEVICE": "ios:environment"],
                output: output
            )
        )

        #expect(await backend.recordedCalls() == ["probeSession:ios:explicit"])
    }

    @Test("explicit selector is forwarded unchanged without a discovery preflight")
    func explicitSelectorIsForwarded() async throws {
        let output = CapturedCommandOutput()
        let backend = FakeCommandBackend(
            deviceList: makeDeviceList(
                devices: [makeDevice(id: "ios:environment", state: .started)]
            )
        )

        try await TrailCommand.execute(
            arguments: ["session", "probe", "--device", "ios:missing", "--json"],
            environment: await backend.environment(
                variables: ["TRAIL_DEVICE": "ios:environment"],
                output: output
            )
        )

        #expect(await backend.recordedCalls() == ["probeSession:ios:missing"])
    }

    @Test("TRAIL_DEVICE selector is forwarded unchanged without a discovery preflight")
    func environmentSelectorIsForwarded() async throws {
        let output = CapturedCommandOutput()
        let backend = FakeCommandBackend(
            deviceList: makeDeviceList(devices: [
                makeDevice(id: "ios:environment", state: .stopped),
                makeDevice(id: "ios:other", state: .started),
            ])
        )

        try await TrailCommand.execute(
            arguments: ["session", "probe", "--json"],
            environment: await backend.environment(
                variables: ["TRAIL_DEVICE": "ios:environment"],
                output: output
            )
        )

        #expect(await backend.recordedCalls() == ["probeSession:ios:environment"])
    }

    @Test("without explicit configuration the daemon resolves the sole started device")
    func soleStartedDeviceIsResolvedServerSide() async throws {
        let output = CapturedCommandOutput()
        let backend = FakeCommandBackend(
            deviceList: makeDeviceList(devices: [
                makeDevice(id: "ios:stopped", state: .stopped),
                makeDevice(id: "ios:started", state: .started),
            ])
        )

        try await TrailCommand.execute(
            arguments: ["session", "probe"],
            environment: await backend.environment(output: output)
        )

        #expect(await backend.recordedCalls() == ["probeSession:@started"])
    }

    @Test("session probe reports the lock and leaves unlocking to the owner")
    func probeReportsLockedDevice() async throws {
        let locked = SessionProbeResult(
            session: makeSession(deviceID: "ios:one"),
            released: true,
            roundTripMilliseconds: 2.5,
            deviceLock: .locked,
            metadata: testMetadata
        )
        let human = CapturedCommandOutput()
        try await TrailCommand.execute(
            arguments: ["session", "probe"],
            environment: await FakeCommandBackend(probeResult: locked).environment(output: human)
        )
        #expect(human.standardOutput.contains("Device lock: locked"))
        #expect(human.standardOutput.contains("let the owner unlock it privately"))
        #expect(human.standardOutput.contains("Never request, enter or store the PIN"))

        let json = CapturedCommandOutput()
        try await TrailCommand.execute(
            arguments: ["session", "probe", "--json"],
            environment: await FakeCommandBackend(probeResult: locked).environment(output: json)
        )
        let envelope = try decodeObject(json.standardOutput)
        #expect((envelope["data"] as? [String: Any])?["deviceLock"] as? String == "locked")
    }

    @Test("implicit selection is one request and leaves ambiguity to the daemon")
    func implicitSelectionUsesOneRequest() async throws {
        let output = CapturedCommandOutput()
        let backend = FakeCommandBackend(
            deviceList: makeDeviceList(devices: [
                makeDevice(id: "ios:one", state: .started),
                makeDevice(id: "ios:two", state: .started),
            ])
        )

        try await TrailCommand.execute(
            arguments: ["session", "probe", "--json"],
            environment: await backend.environment(output: output)
        )

        #expect(await backend.recordedCalls() == ["probeSession:@started"])
    }

    @Test("Ctrl-C path explicitly releases hold and JSON mode emits NDJSON events")
    func holdInterruptReleasesExplicitly() async throws {
        let output = CapturedCommandOutput()
        let lifecycle = FakeHoldLifecycle(session: makeSession(deviceID: "ios:one"))
        let backend = FakeCommandBackend(
            deviceList: makeDeviceList(
                devices: [makeDevice(id: "ios:one", state: .started)]
            ),
            hold: lifecycle.makeHold()
        )

        try await TrailCommand.execute(
            arguments: ["session", "hold", "--device", "ios:one", "--json"],
            environment: await backend.environment(
                output: output,
                waitForInterrupt: {}
            )
        )

        #expect(lifecycle.releaseCallCount == 1)
        #expect(await backend.recordedCalls() == ["openSessionHold:ios:one"])
        let lines = output.standardOutput.split(separator: "\n")
        #expect(lines.count == 2)
        let first = try decodeObject(String(lines[0]))
        let second = try decodeObject(String(lines[1]))
        #expect(first["type"] as? String == "session.acquired")
        #expect(second["type"] as? String == "session.released")
        #expect(first["command"] as? String == "session.hold")
        #expect(second["command"] as? String == "session.hold")
    }

    @Test("removed legacy-style commands are not parseable")
    func commandSurfaceIsStrict() async {
        for arguments in [
            ["use", "ios:one"],
            ["session", "release"],
            ["boot", "ios:one"],
            ["open", "app.example"],
            ["devices", "--device", "ios:one"],
        ] {
            do {
                _ = try await TrailCommand.asyncParseAsRoot(arguments)
                Issue.record("Unexpectedly parsed unsupported command: \(arguments.joined(separator: " "))")
            } catch {
                // Parse rejection is the expected result.
            }
        }
    }

    @Test("TrailCommandLine has no imports from Runtime, Daemon, or platform adapters")
    func architectureBoundary() throws {
        let nextDirectory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceDirectory = nextDirectory
            .appendingPathComponent("Sources/Client/TrailCommandLine", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(
            at: sourceDirectory,
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "swift" }

        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            #expect(!source.contains("import TrailRuntime"), "Forbidden import in \(file.lastPathComponent)")
            #expect(!source.contains("import TrailDaemon"), "Forbidden import in \(file.lastPathComponent)")
            #expect(!source.contains("import TrailIOSSimulator"), "Forbidden import in \(file.lastPathComponent)")
        }
    }
}

private actor FakeCommandBackend {
    private var calls: [String] = []
    private let status: DaemonStatus
    private let runningDaemon: RunningDaemon
    private let shutdownResult: DaemonShutdownResult?
    private let deviceList: DeviceList
    private let sessionList: SessionList
    private let probeResult: SessionProbeResult
    private let hold: TrailCommandSessionHold?

    init(
        status: DaemonStatus = .running(testRunningDaemon),
        runningDaemon: RunningDaemon = testRunningDaemon,
        shutdownResult: DaemonShutdownResult? = testShutdownResult,
        deviceList: DeviceList = makeDeviceList(
            devices: [makeDevice(id: "ios:one", state: .started)]
        ),
        sessionList: SessionList = SessionList(
            sessions: [makeSession(deviceID: "ios:one")],
            metadata: testMetadata
        ),
        probeResult: SessionProbeResult = testProbeResult,
        hold: TrailCommandSessionHold? = nil
    ) {
        self.status = status
        self.runningDaemon = runningDaemon
        self.shutdownResult = shutdownResult
        self.deviceList = deviceList
        self.sessionList = sessionList
        self.probeResult = probeResult
        self.hold = hold
    }

    func environment(
        variables: [String: String] = [:],
        output: CapturedCommandOutput,
        waitForInterrupt: @escaping @Sendable () async -> Void = {}
    ) -> TrailCommandEnvironment {
        TrailCommandEnvironment(
            variables: variables,
            daemonStatus: { await self.readStatus() },
            ensureDaemon: { try await self.ensure() },
            shutdownDaemon: { try await self.shutdown() },
            shutdownDaemonAndDevices: { try await self.shutdownWithDevices() },
            devices: { try await self.readDevices() },
            sessions: { try await self.readSessions() },
            probeSession: { try await self.probe(deviceID: $0) },
            openSessionHold: { try await self.openHold(deviceID: $0) },
            waitForInterrupt: waitForInterrupt,
            writeStandardOutput: { output.appendStandardOutput($0) },
            writeStandardError: { output.appendStandardError($0) }
        )
    }

    func recordedCalls() -> [String] { calls }

    private func readStatus() -> DaemonStatus {
        calls.append("daemonStatus")
        return status
    }

    private func ensure() throws -> RunningDaemon {
        calls.append("ensureDaemon")
        return runningDaemon
    }

    private func shutdown() throws -> DaemonShutdownResult? {
        calls.append("shutdownDaemon")
        return shutdownResult
    }

    private func shutdownWithDevices() throws -> DaemonShutdownResult? {
        calls.append("shutdownDaemonAndDevices")
        return shutdownResult
    }

    private func readDevices() throws -> DeviceList {
        calls.append("devices")
        return deviceList
    }

    private func readSessions() throws -> SessionList {
        calls.append("sessions")
        return sessionList
    }

    private func probe(deviceID: String) throws -> SessionProbeResult {
        calls.append("probeSession:\(deviceID)")
        return probeResult
    }

    private func openHold(deviceID: String) throws -> TrailCommandSessionHold {
        calls.append("openSessionHold:\(deviceID)")
        guard let hold else {
            throw TrailClientError(code: .internal, message: "No fake Session hold was configured.")
        }
        return hold
    }
}

private final class CapturedCommandOutput: Sendable {
    private struct State: Sendable {
        var standardOutput = ""
        var standardError = ""
    }

    private let state = Mutex(State())

    var standardOutput: String { state.withLock { $0.standardOutput } }
    var standardError: String { state.withLock { $0.standardError } }

    func appendStandardOutput(_ value: String) {
        state.withLock { $0.standardOutput += value }
    }

    func appendStandardError(_ value: String) {
        state.withLock { $0.standardError += value }
    }
}

private final class FakeHoldLifecycle: Sendable {
    private struct State: Sendable {
        var releaseCallCount = 0
        var released = false
    }

    private let session: SessionSnapshot
    private let events: AsyncThrowingStream<SessionHoldEvent, any Error>
    private let continuation: AsyncThrowingStream<SessionHoldEvent, any Error>.Continuation
    private let state = Mutex(State())

    init(session: SessionSnapshot) {
        self.session = session
        let pair = AsyncThrowingStream<SessionHoldEvent, any Error>.makeStream(
            bufferingPolicy: .unbounded
        )
        events = pair.stream
        continuation = pair.continuation
        continuation.yield(
            .acquired(sequence: 1, correlationID: "correlation-hold", session: session)
        )
    }

    var releaseCallCount: Int { state.withLock { $0.releaseCallCount } }

    func makeHold() -> TrailCommandSessionHold {
        TrailCommandSessionHold(
            acquiredSession: session,
            events: events,
            release: { self.release() }
        )
    }

    private func release() {
        let shouldRelease = state.withLock { state in
            state.releaseCallCount += 1
            guard !state.released else { return false }
            state.released = true
            return true
        }
        guard shouldRelease else { return }
        continuation.yield(
            .released(
                sequence: 2,
                correlationID: "correlation-hold",
                deviceID: session.deviceID,
                sessionID: session.sessionID,
                reason: .clientRequest
            )
        )
        continuation.finish()
    }
}

private func decodeObject(_ json: String) throws -> [String: Any] {
    let data = try #require(json.data(using: .utf8))
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private let testMetadata = ResponseMetadata(
    protocolVersion: .current,
    correlationID: "correlation-test"
)

private let testRunningDaemon = RunningDaemon(
    daemonBootID: "daemon-test",
    processID: 4_213,
    baseURL: URL(string: "http://127.0.0.1:43179")!,
    protocolVersion: .current
)

private let testShutdownResult = DaemonShutdownResult(
    accepted: true,
    daemonBootID: "daemon-test",
    metadata: testMetadata
)

private let testProbeResult = SessionProbeResult(
    session: makeSession(deviceID: "ios:one"),
    released: true,
    roundTripMilliseconds: 2.5,
    metadata: testMetadata
)

private func makeDevice(
    id: String,
    state: DeviceObservedState
) -> DeviceDescriptor {
    DeviceDescriptor(
        deviceID: id,
        reference: String(id.prefix(7)),
        platform: .ios,
        environment: .simulator,
        name: id,
        runtime: "iOS 27.2",
        observedState: state,
        bootIdentity: state == .started ? "boot-\(id)" : nil,
        sessionReadiness: .notProbed,
        diagnostic: nil,
        observedMonotonicNanoseconds: 100
    )
}

private func makeDeviceList(
    devices: [DeviceDescriptor],
    diagnostics: [SafeDiagnostic] = []
) -> DeviceList {
    DeviceList(devices: devices, diagnostics: diagnostics, metadata: testMetadata)
}

private func makeSession(deviceID: String) -> SessionSnapshot {
    SessionSnapshot(
        deviceID: deviceID,
        sessionID: "session-test",
        daemonBootID: "daemon-test",
        generation: 1,
        bootIdentity: "boot-\(deviceID)",
        state: .ready,
        readiness: .ready,
        owners: [],
        claims: [],
        refcount: 1,
        health: .healthy,
        createdMonotonicNanoseconds: 100,
        idleSinceMonotonicNanoseconds: nil,
        lastFailure: nil,
        staleReleaseCount: 0
    )
}
