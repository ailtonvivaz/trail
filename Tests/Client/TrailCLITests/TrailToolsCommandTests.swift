import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("Trail CLI Tools")
struct TrailToolsCommandTests {
    @Test("tools uses shared device precedence and emits a stable JSON report")
    func toolsJSON() async throws {
        let capture = ToolsOutputCapture()
        let calls = ToolsCallRecorder()
        let environment = makeToolsEnvironment(
            variables: ["TRAIL_DEVICE": "ios-simulator:environment"],
            calls: calls,
            capture: capture
        )

        try await TrailCommand.execute(
            arguments: ["tools", "--device", "ios-simulator:explicit", "--json"],
            environment: environment
        )

        #expect(calls.values == [
            "tools:ios-simulator:explicit",
        ])
        let data = Data(capture.standardOutput.utf8)
        let envelope = try #require(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        #expect(envelope["command"] as? String == "tools")
        #expect(envelope["status"] as? String == "success")
        let report = try #require(envelope["data"] as? [String: Any])
        #expect(report["providerId"] as? String == "ios-simulator-tools")
        #expect(capture.standardError.contains("diagnostic [not_implemented]"))
        #expect(!capture.standardError.contains("operation_not_implemented"))
        let capabilities = try #require(report["capabilities"] as? [[String: Any]])
        let logs = try #require(capabilities.first { $0["capabilityId"] as? String == "logs" })
        let operations = try #require(logs["operations"] as? [[String: Any]])
        #expect(operations.contains { $0["operationId"] as? String == "follow" })
        #expect(operations.contains { $0["diagnostic"] != nil })
    }

    @Test("tools human output is deterministic")
    func toolsHuman() async throws {
        let capture = ToolsOutputCapture()
        let calls = ToolsCallRecorder()

        try await TrailCommand.execute(
            arguments: ["tools"],
            environment: makeToolsEnvironment(
                variables: ["TRAIL_DEVICE": "ios-simulator:explicit"],
                calls: calls,
                capture: capture
            )
        )

        #expect(capture.standardOutput == "logs\tunavailable\tbackfill=unavailable,follow=unavailable\n"
            + "performance\tunavailable\tsample=unavailable\n")
    }
}

private func makeToolsEnvironment(
    variables: [String: String] = [:],
    calls: ToolsCallRecorder,
    capture: ToolsOutputCapture
) -> TrailCommandEnvironment {
    let devices = DeviceList(
        devices: [
            toolsDevice("ios-simulator:explicit"),
            toolsDevice("ios-simulator:environment"),
        ],
        diagnostics: [],
        metadata: toolsMetadata
    )
    return TrailCommandEnvironment(
        variables: variables,
        daemonStatus: { .stopped },
        ensureDaemon: { throw toolsTestError },
        shutdownDaemon: { throw toolsTestError },
        devices: {
            calls.append("devices")
            return devices
        },
        sessions: { throw toolsTestError },
        probeSession: { _ in throw toolsTestError },
        toolCapabilities: { deviceID in
            calls.append("tools:\(deviceID)")
            return ToolCapabilityReport(
                providerID: "ios-simulator-tools",
                deviceID: deviceID,
                sessionID: "session-tools",
                generation: 1,
                capabilities: [
                    .init(
                        capabilityID: .logs,
                        status: .unavailable,
                        operations: [
                            .init(operationID: "follow", status: .unavailable, diagnostic: .init(
                                code: "operation_not_implemented",
                                message: "The follow operation is not implemented."
                            )),
                            .init(operationID: "backfill", status: .unavailable, diagnostic: .init(
                                code: "operation_not_implemented",
                                message: "The backfill operation is not implemented."
                            )),
                        ],
                        diagnostic: .init(
                            code: "not_implemented",
                            message: "The slice is not implemented."
                        )
                    ),
                    .init(
                        capabilityID: .performance,
                        status: .unavailable,
                        operations: [.init(
                            operationID: "sample",
                            status: .unavailable,
                            diagnostic: .init(
                                code: "operation_not_implemented",
                                message: "The sample operation is not implemented."
                            )
                        )],
                        diagnostic: .init(
                            code: "not_implemented",
                            message: "The slice is not implemented."
                        )
                    ),
                ],
                metadata: toolsMetadata
            )
        },
        openSessionHold: { _ in throw toolsTestError },
        waitForInterrupt: {},
        writeStandardOutput: { capture.appendStandardOutput($0) },
        writeStandardError: { capture.appendStandardError($0) }
    )
}

private func toolsDevice(_ id: String) -> DeviceDescriptor {
    DeviceDescriptor(
        deviceID: id,
        reference: id,
        platform: .ios,
        environment: .simulator,
        name: id,
        runtime: "iOS 27.2",
        observedState: .started,
        bootIdentity: "boot-tools",
        sessionReadiness: .ready,
        diagnostic: nil,
        observedMonotonicNanoseconds: 1
    )
}

private let toolsMetadata = ResponseMetadata(
    protocolVersion: .current,
    correlationID: "corr-tools"
)

private let toolsTestError = TrailClientError(
    code: .internal,
    message: "Unexpected operation in Tools CLI test."
)

private final class ToolsOutputCapture: Sendable {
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

private final class ToolsCallRecorder: Sendable {
    private let state = Mutex<[String]>([])

    var values: [String] { state.withLock { $0 } }

    func append(_ value: String) {
        state.withLock { $0.append(value) }
    }
}
