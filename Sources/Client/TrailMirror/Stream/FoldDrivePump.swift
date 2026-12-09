import TrailLogging
import Foundation
import TrailClient

/// Sends live fold drives (hinge slider, rotate buttons) over the stream channel with one in
/// flight: a newer hinge value replaces a queued one (latest wins), so a fast drag never builds
/// a backlog; an orientation is never dropped.
@MainActor
public final class FoldDrivePump {
    public typealias Sender = @Sendable (ScreenStreamCommand) async throws -> Void

    private let sender: Sender
    private let onIdle: @MainActor () -> Void
    private let onFailure: @MainActor (ScreenStreamCommand, any Error) -> Void
    private var pendingHinge: Double?
    private var pendingOrientations: [DevicePhysicalOrientation] = []
    private var drainTask: Task<Void, Never>?

    /// `onFailure` hears each command the device refused, so an optimistic turn can go back.
    public init(
        sender: @escaping Sender,
        onIdle: @escaping @MainActor () -> Void,
        onFailure: @escaping @MainActor (ScreenStreamCommand, any Error) -> Void = { _, _ in }
    ) {
        self.sender = sender
        self.onIdle = onIdle
        self.onFailure = onFailure
    }

    public var isActive: Bool { drainTask != nil }
    var hasQueuedOrientation: Bool { !pendingOrientations.isEmpty }

    public func hinge(_ degrees: Double) {
        pendingHinge = min(max(degrees, 0), 180)
        scheduleDrain()
    }

    public func orientation(_ orientation: DevicePhysicalOrientation) {
        pendingOrientations.append(orientation)
        scheduleDrain()
    }

    public func cancel() {
        pendingHinge = nil
        pendingOrientations.removeAll()
        drainTask?.cancel()
        drainTask = nil
    }

    private func scheduleDrain() {
        guard drainTask == nil else { return }
        drainTask = Task { [weak self] in
            await self?.drain()
        }
    }

    private func drain() async {
        while !Task.isCancelled, let command = nextCommand() {
            do {
                try await sender(command)
            } catch is CancellationError {
                MirrorLog.input.debug("Fold drive cancelled")
                break
            } catch {
                MirrorLog.input.error(
                    "Fold drive failed code=\(error: error)"
                )
                onFailure(command, error)
            }
        }
        drainTask = nil
        onIdle()
    }

    private func nextCommand() -> ScreenStreamCommand? {
        if !pendingOrientations.isEmpty {
            return .orientation(pendingOrientations.removeFirst())
        }
        if let degrees = pendingHinge {
            pendingHinge = nil
            return .hinge(degrees: degrees)
        }
        return nil
    }
}
