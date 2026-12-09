import Foundation
import Testing
import TrailTools

@testable import TrailDaemon

@Suite("Network traffic artifact store")
struct NetworkTrafficArtifactStoreTests {
    @Test("persists complete body references and recovers them after restart")
    func persistsReferenceAndRestarts() async throws {
        let root = try makeArtifactTestDirectory()
        defer { removeArtifactTestDirectory(root) }
        let body = NetworkTrafficdBody(
            data: Data("prefix".utf8),
            byteCount: 42,
            contentType: "text/plain; charset=utf-8",
            mediaType: "text/plain",
            charset: "utf-8",
            contentEncoding: "gzip",
            filename: "request.txt"
        )
        let event = try NetworkEvent.request(
            flowID: "flow-body",
            observedAt: "2026-08-04T12:00:00.000Z",
            monotonicNanoseconds: 10,
            method: "POST",
            url: "https://example.test/upload",
            headers: ["content-type": ["text/plain; charset=utf-8"]],
            body: body.summary()
        )

        let registry = NetworkTrafficArtifactRegistry(directory: root)
        let store = try await registry.openTraffic("traffic-body")
        let persisted = try await store.persist(NetworkProxyObservation(
            event: event,
            capturedBody: body
        ))
        let reference = try #require(persisted.body?.reference)
        #expect(reference.byteCount == 42)
        #expect(reference.capturedCount == 6)
        #expect(reference.mediaType == "text/plain")
        #expect(reference.charset == "utf-8")
        #expect(reference.contentEncoding == "gzip")
        #expect(reference.filename == "request.txt")
        #expect(reference.truncated)

        let restartedRegistry = NetworkTrafficArtifactRegistry(directory: root)
        let restarted = try await restartedRegistry.existingTraffic("traffic-body")
        #expect(try await restarted.readBody(reference) == body.data)
        let backfill = try await restarted.backfill(limit: 10)
        #expect(backfill == [persisted])
        #expect(backfill.first?.body?.reference == reference)
    }

