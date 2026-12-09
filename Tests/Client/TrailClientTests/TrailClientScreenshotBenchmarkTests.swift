import Foundation
import Testing
@testable import TrailClient

@Suite("Real TrailClient screenshot benchmarks", .serialized)
struct TrailClientScreenshotBenchmarkTests {
    @Test(
        "Screenshot latency with the stream closed and open",
        .enabled(if:
            ProcessInfo.processInfo.environment["TRAIL_RUN_SCREENSHOT_BENCHMARK"] == "1"
                || ProcessInfo.processInfo.environment["TRAIL_RUN_IOS_SCREENSHOT_BENCHMARK"] == "1"
        )
    )
    func screenshotLatency() async throws {
        let environment = ProcessInfo.processInfo.environment
        let deviceID = try #require(
            environment["TRAIL_SCREENSHOT_BENCHMARK_DEVICE"]
                ?? environment["TRAIL_DESKTOP_IOS_DEVICE"]
        )
        let home = try #require(environment["TRAIL_HOME"])
        let iterations = max(
            2,
            Int(
                environment["TRAIL_SCREENSHOT_BENCHMARK_ITERATIONS"]
                    ?? environment["TRAIL_IOS_SCREENSHOT_BENCHMARK_ITERATIONS"]
                    ?? "10"
            ) ?? 10
        )
        let outputPath = environment["TRAIL_SCREENSHOT_BENCHMARK_OUTPUT"]
            ?? environment["TRAIL_IOS_SCREENSHOT_BENCHMARK_OUTPUT"]
        let client = TrailClient(
            configuration: TrailClientConfiguration(
                dataDirectory: URL(fileURLWithPath: home, isDirectory: true)
            ),
            clientKind: .test,
            clientInstanceID: "screenshot-benchmark"
        )

        let ensureStarted = DispatchTime.now().uptimeNanoseconds
        let devices = try await client.devices().devices
        let ensureNanoseconds = DispatchTime.now().uptimeNanoseconds - ensureStarted
        #expect(devices.contains { $0.deviceID == deviceID && $0.observedState == .started })

        let closed = try await samples(
            count: iterations,
            client: client,
            deviceID: deviceID
        )
        let closedReport = ClientScreenshotClosedBenchmarkReport(
            deviceID: deviceID,
            ensureMilliseconds: milliseconds(ensureNanoseconds),
            streamClosed: Summary(samples: closed)
        )
        let closedData = try JSONEncoder.pretty.encode(closedReport)
        print("TRAIL_CLIENT_SCREENSHOT_CLOSED_BENCHMARK \(String(decoding: closedData, as: UTF8.self))")

        let stream = try await client.openScreenStream(deviceID: deviceID)
        let probe = ScreenshotBenchmarkStreamProbe()
        let consumer = Task {
            do {
                for try await event in stream.events {
                    await probe.record(event)
                }
            } catch {
                await probe.fail(error)
            }
        }
        defer { consumer.cancel() }
        _ = try await waitForStream(probe)
        let open = try await samples(
            count: iterations,
            client: client,
            deviceID: deviceID
        )
        try await stream.close()
        _ = await consumer.result

