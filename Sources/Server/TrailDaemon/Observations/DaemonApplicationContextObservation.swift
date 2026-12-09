import TrailRuntime

struct DaemonApplicationContextObservation: Sendable {
    let initial: DaemonApplicationContextResult
    let updates: AsyncStream<DaemonApplicationContextResult>
    private let closeOperation: @Sendable () async -> Void

    init(
        initial: DaemonApplicationContextResult,
        updates: AsyncStream<DaemonApplicationContextResult>,
        close: @escaping @Sendable () async -> Void
    ) {
        self.initial = initial
        self.updates = updates
        closeOperation = close
    }

    func close() async {
        await closeOperation()
    }
}

extension DaemonRuntimeService {
    func openApplicationContextObservation(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> DaemonApplicationContextObservation {
        let opened = try await openSession(deviceID: deviceID, owner: owner)
        do {
            let source = try await opened.handle.access.observeApplicationContext()
            let initialSnapshot = try await opened.handle.access.applicationContextSnapshot()
            let initial = DaemonApplicationContextResult(
                deviceID: opened.handle.access.deviceID,
                sessionID: opened.handle.access.sessionID,
                sessionGeneration: opened.handle.access.generation,
                snapshot: initialSnapshot
            )
            let (updates, continuation) = AsyncStream<DaemonApplicationContextResult>.makeStream(
                bufferingPolicy: .bufferingNewest(1)
            )
            let task = Task {
                defer { continuation.finish() }
                var previous = initialSnapshot
                for await snapshot in source {
                    try Task.checkCancellation()
                    guard snapshot != previous else { continue }
                    previous = snapshot
                    if case .terminated = continuation.yield(.init(
                        deviceID: opened.handle.access.deviceID,
                        sessionID: opened.handle.access.sessionID,
                        sessionGeneration: opened.handle.access.generation,
                        snapshot: snapshot
                    )) {
                        break
                    }
                }
                await opened.handle.close()
            }
            return DaemonApplicationContextObservation(
                initial: initial,
                updates: updates,
                close: {
                    task.cancel()
                    _ = await task.result
                    await opened.handle.close()
                }
            )
        } catch {
            await opened.handle.close()
            throw error
        }
    }
}
