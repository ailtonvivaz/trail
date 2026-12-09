import Foundation
import Synchronization

/// Where the time of one client process went, by phase.
///
/// Off unless `TRAIL_TIMING` is set or a surface turns it on (`trail --timing`): a disabled
/// collector costs one atomic load per phase and records nothing. It is a measuring instrument —
/// nothing reads it to decide what to do.
///
/// A phase can run more than once in a process (a 401 repeats `ensure`), so a row is a total and
/// a count, in the order the phase first ran.
public final class TrailClientTiming: Sendable {
    public enum Format: String, Sendable {
        /// One aligned row per phase, for a person.
        case table
        /// One JSON object on one line, for a harness.
        case json
    }

    public struct Phase: Sendable, Hashable, Codable {
        public let name: String
        public var count: Int
        public var totalNanoseconds: UInt64
        public var maximumNanoseconds: UInt64

        public var totalMilliseconds: Double { Double(totalNanoseconds) / 1_000_000 }
    }

    /// The report a harness reads: `{"timing": {"phases": [...]}}`.
    public struct Report: Sendable, Hashable, Codable {
        public struct Body: Sendable, Hashable, Codable {
            /// From process start to the first line of `main`, when the host can tell.
            public let processStartToMainNanoseconds: UInt64?
            /// From process start to the moment the report was built.
            public let processTotalNanoseconds: UInt64?
            public let phases: [Phase]
        }

        public let timing: Body
    }

    /// Phase names. A surface may add its own; these are the ones the Client records.
    public enum PhaseName {
        /// `DaemonLifecycle.ensure()` as a whole: registry, identity, health, and a start if needed.
        public static let ensure = "ensure"
        /// Registry and credential files plus the daemon process identity check.
        public static let registry = "ensure.registry"
        /// The `GET /health` round trip inside `ensure`.
        public static let health = "ensure.health"
        /// Building the authorised wire client for the endpoint.
        public static let makeClient = "makeClient"
        /// The operation itself, from the first byte sent to the decoded result.
        public static let operation = "operation"
    }

    /// The process-wide collector the Client reports to.
    public static let shared = TrailClientTiming(
        format: ProcessInfo.processInfo.environment["TRAIL_TIMING"].flatMap(TrailClientTiming.format(named:))
    )

    /// `1`, `true` and `table` are the table; `json` is one JSON line. Anything else is off.
    public static func format(named value: String) -> Format? {
        switch value.lowercased() {
        case "1", "true", "table": .table
        case "json": .json
        default: nil
        }
    }

    private struct State: Sendable {
        var format: Format?
        var order: [String] = []
        var phases: [String: Phase] = [:]
        var processStartToMainNanoseconds: UInt64?
    }

    private let enabled: Atomic<Bool>
    private let state: Mutex<State>

    public init(format: Format?) {
        enabled = Atomic(format != nil)
        state = Mutex(State(format: format))
    }

    public var isEnabled: Bool { enabled.load(ordering: .relaxed) }

    public var format: Format? { state.withLock { $0.format } }

    /// Turns the collector on for the rest of the process.
    public func enable(_ format: Format) {
        state.withLock { $0.format = format }
        enabled.store(true, ordering: .relaxed)
    }

    public func record(_ name: String, nanoseconds: UInt64) {
        guard isEnabled else { return }
        state.withLock { state in
            var phase = state.phases[name] ?? {
                state.order.append(name)
                return Phase(name: name, count: 0, totalNanoseconds: 0, maximumNanoseconds: 0)
            }()
            phase.count += 1
            phase.totalNanoseconds += nanoseconds
            phase.maximumNanoseconds = max(phase.maximumNanoseconds, nanoseconds)
            state.phases[name] = phase
        }
    }

    /// Records one pass of a phase that began at `start`, for code with early exits.
    public func record(_ name: String, since start: ContinuousClock.Instant) {
        guard isEnabled else { return }
        record(name, nanoseconds: Self.nanoseconds(since: start))
    }