        if let outputPath, let png = open.last?.png {
            try png.write(to: URL(fileURLWithPath: outputPath), options: .atomic)
        }
        let report = ClientScreenshotBenchmarkReport(
            deviceID: deviceID,
            ensureMilliseconds: milliseconds(ensureNanoseconds),
            streamClosed: Summary(samples: closed),
            streamOpen: Summary(samples: open),
            streamEvents: await probe.snapshot()
        )
        let data = try JSONEncoder.pretty.encode(report)
        print("TRAIL_CLIENT_SCREENSHOT_BENCHMARK \(String(decoding: data, as: UTF8.self))")
    }

    private func samples(
        count: Int,
        client: TrailClient,
        deviceID: String
    ) async throws -> [ClientScreenshotSample] {
        var result: [ClientScreenshotSample] = []
        result.reserveCapacity(count)
        for _ in 0 ..< count {
            let started = DispatchTime.now().uptimeNanoseconds
            let capture = try await client.captureScreenImage(deviceID: deviceID)
            let duration = DispatchTime.now().uptimeNanoseconds - started
            result.append(ClientScreenshotSample(
                milliseconds: milliseconds(duration),
                byteCount: capture.png.count,
                sha256: capture.sha256,
                png: capture.png
            ))
        }
        return result
    }

    private func waitForStream(
        _ probe: ScreenshotBenchmarkStreamProbe
    ) async throws -> ScreenshotBenchmarkStreamSnapshot {
        for _ in 0 ..< 200 {
            let snapshot = await probe.snapshot()
            if let failure = snapshot.failure {
                throw TrailClientError(
                    code: .hostTransportUnavailable,
                    message: failure,
                    retryable: true
                )
            }
            // A media chunk proves that the Android and iOS stream transports are actively
            // delivering frames. Some older daemon builds omitted the redundant `ready` event
            // after the first keyframe, so do not discard a valid stream on that basis.
            if snapshot.chunkCount > 0 { return snapshot }
            try await Task.sleep(for: .milliseconds(50))
        }
        let snapshot = await probe.snapshot()
        if let data = try? JSONEncoder.pretty.encode(snapshot) {
            print("TRAIL_CLIENT_SCREENSHOT_STREAM_TIMEOUT \(String(decoding: data, as: UTF8.self))")
        }
        // Still measure the explicit stream-open condition when the transport handshake
        // succeeded but the daemon failed to produce media. The final report preserves this
        // distinction so these samples cannot be misreported as encoder-contention numbers.
        if snapshot.opened { return snapshot }
        throw TrailClientError(
            code: .timeout,
            message: "The screenshot benchmark stream did not become ready.",
            retryable: true
        )
    }

    private func milliseconds(_ nanoseconds: UInt64) -> Double {
        Double(nanoseconds) / 1_000_000
    }
}

private struct ClientScreenshotSample: Sendable {
    let milliseconds: Double
    let byteCount: Int
    let sha256: String
    let png: Data
}

private struct ClientScreenshotSummary: Codable {
    let coldMilliseconds: Double
    let warmMedianMilliseconds: Double
    let warmP95Milliseconds: Double
    let minimumMilliseconds: Double
    let maximumMilliseconds: Double
    let byteCount: Int
    let stableContent: Bool
}

private func Summary(samples: [ClientScreenshotSample]) -> ClientScreenshotSummary {
    let warm = Array(samples.dropFirst())
    let warmValues = warm.map(\.milliseconds).sorted()
    return ClientScreenshotSummary(
        coldMilliseconds: samples.first?.milliseconds ?? 0,
        warmMedianMilliseconds: percentile(warmValues, 0.5),
        warmP95Milliseconds: percentile(warmValues, 0.95),
        minimumMilliseconds: samples.map(\.milliseconds).min() ?? 0,
        maximumMilliseconds: samples.map(\.milliseconds).max() ?? 0,
        byteCount: samples.last?.byteCount ?? 0,
        stableContent: Set(samples.map(\.sha256)).count == 1
    )
}

private func percentile(_ sorted: [Double], _ percentile: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    let index = Int((Double(sorted.count - 1) * percentile).rounded(.up))
    return sorted[min(index, sorted.count - 1)]
}

private struct ScreenshotBenchmarkStreamSnapshot: Codable, Sendable {
    let opened: Bool
    let ready: Bool
    let chunkCount: Int
    let reconnectingCount: Int
    let closed: Bool
    let failure: String?
}

private actor ScreenshotBenchmarkStreamProbe {
    private var opened = false
    private var ready = false
    private var chunkCount = 0
    private var reconnectingCount = 0
    private var closed = false
    private var failure: String?

    func record(_ event: ScreenStreamEvent) {
        switch event {
        case .ready:
            ready = true
        case .chunk:
            chunkCount += 1
        case .opened:
            opened = true
        case .reconnecting:
            reconnectingCount += 1
        case .closed:
            closed = true
        case .statistics, .companion, .touch:
            break
        }
    }

    func fail(_ error: any Error) {
        failure = String(describing: error)
    }

    func snapshot() -> ScreenshotBenchmarkStreamSnapshot {
        ScreenshotBenchmarkStreamSnapshot(
            opened: opened,
            ready: ready,
            chunkCount: chunkCount,
            reconnectingCount: reconnectingCount,
            closed: closed,
            failure: failure
        )
    }
}

private struct ClientScreenshotBenchmarkReport: Codable {
    let deviceID: String
    let ensureMilliseconds: Double
    let streamClosed: ClientScreenshotSummary
    let streamOpen: ClientScreenshotSummary
    let streamEvents: ScreenshotBenchmarkStreamSnapshot
}

private struct ClientScreenshotClosedBenchmarkReport: Codable {
    let deviceID: String
    let ensureMilliseconds: Double
    let streamClosed: ClientScreenshotSummary
}

private extension JSONEncoder {
    static var pretty: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}