    @Test("backfill is tail-bounded and a partial final append is repaired")
    func boundedBackfillAndRecovery() async throws {
        let root = try makeArtifactTestDirectory()
        defer { removeArtifactTestDirectory(root) }
        let registry = NetworkTrafficArtifactRegistry(directory: root)
        let store = try await registry.openTraffic("traffic-recovery")
        for index in 1 ... 3 {
            _ = try await store.persist(NetworkProxyObservation(event: try requestEvent(index)))
        }

        let trafficDirectory = try #require(
            FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: nil
            ).first
        )
        let eventLog = trafficDirectory.appendingPathComponent("events.jsonl")
        let handle = try FileHandle(forWritingTo: eventLog)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"interrupted\":".utf8))
        try handle.close()

        let restartedRegistry = NetworkTrafficArtifactRegistry(directory: root)
        let restarted = try await restartedRegistry.existingTraffic("traffic-recovery")
        let backfill = try await restarted.backfill(limit: 2)
        #expect(backfill.map(\.flowID) == ["flow-2", "flow-3"])
        #expect(try Data(contentsOf: eventLog).last == 0x0A)
    }

    @Test("restart rejects corruption in a durable event-log line")
    func rejectsDurableCorruption() async throws {
        let root = try makeArtifactTestDirectory()
        defer { removeArtifactTestDirectory(root) }
        let registry = NetworkTrafficArtifactRegistry(directory: root)
        let store = try await registry.openTraffic("traffic-corrupt")
        _ = try await store.persist(NetworkProxyObservation(event: try requestEvent(1)))
        _ = try await store.persist(NetworkProxyObservation(event: try requestEvent(2)))

        let trafficDirectory = try #require(
            FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: nil
            ).first
        )
        let eventLog = trafficDirectory.appendingPathComponent("events.jsonl")
        var lines = String(decoding: try Data(contentsOf: eventLog), as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: false)
        lines[0] = "{\"broken\":true}"
        try Data(lines.joined(separator: "\n").utf8).write(to: eventLog)

        let restartedRegistry = NetworkTrafficArtifactRegistry(directory: root)
        await #expect(throws: NetworkTrafficArtifactError.self) {
            _ = try await restartedRegistry.existingTraffic("traffic-corrupt")
        }
    }

    @Test("HAR is derived from the persisted event journal and body store")
    func exportsPersistedHAR() async throws {
        let root = try makeArtifactTestDirectory()
        defer { removeArtifactTestDirectory(root) }
        let registry = NetworkTrafficArtifactRegistry(directory: root)
        let store = try await registry.openTraffic("traffic-har")
        let requestBody = NetworkTrafficdBody(
            data: Data("name=trail".utf8),
            byteCount: 10,
            contentType: "application/x-www-form-urlencoded",
            mediaType: "application/x-www-form-urlencoded",
            charset: nil,
            contentEncoding: nil,
            filename: nil
        )
        let responseBody = NetworkTrafficdBody(
            data: Data("{\"ok\":true}".utf8),
            byteCount: 11,
            contentType: "application/json; charset=utf-8",
            mediaType: "application/json",
            charset: "utf-8",
            contentEncoding: nil,
            filename: nil
        )
        _ = try await store.persist(NetworkProxyObservation(
            event: try NetworkEvent.request(
                flowID: "flow-har",
                observedAt: "2026-08-04T12:00:00.000Z",
                monotonicNanoseconds: 1_000_000,
                method: "POST",
                url: "https://example.test/items?a=1&a=2",
                headers: ["content-type": ["application/x-www-form-urlencoded"]],
                body: requestBody.summary()
            ),
            capturedBody: requestBody
        ))
        _ = try await store.persist(NetworkProxyObservation(
            event: try NetworkEvent.response(
                flowID: "flow-har",
                observedAt: "2026-08-04T12:00:00.009Z",
                monotonicNanoseconds: 10_000_000,
                status: 201,
                statusText: "Created",
                headers: ["content-type": ["application/json; charset=utf-8"]],
                body: responseBody.summary()
            ),
            capturedBody: responseBody
        ))
        _ = try await store.persist(NetworkProxyObservation(event: try NetworkEvent.timing(
            flowID: "flow-har",
            observedAt: "2026-08-04T12:00:00.009Z",
            monotonicNanoseconds: 10_000_000,
            timing: try NetworkTiming(
                totalMilliseconds: 9,
                phases: [
                    try NetworkTimingPhase(kind: .upload, startMilliseconds: 0, durationMilliseconds: 2),
                    try NetworkTimingPhase(kind: .wait, startMilliseconds: 2, durationMilliseconds: 4),
                    try NetworkTimingPhase(kind: .download, startMilliseconds: 6, durationMilliseconds: 3),
                ]
            )
        )))

        let har = try await store.exportHAR()
        let rootObject = try #require(JSONSerialization.jsonObject(with: har) as? [String: Any])
        let log = try #require(rootObject["log"] as? [String: Any])
        let entries = try #require(log["entries"] as? [[String: Any]])
        let entry = try #require(entries.first)
        #expect(entry["_trailFlowId"] as? String == "flow-har")
        #expect(entry["time"] as? Double == 9)
        let request = try #require(entry["request"] as? [String: Any])
        #expect(request["bodySize"] as? Int == 10)
        let query = try #require(request["queryString"] as? [[String: Any]])
        #expect(query.map { $0["value"] as? String } == ["1", "2"])
        let response = try #require(entry["response"] as? [String: Any])
        #expect(response["bodySize"] as? Int == 11)
    }

    @Test("opaque traffic identifiers cannot escape the artifact root")
    func trafficIdentityIsPathSafe() async throws {
        let root = try makeArtifactTestDirectory()
        defer { removeArtifactTestDirectory(root) }
        let registry = NetworkTrafficArtifactRegistry(directory: root)
        _ = try await registry.openTraffic("../../outside")

        let children = try FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil
        )
        let child = try #require(children.first)
        #expect(children.count == 1)
        #expect(child.lastPathComponent.utf8.count == 64)
        #expect(child.lastPathComponent.allSatisfy { $0.isHexDigit })
        #expect(FileManager.default.fileExists(
            atPath: child.appendingPathComponent("traffic.json").path
        ))
    }

    private func requestEvent(_ index: Int) throws -> NetworkEvent {
        try NetworkEvent.request(
            flowID: "flow-\(index)",
            observedAt: "2026-08-04T12:00:00.000Z",
            monotonicNanoseconds: UInt64(index),
            method: "GET",
            url: "https://example.test/\(index)",
            headers: [:]
        )
    }
}

private func makeArtifactTestDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("trail-network-artifact-tests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func removeArtifactTestDirectory(_ url: URL) {
    do {
        try FileManager.default.removeItem(at: url)
    } catch {
        Issue.record("Failed to remove artifact test directory \(url.path): \(error)")
    }
}
