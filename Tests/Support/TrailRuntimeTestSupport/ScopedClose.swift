import TrailRuntime

/// Runs `body` and then `close`, on every exit path, including when `body` throws.
///
/// `SessionHandle`, `ScreenStream` and the daemon/client locks assert in `deinit` that they were
/// closed or released. That assertion is the ownership contract failing loudly on purpose. A test
/// that closes on its last line leaks the resource when anything throws earlier, and in a Debug
/// build the assertion traps the whole test process: every test in the bundle disappears with
/// `unexpected signal code 5` instead of one test failing.
///
/// `close()` is `async`, so a plain `defer` cannot run it. Tests open such resources through a
/// scoped entry point built on this function. `body` returns `Void` on purpose: a generic result
/// makes Swift infer the closure as non-throwing when its only `try` sits inside `#expect`.
public func closingOnExit(
    _ close: () async -> Void,
    _ body: () async throws -> Void,
) async throws {
    do {
        try await body()
    } catch {
        await close()
        throw error
    }
    await close()
}

public extension RuntimeCoordinator {
    /// Opens a Session for `body` and closes its handle on every exit path.
    ///
    /// Unlike production `withSession(deviceID:owner:operation:)`, the body gets the `SessionHandle`
    /// itself, so a test can close it early on purpose or read lease details.
    ///
    /// Closing is idempotent, so a test that closes early on purpose (to prove a stale lease) can
    /// still call `handle.close()` inside `body`.
    func withSessionHandle(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        _ body: (SessionHandle) async throws -> Void,
    ) async throws {
        let handle = try await openSession(deviceID: deviceID, owner: owner)
        try await closingOnExit(handle.close) { try await body(handle) }
    }
}