    /// Runs `body` as one pass of the phase. The time is recorded whether it returns or throws.
    public func measure<Value>(
        _ name: String,
        isolation: isolated (any Actor)? = #isolation,
        _ body: () async throws -> Value
    ) async rethrows -> Value {
        guard isEnabled else { return try await body() }
        let start = ContinuousClock.now
        defer { record(name, nanoseconds: Self.nanoseconds(since: start)) }
        return try await body()
    }

    /// The synchronous twin of `measure`, for a phase that never suspends.
    public func measureSynchronously<Value>(
        _ name: String,
        _ body: () throws -> Value
    ) rethrows -> Value {
        guard isEnabled else { return try body() }
        let start = ContinuousClock.now
        defer { record(name, nanoseconds: Self.nanoseconds(since: start)) }
        return try body()
    }

    /// Called first thing in `main`: how long the process took to get there.
    public func markMainEntered() {
        guard isEnabled else { return }
        let elapsed = Self.nanosecondsSinceProcessStart()
        state.withLock { $0.processStartToMainNanoseconds = elapsed }
    }

    public func phases() -> [Phase] {
        state.withLock { state in state.order.compactMap { state.phases[$0] } }
    }

    public func report() -> Report {
        let (phases, toMain) = state.withLock { state in
            (state.order.compactMap { state.phases[$0] }, state.processStartToMainNanoseconds)
        }
        return Report(
            timing: .init(
                processStartToMainNanoseconds: toMain,
                processTotalNanoseconds: Self.nanosecondsSinceProcessStart(),
                phases: phases
            )
        )
    }

    /// The report in the collector's format, or `nil` when it is off.
    public func renderedReport() -> String? {
        guard let format else { return nil }
        let report = report()
        switch format {
        case .json:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            do {
                return String(decoding: try encoder.encode(report), as: UTF8.self)
            } catch {
                // Only integers and strings are encoded, so this cannot fail; say so if it does.
                return #"{"timing":{"error":"\#(String(describing: error))"}}"#
            }
        case .table:
            return Self.table(report)
        }
    }

    static func table(_ report: Report) -> String {
        var rows: [(String, String, String)] = []
        if let toMain = report.timing.processStartToMainNanoseconds {
            rows.append(("process start → main", milliseconds(toMain), ""))
        }
        for phase in report.timing.phases {
            rows.append((
                phase.name,
                milliseconds(phase.totalNanoseconds),
                phase.count > 1 ? "×\(phase.count)" : ""
            ))
        }
        if let total = report.timing.processTotalNanoseconds {
            rows.append(("process total", milliseconds(total), ""))
        }
        let nameWidth = rows.map(\.0.count).max() ?? 0
        let valueWidth = rows.map(\.1.count).max() ?? 0
        return rows.map { name, value, count in
            let line = name.padding(toLength: nameWidth, withPad: " ", startingAt: 0)
                + "  " + String(repeating: " ", count: valueWidth - value.count) + value + " ms"
            return count.isEmpty ? line : line + "  " + count
        }.joined(separator: "\n")
    }

    private static func milliseconds(_ nanoseconds: UInt64) -> String {
        String(format: "%.1f", Double(nanoseconds) / 1_000_000)
    }

    private static func nanoseconds(since start: ContinuousClock.Instant) -> UInt64 {
        let (seconds, attoseconds) = (ContinuousClock.now - start).components
        let total = seconds * 1_000_000_000 + attoseconds / 1_000_000_000
        return total > 0 ? UInt64(total) : 0
    }

    /// Wall time since the kernel started this process, or `nil` where the host cannot say.
    static func nanosecondsSinceProcessStart() -> UInt64? {
        #if canImport(Darwin)
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&name, UInt32(name.count), &info, &size, nil, 0) == 0, size > 0 else {
            return nil
        }
        let started = info.kp_proc.p_starttime
        var now = timeval()
        guard gettimeofday(&now, nil) == 0 else { return nil }
        let microseconds =
            (Int64(now.tv_sec) - Int64(started.tv_sec)) * 1_000_000
            + (Int64(now.tv_usec) - Int64(started.tv_usec))
        return microseconds > 0 ? UInt64(microseconds) * 1_000 : 0
        #else
        return nil
        #endif
    }
}
