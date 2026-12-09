import Foundation
import TrailClient

/// Times the operations an agent pays for on one device, against a running daemon: reading the screen, tapping, typing, swiping, waiting for the screen to settle.
///
/// The output is the performance result shape (`scripts/verification/perf/perf-result.schema.json`): every
/// metric keeps its raw samples so `scripts/bench-ab.py` can pair two builds.
@main
struct TrailInputBenchmarks {
    static func main() async throws {
        let configuration = try BenchmarkConfiguration(arguments: Array(CommandLine.arguments.dropFirst()))
        let bench = Bench(configuration: configuration)
        let scenarios = Scenario.all.filter {
            configuration.scenarios.isEmpty || configuration.scenarios.contains($0.name)
        }
        guard !scenarios.isEmpty else { throw BenchmarkError.unknownScenario }
        var metrics: [String: Metric] = [:]
        for scenario in scenarios {
            do {
                for _ in 0 ..< configuration.warmups { _ = try await scenario.run(bench) }
                var samples: [String: [Double]] = [:]
                for _ in 0 ..< configuration.iterations {
                    // An agent thinks between actions: with `--idle-ms` every pass starts cold,
                    // the way a real one does, instead of right behind the previous pass.
                    if configuration.idleMilliseconds > 0 {
                        try await Task.sleep(for: .milliseconds(configuration.idleMilliseconds))
                    }
                    for (name, value) in try await scenario.run(bench) {
                        samples[name, default: []].append(value)
                    }
                }
                for (name, values) in samples {
                    let key = name.isEmpty ? scenario.name : "\(scenario.name).\(name)"
                    metrics[key] = Metric(unit: name.hasSuffix("count") ? "count" : "ms", samples: values)
                }
            } catch {
                // One scenario the device cannot run (no such element, no Runner) must not hide
                // the others: it is reported and left out.
                FileHandle.standardError.write(
                    Data("scenario \(scenario.name) failed: \(error)\n".utf8)
                )
            }
        }
        let report = BenchmarkReport(
            deviceID: configuration.deviceID,
            applicationID: configuration.applicationID,
            iterations: configuration.iterations,
            warmups: configuration.warmups,
            idleMilliseconds: configuration.idleMilliseconds,
            metrics: metrics
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = configuration.pretty
            ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            : [.sortedKeys, .withoutEscapingSlashes]
        FileHandle.standardOutput.write(try encoder.encode(report))
        FileHandle.standardOutput.write(Data("\n".utf8))
        if configuration.summary {
            FileHandle.standardError.write(Data(report.table().utf8))
        }
    }
}

/// What one scenario needs to act on the device.
private struct Bench: Sendable {
    let configuration: BenchmarkConfiguration
    let client = TrailClient(
        clientKind: .test,
        clientInstanceID: "perf-benchmark-\(UUID().uuidString.lowercased())"
    )

    var device: String { configuration.deviceID }
    var applicationID: String { configuration.applicationID }

    func application() throws -> ApplicationTarget {
        try ApplicationTarget(identifier: configuration.applicationID)
    }

    func query(_ identifier: String) throws -> ElementQuery {
        try ElementQuery(accessibilityIdentifier: identifier)
    }

    func policy(_ mode: SynchronizationMode, timeout: UInt64 = 10_000) throws -> InputCompletionPolicy {
        try InputCompletionPolicy(
            mode: mode,
            applicationID: configuration.applicationID,
            timeoutMilliseconds: timeout
        )
    }

    /// Wall time of `body` in milliseconds, with the receipt it returned.
    func timed<Value>(_ body: () async throws -> Value) async throws -> (Double, Value) {
        let started = DispatchTime.now().uptimeNanoseconds
        let value = try await body()
        return (Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000, value)
    }

    /// The samples every input scenario reports: the caller's wall time, the Runtime's own split,
    /// and the completion's split when one ran.
    func samples(_ wall: Double, _ receipt: ActionReceipt) -> [String: Double] {
        var result: [String: Double] = [
            "": wall,
            "runtime": ms(receipt.timing.totalNanoseconds),
            "queue": ms(receipt.timing.queueNanoseconds),
            "resolution": ms(receipt.timing.resolutionNanoseconds),
            "dispatch": ms(receipt.timing.dispatchNanoseconds),
        ]
        if let synchronization = receipt.synchronization {
            result["sync.total"] = ms(synchronization.timing.totalNanoseconds)
            result["sync.read.count"] = Double(synchronization.observationCount)
            if let firstChange = synchronization.timing.firstChangeNanoseconds {
                result["sync.firstChange"] = ms(firstChange)
            }
            if let settle = synchronization.timing.settleNanoseconds {
                result["sync.settle"] = ms(settle)
            }
        }
        return result
    }

    func ms(_ nanoseconds: UInt64) -> Double { Double(nanoseconds) / 1_000_000 }
}

private struct Scenario: Sendable {
    let name: String
    /// One pass. Returns the samples it took, keyed by sub-metric (`""` is the scenario itself).
    let run: @Sendable (Bench) async throws -> [String: Double]

