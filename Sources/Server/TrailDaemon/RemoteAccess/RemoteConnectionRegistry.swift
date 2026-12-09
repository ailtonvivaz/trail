import Foundation

/// The open WebSocket connections of each paired client on the remote listener, so revoking a
/// client closes its live streams at once instead of at their next reconnect.
actor RemoteConnectionRegistry {
    private var connections: [String: [UUID: Task<Void, any Error>]] = [:]
    /// Clients revoked while this listener runs. A connection whose caller was resolved just
    /// before its client was revoked registers after `disconnect` ran; this catches it.
    private var revoked: Set<String> = []

    /// Runs a remote client's connection so `disconnect(clientID:)` can end it; a connection
    /// without a paired client (or on loopback, without a registry) just runs.
    static func track(
        _ registry: RemoteConnectionRegistry?,
        caller: DaemonRemoteRequest.Caller?,
        _ body: @escaping @Sendable () async throws -> Void
    ) async throws {
        guard let registry, let clientID = caller?.client?.clientID else {
            try await body()
            return
        }
        let id = UUID()
        let task = Task { try await body() }
        await registry.add(clientID: clientID, id: id, task: task)
        defer { Task { await registry.remove(clientID: clientID, id: id) } }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func disconnect(clientID: String) {
        revoked.insert(clientID)
        guard let tasks = connections.removeValue(forKey: clientID) else { return }
        for task in tasks.values { task.cancel() }
    }

    func disconnectAll() {
        for tasks in connections.values { for task in tasks.values { task.cancel() } }
        connections = [:]
    }

    private func add(clientID: String, id: UUID, task: Task<Void, any Error>) {
        guard !revoked.contains(clientID) else {
            task.cancel()
            return
        }
        connections[clientID, default: [:]][id] = task
    }

    private func remove(clientID: String, id: UUID) {
        connections[clientID]?.removeValue(forKey: id)
        if connections[clientID]?.isEmpty == true { connections.removeValue(forKey: clientID) }
    }
}
