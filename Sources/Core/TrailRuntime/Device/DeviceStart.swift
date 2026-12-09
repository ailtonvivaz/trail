public struct DeviceStartResult: Sendable, Hashable {
    public let device: DeviceDescriptor
    public let alreadyStarted: Bool

    public init(device: DeviceDescriptor, alreadyStarted: Bool) {
        self.device = device
        self.alreadyStarted = alreadyStarted
    }
}

public struct DeviceStopResult: Sendable, Hashable {
    public let device: DeviceDescriptor
    public let alreadyStopped: Bool

    public init(device: DeviceDescriptor, alreadyStopped: Bool) {
        self.device = device
        self.alreadyStopped = alreadyStopped
    }
}

/// A virtual device removed from the host by its adapter.
public struct DeviceDeleteResult: Sendable, Hashable {
    public let deviceID: DeviceID
    /// True when the device was started and had to be stopped before it was deleted.
    public let wasRunning: Bool

    public init(deviceID: DeviceID, wasRunning: Bool) {
        self.deviceID = deviceID
        self.wasRunning = wasRunning
    }
}

/// A device restarted by its adapter: the guest boots again, so every Session generation from the
/// previous boot is gone and `device.bootIdentity` names the new boot.
public struct DeviceRestartResult: Sendable, Hashable {
    public let device: DeviceDescriptor
    /// True when the device was stopped before the restart: it was only started, not rebooted.
    public let wasStopped: Bool

    public init(device: DeviceDescriptor, wasStopped: Bool) {
        self.device = device
        self.wasStopped = wasStopped
    }
}

actor DeviceLifecycleCoordinator {
    private enum OperationKind: Sendable, Equatable {
        case start
        case stop
        case restart
        case delete
    }

    private enum OperationResult: Sendable {
        case started(DeviceStartResult)
        case stopped(DeviceStopResult)
        case restarted(DeviceRestartResult)
        case deleted(DeviceDeleteResult)
    }

    private struct InFlight: Sendable {
        let identifier: UInt64
        let kind: OperationKind
        let task: Task<OperationResult, Error>
    }

    private var nextIdentifier: UInt64 = 0
    private var inFlight: [DeviceID: InFlight] = [:]

    func start(
        deviceID: DeviceID,
        operation: @escaping @Sendable () async throws -> DeviceStartResult
    ) async throws -> DeviceStartResult {
        let result = try await perform(deviceID: deviceID, kind: .start) {
            .started(try await operation())
        }
        guard case let .started(started) = result else {
            preconditionFailure("Device lifecycle coordinator returned a mismatched result.")
        }
        return started
    }

    func stop(
        deviceID: DeviceID,
        operation: @escaping @Sendable () async throws -> DeviceStopResult
    ) async throws -> DeviceStopResult {
        let result = try await perform(deviceID: deviceID, kind: .stop) {
            .stopped(try await operation())
        }
        guard case let .stopped(stopped) = result else {
            preconditionFailure("Device lifecycle coordinator returned a mismatched result.")
        }
        return stopped
    }

    func restart(
        deviceID: DeviceID,
        operation: @escaping @Sendable () async throws -> DeviceRestartResult
    ) async throws -> DeviceRestartResult {
        let result = try await perform(deviceID: deviceID, kind: .restart) {
            .restarted(try await operation())
        }
        guard case let .restarted(restarted) = result else {
            preconditionFailure("Device lifecycle coordinator returned a mismatched result.")
        }
        return restarted
    }

    func delete(
        deviceID: DeviceID,
        operation: @escaping @Sendable () async throws -> DeviceDeleteResult
    ) async throws -> DeviceDeleteResult {
        let result = try await perform(deviceID: deviceID, kind: .delete) {
            .deleted(try await operation())
        }
        guard case let .deleted(deleted) = result else {
            preconditionFailure("Device lifecycle coordinator returned a mismatched result.")
        }
        return deleted
    }

    private func perform(
        deviceID: DeviceID,
        kind: OperationKind,
        operation: @escaping @Sendable () async throws -> OperationResult
    ) async throws -> OperationResult {
        while let existing = inFlight[deviceID] {
            if existing.kind == kind {
                let result = try await existing.task.value
                try Task.checkCancellation()
                return result
            }

            _ = await existing.task.result
            if inFlight[deviceID]?.identifier == existing.identifier {
                inFlight[deviceID] = nil
            }
            try Task.checkCancellation()
        }

        nextIdentifier &+= 1
        let identifier = nextIdentifier
        let task = Task { try await operation() }
        inFlight[deviceID] = InFlight(identifier: identifier, kind: kind, task: task)

        let result = await task.result
        if inFlight[deviceID]?.identifier == identifier {
            inFlight[deviceID] = nil
        }
        try Task.checkCancellation()
        return try result.get()
    }
}