    static let all: [Scenario] = [
        Scenario(name: "snapshot") { bench in
            let (wall, snapshot) = try await bench.timed {
                try await bench.client.capturePerceptionSnapshot(
                    deviceID: bench.device,
                    applicationID: bench.applicationID
                )
            }
            return ["": wall, "element.count": Double(snapshot.elements.count)]
        },
        Scenario(name: "snapshot.agent") { bench in
            let (wall, _) = try await bench.timed {
                try await bench.client.captureAgentPerceptionSnapshot(
                    deviceID: bench.device,
                    applicationID: bench.applicationID
                )
            }
            return ["": wall]
        },
        Scenario(name: "screenshot") { bench in
            let (wall, _) = try await bench.timed {
                try await bench.client.captureScreenImage(deviceID: bench.device)
            }
            return ["": wall]
        },
        Scenario(name: "tap.physical.dispatch") { bench in
            let point = try NormalizedPoint(x: 0.92, y: 0.72)
            let (wall, receipt) = try await bench.timed {
                try await bench.client.performInput(
                    deviceID: bench.device,
                    action: .physical(.tap(point: point))
                )
            }
            return bench.samples(wall, receipt)
        },
        Scenario(name: "tap.element.dispatch") { bench in
            let action = InputAction.element(.tap(
                application: try bench.application(),
                query: try bench.query("increment-button")
            ))
            let (wall, receipt) = try await bench.timed {
                try await bench.client.performInput(deviceID: bench.device, action: action)
            }
            return bench.samples(wall, receipt)
        },
        Scenario(name: "tap.element.change") { bench in
            let action = InputAction.element(.tap(
                application: try bench.application(),
                query: try bench.query("increment-button")
            ))
            let policy = try bench.policy(.change)
            let (wall, receipt) = try await bench.timed {
                try await bench.client.performInput(
                    deviceID: bench.device,
                    action: action,
                    completion: policy
                )
            }
            return bench.samples(wall, receipt)
        },
        Scenario(name: "tap.element.settled") { bench in
            let action = InputAction.element(.tap(
                application: try bench.application(),
                query: try bench.query("increment-button")
            ))
            let policy = try bench.policy(.settled)
            let (wall, receipt) = try await bench.timed {
                try await bench.client.performInput(
                    deviceID: bench.device,
                    action: action,
                    completion: policy
                )
            }
            return bench.samples(wall, receipt)
        },
        Scenario(name: "tap.agent.settled") { bench in
            let action = InputAction.element(.tap(
                application: try bench.application(),
                query: try bench.query("increment-button")
            ))
            let policy = try bench.policy(.settled)
            let (wall, receipt) = try await bench.timed {
                try await bench.client.performAgentInput(
                    deviceID: bench.device,
                    action: action,
                    completion: policy
                )
            }
            return bench.samples(wall, receipt)
        },
        Scenario(name: "tap.transition.settled") { bench in
            let action = InputAction.element(.tap(
                application: try bench.application(),
                query: try bench.query("transition-button")
            ))
            let policy = try bench.policy(.settled)
            let (wall, receipt) = try await bench.timed {
                try await bench.client.performInput(
                    deviceID: bench.device,
                    action: action,
                    completion: policy
                )
            }
            return bench.samples(wall, receipt)
        },
        Scenario(name: "type.element.1") { bench in
            let action = InputAction.element(.type(
                application: try bench.application(),
                query: try bench.query("input-field"),
                text: "a"
            ))
            let (wall, receipt) = try await bench.timed {
                try await bench.client.performInput(deviceID: bench.device, action: action)
            }
            return bench.samples(wall, receipt)
        },
        Scenario(name: "type.element.11") { bench in
            let action = InputAction.element(.type(
                application: try bench.application(),
                query: try bench.query("input-field"),
                text: "hello world"
            ))
            let (wall, receipt) = try await bench.timed {
                try await bench.client.performInput(deviceID: bench.device, action: action)
            }
            return bench.samples(wall, receipt)
        },
        Scenario(name: "fill.element.11") { bench in
            let action = InputAction.element(.fill(
                application: try bench.application(),
                query: try bench.query("input-field"),
                text: "hello world"
            ))
            let (wall, receipt) = try await bench.timed {
                try await bench.client.performInput(deviceID: bench.device, action: action)
            }
            return bench.samples(wall, receipt)
        },
        Scenario(name: "swipe.physical.dispatch") { bench in
            // Up then down, so the screen ends each pair where it began.
            let top = try NormalizedPoint(x: 0.5, y: 0.45)
            let bottom = try NormalizedPoint(x: 0.5, y: 0.65)
            let duration = try InputDuration(milliseconds: 200)
            let (wall, receipt) = try await bench.timed {
                try await bench.client.performInput(
                    deviceID: bench.device,
                    action: .physical(.swipe(from: bottom, to: top, duration: duration))
                )
            }
            _ = try await bench.client.performInput(
                deviceID: bench.device,
                action: .physical(.swipe(from: top, to: bottom, duration: duration)),
                completion: bench.policy(.settled, timeout: 3_000)
            )
            return bench.samples(wall, receipt)
        },
        // Any app: tap the first `--tap-ids` element and wait for the screen to settle, then the
        // second to come back. On a tab bar this is a whole-screen navigation each way.
        Scenario(name: "nav.settled") { bench in
            guard bench.configuration.tapIDs.count == 2 else {
                throw BenchmarkError.invalidArguments
            }
            var result: [String: Double] = [:]
            for (suffix, identifier) in zip(["go", "back"], bench.configuration.tapIDs) {
                let action = InputAction.element(.tap(
                    application: try bench.application(),
                    query: try bench.query(identifier)
                ))
                let policy = try bench.policy(.settled)
                let (wall, receipt) = try await bench.timed {
                    try await bench.client.performAgentInput(
                        deviceID: bench.device,
                        action: action,
                        completion: policy
                    )
                }
                for (name, value) in bench.samples(wall, receipt) {
                    result[name.isEmpty ? suffix : "\(suffix).\(name)"] = value
                }
            }
            return result
        },
        Scenario(name: "wait.settled") { bench in
            let policy = try bench.policy(.settled)
            let (wall, result) = try await bench.timed {
                try await bench.client.waitForSynchronization(
                    deviceID: bench.device,
                    applicationID: bench.applicationID,
                    policy: policy
                )
            }
            _ = result
            return ["": wall]
        },
    ]
}

private struct BenchmarkConfiguration: Sendable {
    let deviceID: String
    let applicationID: String
    let iterations: Int
    let warmups: Int
    let scenarios: Set<String>
    let pretty: Bool
    let summary: Bool
    let idleMilliseconds: Int
    let tapIDs: [String]

