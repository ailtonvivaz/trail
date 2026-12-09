import Foundation

/// What a long Trail operation is doing now, for whoever shows it: the CLI's spinner, the MCP
/// server's `notifications/progress`, the Desktop. One source, so every surface says the same.
public struct TrailProgressUpdate: Sendable, Equatable {
    /// The current stage in plain words ("Starting the device", "Installing the app").
    public let stage: String
    /// Seconds since the operation began; strictly increasing across updates.
    public let elapsedSeconds: Double
    /// When the stage has a known bound (a wait's timeout), the elapsed seconds at which it ends.
    public let totalSeconds: Double?

    public init(stage: String, elapsedSeconds: Double, totalSeconds: Double? = nil) {
        self.stage = stage
        self.elapsedSeconds = elapsedSeconds
        self.totalSeconds = totalSeconds
    }
}

/// Receives the stages of one operation and repeats the current one on a heartbeat, so a caller
/// that only waits (an agent behind an idle timeout) sees the operation is alive.
public actor TrailProgressReporter {
    public typealias Emit = @Sendable (TrailProgressUpdate) async -> Void

    private struct Stage {
        let stage: String
        let totalSeconds: Double?
    }

    private let emit: Emit
    private let heartbeat: Duration
    private let clock = ContinuousClock()
    private let startedAt: ContinuousClock.Instant
    private var stages: [Stage] = []
    private var lastElapsed: Double = -1
    private var ticker: Task<Void, Never>?

    public init(heartbeat: Duration = .seconds(5), emit: @escaping Emit) {
        self.emit = emit
        self.heartbeat = heartbeat
        startedAt = clock.now
    }

    func push(_ stage: String, totalSeconds: Double?) async {
        let elapsed = elapsedNow()
        stages.append(Stage(stage: stage, totalSeconds: totalSeconds.map { elapsed + $0 }))
        startHeartbeatIfNeeded()
        await send()
    }

    func pop() async {
        guard !stages.isEmpty else { return }
        stages.removeLast()
        if stages.isEmpty {
            ticker?.cancel()
            ticker = nil
        } else {
            await send()
        }
    }

    func rename(_ stage: String) async {
        guard let current = stages.last, current.stage != stage else { return }
        stages[stages.count - 1] = Stage(stage: stage, totalSeconds: current.totalSeconds)
        await send()
    }

    func beat() async {
        guard !stages.isEmpty else { return }
        await send()
    }

    private func send() async {
        guard let current = stages.last else { return }
        // Progress must grow on every notification, even two in the same instant.
        let elapsed = max(elapsedNow(), lastElapsed + 0.001)
        lastElapsed = elapsed
        let total = current.totalSeconds.map { max($0, elapsed) }
        await emit(TrailProgressUpdate(stage: current.stage, elapsedSeconds: elapsed, totalSeconds: total))
    }

    private func elapsedNow() -> Double {
        let duration = startedAt.duration(to: clock.now)
        let (seconds, attoseconds) = duration.components
        return Double(seconds) + Double(attoseconds) / 1e18
    }

    private func startHeartbeatIfNeeded() {
        guard ticker == nil else { return }
        let heartbeat = self.heartbeat
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: heartbeat)
                } catch {
                    return
                }
                await self?.beat()
            }
        }
    }
}

/// The progress of the operation running in this task, if anyone asked for it.
public enum TrailProgress {
    @TaskLocal public static var reporter: TrailProgressReporter?

    /// Runs `operation` with `reporter` receiving its stages, starting with `stage`.
    public static func reporting<Value>(
        to reporter: TrailProgressReporter,
        stage: String,
        _ operation: () async throws -> Value
    ) async rethrows -> Value {
        try await $reporter.withValue(reporter) {
            try await self.stage(stage, operation)
        }
    }

    /// Runs `operation` as a stage of the current operation. Without a reporter it only runs it.
    public static func stage<Value>(
        _ stage: String,
        totalSeconds: Double? = nil,
        _ operation: () async throws -> Value
    ) async rethrows -> Value {
        guard let reporter else { return try await operation() }
        await reporter.push(stage, totalSeconds: totalSeconds)
        do {
            let value = try await operation()
            await reporter.pop()
            return value
        } catch {
            await reporter.pop()
            throw error
        }
    }

    /// Renames the current stage (a phase the daemon reported inside it).
    public static func note(_ stage: String) async {
        await reporter?.rename(stage)
    }
}
