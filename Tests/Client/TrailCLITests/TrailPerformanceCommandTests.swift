import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("Trail CLI performance")
struct TrailPerformanceCommandTests {
    @Test("sample forwards PID, app and shared device selection")
    func forwardsTarget() async throws {
        let backend = PerformanceCLIBackend()
        try await TrailCommand.execute(
            arguments: [
                "performance", "sample", "--device", "ios:explicit",
                "--app", "com.example.App", "--pid", "808",
            ],
            environment: backend.environment()
        )

        #expect(backend.request == PerformanceCLIRequest(
            deviceID: "ios:explicit",
            applicationID: "com.example.App",
            processID: 808
        ))
        #expect(backend.output.contains("CPU: 8.5%"))
        #expect(backend.output.contains("Resident memory: 16.0 MiB"))
    }

    @Test("sample JSON preserves absent metrics instead of encoding zero")
    func jsonMissingMetrics() async throws {
        let backend = PerformanceCLIBackend(missing: true)
        try await TrailCommand.execute(
            arguments: ["performance", "sample", "--json"],
            environment: backend.environment(variables: ["TRAIL_DEVICE": "ios:one"])
        )

        let data = try #require(backend.output.data(using: .utf8))
        let envelope = try #require(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        let payload = try #require(envelope["data"] as? [String: Any])
        let metrics = try #require(payload["metrics"] as? [String: Any])
        #expect(metrics["cpuPercent"] == nil)
        #expect(metrics["residentMemoryBytes"] == nil)
        #expect(payload["selectedProcessId"] == nil)
        #expect(payload["targetSource"] as? String == "unresolved")
    }

    @Test("invalid PID fails before device discovery")
    func invalidPID() async {
        let backend = PerformanceCLIBackend()
        do {
            try await TrailCommand.execute(
                arguments: ["performance", "sample", "--pid", "0", "--json"],
                environment: backend.environment()
            )
            Issue.record("Expected invalid PID")
        } catch {
            #expect(backend.request == nil)
            #expect(backend.output.contains("invalid_argument"))
        }
    }
}

private struct PerformanceCLIRequest: Equatable, Sendable {
    let deviceID: String
    let applicationID: String?
    let processID: Int?
}

private final class PerformanceCLIBackend: Sendable {
    private struct State: Sendable {
        var request: PerformanceCLIRequest?
        var output = ""
    }
    private let state = Mutex(State())
    private let missing: Bool

    init(missing: Bool = false) { self.missing = missing }
    var request: PerformanceCLIRequest? { state.withLock { $0.request } }
    var output: String { state.withLock { $0.output } }

    func environment(variables: [String: String] = [:]) -> TrailCommandEnvironment {
        TrailCommandEnvironment(
            variables: variables,
            daemonStatus: { .stopped },
            ensureDaemon: { throw performanceCLIUnexpected() },
            shutdownDaemon: { throw performanceCLIUnexpected() },
            devices: { performanceCLIDevices() },
            sessions: { throw performanceCLIUnexpected() },
            probeSession: { _ in throw performanceCLIUnexpected() },
            samplePerformance: { deviceID, applicationID, processID in
                self.state.withLock {
                    $0.request = PerformanceCLIRequest(
                        deviceID: deviceID,
                        applicationID: applicationID,
                        processID: processID
                    )
                }
                return PerformanceSample(
                    deviceID: deviceID,
                    sessionID: "performance-session",
                    generation: 1,
                    capturedAt: Date(timeIntervalSince1970: 1_700_000_000),
                    applicationID: self.missing ? nil : applicationID,
                    selectedProcessID: self.missing ? nil : processID,
                    targetSource: self.missing ? .unresolved : .explicitProcess,
                    metrics: PerformanceMetrics(
                        cpuPercent: self.missing ? nil : 8.5,
                        residentMemoryBytes: self.missing ? nil : 16 * 1_048_576
                    ),
                    note: self.missing ? "No process." : nil,
                    metadata: ResponseMetadata(
                        protocolVersion: .current,
                        correlationID: "performance-cli"
                    )
                )
            },
            openSessionHold: { _ in throw performanceCLIUnexpected() },
            waitForInterrupt: {},
            writeStandardOutput: { value in self.state.withLock { $0.output += value } },
            writeStandardError: { _ in }
        )
    }
}

private func performanceCLIDevices() -> DeviceList {
    DeviceList(
        devices: ["ios:explicit", "ios:one"].map { identifier in
            DeviceDescriptor(
                deviceID: identifier,
                reference: identifier,
                platform: .ios,
                environment: .simulator,
                name: identifier,
                runtime: "iOS",
                observedState: .started,
                bootIdentity: "boot-\(identifier)",
                sessionReadiness: .ready,
                diagnostic: nil,
                observedMonotonicNanoseconds: 1
            )
        },
        diagnostics: [],
        metadata: ResponseMetadata(protocolVersion: .current, correlationID: "devices")
    )
}

private func performanceCLIUnexpected() -> TrailClientError {
    TrailClientError(code: .internal, message: "Unexpected performance CLI operation.")
}