    init(arguments: [String]) throws {
        var values: [String: String] = [:]
        var flags: Set<String> = []
        var index = 0
        while index < arguments.count {
            let key = arguments[index]
            guard key.hasPrefix("--") else { throw BenchmarkError.invalidArguments }
            if key == "--pretty" || key == "--summary" || key == "--list" {
                flags.insert(key)
                index += 1
                continue
            }
            guard index + 1 < arguments.count else { throw BenchmarkError.invalidArguments }
            values[key] = arguments[index + 1]
            index += 2
        }
        if flags.contains("--list") {
            print(Scenario.all.map(\.name).joined(separator: "\n"))
            exit(0)
        }
        guard let deviceID = values["--device"], !deviceID.isEmpty,
              let applicationID = values["--app"], !applicationID.isEmpty
        else {
            throw BenchmarkError.invalidArguments
        }
        let iterations = values["--iterations"].flatMap(Int.init) ?? 30
        let warmups = values["--warmups"].flatMap(Int.init) ?? 2
        guard iterations >= 1, iterations <= 1_000, warmups >= 0, warmups <= 100 else {
            throw BenchmarkError.invalidArguments
        }
        self.deviceID = deviceID
        self.applicationID = applicationID
        self.iterations = iterations
        self.warmups = warmups
        scenarios = Set((values["--scenarios"] ?? "").split(separator: ",").map(String.init))
        tapIDs = (values["--tap-ids"] ?? "").split(separator: ",").map(String.init)
        idleMilliseconds = max(0, values["--idle-ms"].flatMap(Int.init) ?? 0)
        pretty = flags.contains("--pretty")
        summary = flags.contains("--summary")
    }
}

private enum BenchmarkError: Error, LocalizedError {
    case invalidArguments
    case unknownScenario

    var errorDescription: String? {
        switch self {
        case .invalidArguments:
            """
            Usage: trail-input-benchmark --device <id> --app <bundle-id> [--iterations 30] \
            [--warmups 2] [--idle-ms 0] [--scenarios a,b] [--tap-ids go,back] [--pretty] [--summary] | --list
            """
        case .unknownScenario:
            "No scenario matches --scenarios. Run with --list."
        }
    }
}

private struct Metric: Codable {
    let unit: String
    let samples: [Double]
}

private struct BenchmarkReport: Codable {
    let deviceID: String
    let applicationID: String
    let iterations: Int
    let warmups: Int
    let idleMilliseconds: Int
    let metrics: [String: Metric]

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case applicationID = "applicationId"
        case iterations, warmups, idleMilliseconds, metrics
    }

    /// One row per metric for a person: p50, p95, minimum, maximum.
    func table() -> String {
        let width = metrics.keys.map(\.count).max() ?? 0
        return metrics.keys.sorted().map { name in
            let sorted = (metrics[name]?.samples ?? []).sorted()
            func value(_ percentile: Double) -> Double {
                guard !sorted.isEmpty else { return .nan }
                let index = max(0, min(sorted.count - 1, Int(ceil(percentile * Double(sorted.count))) - 1))
                return sorted[index]
            }
            return name.padding(toLength: width, withPad: " ", startingAt: 0)
                + String(format: "  p50 %8.1f  p95 %8.1f  min %8.1f  max %8.1f  n=%d",
                         value(0.50), value(0.95), sorted.first ?? .nan, sorted.last ?? .nan, sorted.count)
        }.joined(separator: "\n") + "\n"
    }
}
