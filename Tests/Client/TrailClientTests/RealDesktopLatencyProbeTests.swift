import Foundation
import Testing
@testable import TrailClient

/// Measures the desktop interaction phases end to end against a running `traild` over the same
/// TrailClient surface the app uses. Opt-in: it drives real touches on the selected device.
///
/// Env: `TRAIL_RUN_DESKTOP_LATENCY_PROBE=1`, `TRAIL_DESKTOP_IOS_DEVICE`, `TRAIL_HOME`;
/// optional `TRAIL_LATENCY_PROBE_ITERATIONS` (default 8) and `TRAIL_LATENCY_PROBE_POINT`
/// (`x,y`, default `0.5,0.5`). Moves stay within 1% of the point so a swipe is near-inert.
@Suite(
    "Trail Desktop real latency probe", .serialized, .tags(.live),
    .enabled(if: ProcessInfo.processInfo.environment["TRAIL_RUN_DESKTOP_LATENCY_PROBE"] == "1")
)
struct RealDesktopLatencyProbeTests {
    @Test("re-entry, pointer phases and finite tap latency")
    func latency() async throws {
        let environment = ProcessInfo.processInfo.environment
        let deviceID = try #require(environment["TRAIL_DESKTOP_IOS_DEVICE"])
        let home = try #require(environment["TRAIL_HOME"])
        let iterations = max(2, Int(environment["TRAIL_LATENCY_PROBE_ITERATIONS"] ?? "") ?? 8)
        let coordinates = (environment["TRAIL_LATENCY_PROBE_POINT"] ?? "0.5,0.5")
            .split(separator: ",")
            .compactMap { Double($0) }
        let anchor = coordinates.count == 2 ? coordinates : [0.5, 0.5]
        let client = TrailClient(
            configuration: TrailClientConfiguration(
                dataDirectory: URL(fileURLWithPath: home, isDirectory: true),
                daemonExecutable: environment["TRAIL_DAEMON_EXECUTABLE"].map {
                    URL(fileURLWithPath: $0)
                }
            ),
            clientKind: .test,
            clientInstanceID: "desktop-latency-probe"
        )
        var samples: [String: [Duration]] = [:]
        func record(_ phase: String, _ duration: Duration) {
            samples[phase, default: []].append(duration)
            print("TRAIL_LATENCY_SAMPLE phase=\(phase) ms=\(Self.milliseconds(duration))")
        }

        // Re-entry mirrors DeviceWorkspaceController.probeAndStart: probe, geometry, stream.
        // Optional idle wait first so the Session outlives idleRetention (60 s) and retires: the
        // first iteration then measures a cold Session + Runner start.
        if let wait = Int(environment["TRAIL_LATENCY_PROBE_COLD_WAIT_SECONDS"] ?? "") {
            try await Task.sleep(for: .seconds(wait))
        }
        func reenter(_ prefix: String) async throws {
            let total = ContinuousClock.now
            var started = ContinuousClock.now
            _ = try await client.probeSession(deviceID: deviceID)
            record("\(prefix).probe", started.duration(to: .now))
            started = .now
            _ = try await client.screenInfo(deviceID: deviceID)
            record("\(prefix).screen_info", started.duration(to: .now))
            started = .now
            let stream = try await client.openScreenStream(deviceID: deviceID)
            record("\(prefix).stream_open", started.duration(to: .now))
            started = .now
            var iterator = stream.events.makeAsyncIterator()
            while let event = try await iterator.next() {
                if case .chunk = event { break }
            }
            record("\(prefix).first_chunk", started.duration(to: .now))
            record("\(prefix).total", total.duration(to: .now))
            try await stream.close()
        }
        for iteration in 0 ..< iterations {
            let prefix = iteration == 0 ? "reentry_first" : "reentry"
            do {
                try await reenter(prefix)
            } catch {
                print("TRAIL_LATENCY_PROBE reentry iteration=\(iteration) error=\(error)")
            }
        }

        guard environment["TRAIL_LATENCY_PROBE_INPUT"] != "0" else {
            Self.report(samples)
            return
        }
        let stream = try await client.openScreenStream(deviceID: deviceID)
        let chunks = ChunkClock()
        let drain = Task {
            do {
                for try await event in stream.events {
                    if case .chunk = event { await chunks.mark() }
                }
            } catch {
                print("TRAIL_LATENCY_PROBE stream drain ended: \(error)")
            }
        }
        defer { drain.cancel() }
        let point = try NormalizedPoint(x: anchor[0], y: anchor[1])
        for iteration in 0 ..< iterations {
            let gestureID = "latency-\(iteration)-\(UUID().uuidString.lowercased())"
            var sequence: UInt64 = 1
            func send(_ phase: ScreenPointerPhase, dx: Double) async throws {
                let started = ContinuousClock.now
                try await stream.sendPointer(ScreenPointerEvent(
                    gestureID: gestureID,
                    sequence: sequence,
                    phase: phase,
                    point: try NormalizedPoint(x: anchor[0] + dx, y: anchor[1])
                ))
                record("pointer.\(phase.rawValue)", started.duration(to: .now))
                sequence += 1
            }
            let gestureStarted = ContinuousClock.now
            try await send(.began, dx: 0)
            for step in 1 ... 5 {
                try await send(.moved, dx: Double(step) * 0.002)
                try await Task.sleep(for: .milliseconds(16))
            }
            try await send(.ended, dx: 0.01)
            try await Task.sleep(for: .milliseconds(600))
            // Only a gesture that changed pixels produces a chunk; inert ones are not reported.
            if let chunk = await chunks.first(after: gestureStarted),
               gestureStarted.duration(to: chunk) < .milliseconds(1_000)
            {
                record("pointer.began_to_first_chunk", gestureStarted.duration(to: chunk))
            }
        }
        try await stream.close()

        for _ in 0 ..< iterations {
            let started = ContinuousClock.now
            _ = try await client.performInput(
                deviceID: deviceID,
                action: .physical(.tap(point: point))
            )
            record("finite.tap", started.duration(to: .now))
            try await Task.sleep(for: .milliseconds(150))
        }
        Self.report(samples)
    }

    private static func report(_ samples: [String: [Duration]]) {
        for phase in samples.keys.sorted() {
            let values = samples[phase, default: []].map(milliseconds).sorted()
            print(String(
                format: "TRAIL_LATENCY_PROBE phase=%@ n=%d median=%.1fms p95=%.1fms max=%.1fms",
                phase,
                values.count,
                percentile(values, 0.5),
                percentile(values, 0.95),
                values.last ?? 0
            ))
        }
    }

    private actor ChunkClock {
        private var instants: [ContinuousClock.Instant] = []

        func mark() { instants.append(.now) }

        func first(after instant: ContinuousClock.Instant) -> ContinuousClock.Instant? {
            instants.first { $0 > instant }
        }
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1_000
            + Double(components.attoseconds) / 1_000_000_000_000_000
    }

    private static func percentile(_ sorted: [Double], _ fraction: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let index = Int((Double(sorted.count - 1) * fraction).rounded())
        return sorted[index]
    }
}
