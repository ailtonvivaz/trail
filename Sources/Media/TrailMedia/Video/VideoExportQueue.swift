import Dispatch
import Foundation
import Synchronization

/// Where video exports run: a few at a time, each on a thread of its own; the others wait in line.
///
/// AVFoundation's readers hold the thread that asks for the next picture until it is decoded, and a
/// reader takes more threads of the process for its own work. As many exports at once as the Mac has
/// cores would hold all of Swift's shared threads, and some dozens all that the system gives the
/// process: either way nothing in it would run again, the exports included.
public enum VideoExportQueue {
    static let limit = 4
    private static let slots = VideoExportSlots(limit)

    /// Runs `export`, and every nonisolated function it calls, on its own thread once its turn comes.
    /// Cancelled while it waits, it leaves the line and throws `CancellationError`.
    public static func run<Value: Sendable>(_ export: @Sendable () async throws -> Value) async throws -> Value {
        try await run(in: slots, export)
    }

    static func run<Value: Sendable>(
        in slots: VideoExportSlots,
        _ export: @Sendable () async throws -> Value
    ) async throws -> Value {
        try await slots.take()
        defer { slots.give() }
        return try await withTaskExecutorPreference(VideoExportThread(), operation: export)
    }
}

/// A thread for one export: nobody else waits behind it while it is held.
private final class VideoExportThread: TaskExecutor {
    private let queue = DispatchQueue(label: "app.vivaz.trail.video-export", qos: .userInitiated)

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}

/// The exports that may run at once, and the line of those waiting, first come first served.
final class VideoExportSlots: Sendable {
    private struct State {
        var free: Int
        var line: [(id: UUID, turn: CheckedContinuation<Void, any Error>)] = []
    }

    private let state: Mutex<State>

    init(_ limit: Int) {
        state = Mutex(State(free: limit))
    }

    /// How many wait, for tests.
    var waiting: Int { state.withLock { $0.line.count } }

    func take() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (turn: CheckedContinuation<Void, any Error>) in
                let now = state.withLock { state -> Result<Void, any Error>? in
                    if Task.isCancelled { return .failure(CancellationError()) }
                    guard state.free == 0 else {
                        state.free -= 1
                        return .success(())
                    }
                    state.line.append((id, turn))
                    return nil
                }
                if let now { turn.resume(with: now) }
            }
        } onCancel: {
            let left = state.withLock { state in
                state.line.firstIndex { $0.id == id }.map { state.line.remove(at: $0).turn }
            }
            left?.resume(throwing: CancellationError())
        }
    }

    func give() {
        let next = state.withLock { state -> CheckedContinuation<Void, any Error>? in
            guard !state.line.isEmpty else {
                state.free += 1
                return nil
            }
            return state.line.removeFirst().turn
        }
        next?.resume()
    }
}
