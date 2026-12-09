import CryptoKit
import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

struct TrailNetworkDataCommandTests {
    @Test("condition apply builds a custom condition and a preset without values")
    func conditionApply() async throws {
        let applied = NetworkDataRecorder()
        var network = TrailCommandNetworkEnvironment()
        network.applyCondition = { trafficID, condition in
            applied.conditions.withLock { $0.append(condition) }
            return try NetworkConditionState(
                trafficID: trafficID,
                condition: condition,
                generation: 1,
                metadata: .init(protocolVersion: .current, correlationID: "condition")
            )
        }
        let environment = makeNetworkEnvironment(network, recorder: applied)

        try await TrailCommand.execute(
            arguments: ["network", "condition", "apply", "--traffic", "c1", "--profile", "edge"],
            environment: environment
        )
        try await TrailCommand.execute(
            arguments: [
                "network", "condition", "apply", "--traffic", "c1", "--profile", "custom",
                "--down", "300", "--latency", "250",
            ],
            environment: environment
        )

        #expect(
            applied.conditions.withLock { $0 } == [
                try .preset(.edge),
                try NetworkCondition(profile: .custom, downKbps: 300, upKbps: 0, latencyMilliseconds: 250),
            ])
        #expect(applied.output.withLock { $0 }.contains("Network condition of c1: custom: down 300 kbps"))
    }

    @Test("har writes the archive to the requested file")
    func harWritesFile() async throws {
        let recorder = NetworkDataRecorder()
        var network = TrailCommandNetworkEnvironment()
        network.har = { trafficID in
            try NetworkHARExportResult(
                trafficID: trafficID,
                data: Data(#"{"log":{}}"#.utf8),
                protocolVersion: .current
            )
        }

        try await TrailCommand.execute(
            arguments: ["network", "har", "--traffic", "c1", "--output", "out/traffic.har", "--json"],
            environment: makeNetworkEnvironment(network, recorder: recorder)
        )

        #expect(recorder.writtenPath.withLock { $0 } == "/work/out/traffic.har")
        #expect(recorder.output.withLock { $0 }.contains(#""byteCount":10"#))
    }

    @Test("flows list passes the filters and needs no --device")
    func flowsFiltersWithoutDevice() async throws {
        let seen = Mutex<[String]>([])
        var network = TrailCommandNetworkEnvironment()
        network.flows = { device, traffic, operation, _, limit, filter in
            seen.withLock {
                $0.append("\(device ?? "nil")|\(traffic)|\(operation.rawValue)|\(limit)|"
                    + "\(filter.host ?? "-")|\(filter.method ?? "-")|\(filter.status ?? "-")|\(filter.route ?? "-")")
            }
            return NetworkFlowQueryResult(
                deviceID: "d", trafficID: traffic, operation: .list, active: true,
                droppedEventCount: 0, flows: [], events: [], schemas: [],
                metadata: .init(protocolVersion: .current, correlationID: "flows")
            )
        }

        try await TrailCommand.execute(
            arguments: [
                "network", "flows", "--traffic", "c1", "--host", "api.example.com", "--method", "post",
                "--status", "5xx", "--route", "/v2",
            ],
            environment: makeNetworkEnvironment(network, recorder: NetworkDataRecorder())
        )

        #expect(seen.withLock { $0 } == ["nil|c1|list|20|api.example.com|post|5xx|/v2"])
    }

    @Test("filters are refused outside list")
    func filtersOnlyForList() async throws {
        await #expect(throws: (any Error).self) {
            try await TrailCommand.execute(
                arguments: ["network", "flows", "detail", "--traffic", "c1", "--flow", "f", "--host", "x"],
                environment: makeNetworkEnvironment(TrailCommandNetworkEnvironment(), recorder: NetworkDataRecorder())
            )
        }
    }

    @Test("body decodes a gzip response by default and keeps the captured bytes with --raw")
    func bodyDecodesGzip() async throws {
        let gzip = Data(base64Encoded: "H4sIAAAAAAAC/8tIzcnJVygpSszMAQBJhVWFCwAAAA==")!
        let digest = SHA256.hash(data: gzip).map { String(format: "%02x", $0) }.joined()
        var network = TrailCommandNetworkEnvironment()
        network.body = { traffic, _, _ in
            try NetworkBodyReadResult(
                trafficID: traffic,
                reference: NetworkBodyReference(
                    sha256: digest, byteCount: gzip.count, capturedCount: gzip.count,
                    contentEncoding: "gzip", truncated: false
                ),
                data: gzip,
                protocolVersion: .current
            )
        }
        let decoded = NetworkDataRecorder()
        try await TrailCommand.execute(
            arguments: ["network", "body", "--traffic", "c1", "--flow", "f1"],
            environment: makeNetworkEnvironment(network, recorder: decoded)
        )
        let text = decoded.output.withLock { $0 }
        #if canImport(Compression)
            #expect(text.contains("hello trail"))
            #expect(!text.contains("Binary body"))
        #endif

        let raw = NetworkDataRecorder()
        try await TrailCommand.execute(
            arguments: ["network", "body", "--traffic", "c1", "--flow", "f1", "--raw"],
            environment: makeNetworkEnvironment(network, recorder: raw)
        )
        #expect(raw.output.withLock { $0 }.contains("Binary body of \(gzip.count) bytes"))
    }

    @Test("flows detail requires --flow before any Network call")
    func flowsValidatesFlow() async throws {
        await #expect(throws: (any Error).self) {
            try await TrailCommand.execute(
                arguments: ["network", "flows", "detail", "--traffic", "c1"],
                environment: makeNetworkEnvironment(TrailCommandNetworkEnvironment(), recorder: NetworkDataRecorder())
            )
        }
    }
}

private final class NetworkDataRecorder: Sendable {
    let conditions = Mutex<[NetworkCondition]>([])
    let output = Mutex("")
    let writtenPath = Mutex("")
}

private func makeNetworkEnvironment(
    _ network: TrailCommandNetworkEnvironment,
    recorder: NetworkDataRecorder
) -> TrailCommandEnvironment {
    TrailCommandEnvironment(
        daemonStatus: { .stopped },
        ensureDaemon: { throw unexpected() },
        shutdownDaemon: { throw unexpected() },
        devices: { throw unexpected() },
        sessions: { throw unexpected() },
        probeSession: { _ in throw unexpected() },
        network: network,
        openSessionHold: { _ in throw unexpected() },
        currentDirectory: URL(fileURLWithPath: "/work", isDirectory: true),
        writeFile: { _, url, _ in recorder.writtenPath.withLock { $0 = url.path } },
        waitForInterrupt: {},
        writeStandardOutput: { value in recorder.output.withLock { $0 += value } },
        writeStandardError: { _ in }
    )
}

private func unexpected() -> TrailClientError {
    TrailClientError(code: .internal, message: "Unexpected Network CLI test operation.")
}
