import Foundation

/// Runs `operation` and gives up after `limit` with a `timeout` error carrying `reason`, so one read that
/// hangs cannot hold the caller. Portable (no Subprocess): the diagnostics export and the capture notes
/// share it on macOS and iOS alike.
func withTaskDeadline<Value: Sendable>(
    _ limit: Duration,
    reason: String,
    operation: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    try await withThrowingTaskGroup(of: Value.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(for: limit)
            throw TrailClientError(
                code: .timeout,
                message: "The daemon did not answer in time.",
                details: [.init(key: "reason", value: reason)]
            )
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { throw CancellationError() }
        return first
    }
}
