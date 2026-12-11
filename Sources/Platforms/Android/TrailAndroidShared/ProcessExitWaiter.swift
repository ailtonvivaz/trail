import Dispatch
import Foundation

/// Waits for a host process to exit through the kernel's process event (`EVFILT_PROC`,
/// `NOTE_EXIT`) instead of polling for it. Off the Mac libdispatch has no process source: there
/// the latch checks the process every 100 ms until the timeout.
package enum ProcessExitWaiter {
    /// `true` when `pid` exited (or was already gone), `false` on timeout or cancellation.
    package static func waitForExit(of pid: pid_t, timeoutNanoseconds: UInt64) async -> Bool {
        guard isAlive(pid) else { return true }
        let latch = ExitLatch()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                latch.start(pid: pid, timeoutNanoseconds: timeoutNanoseconds, continuation: continuation)
            }
        } onCancel: {
            latch.finish(false)
        }
    }

    static func isAlive(_ pid: pid_t) -> Bool {
        guard kill(pid, 0) == 0 || errno == EPERM else { return false }
        return !isZombie(pid)
    }

    /// A child that exited but that its parent has not reaped yet still answers `kill(pid, 0)`; it
    /// has exited all the same. Read from Linux's `/proc` (absent on the Mac, where the process
    /// event reports the exit itself).
    private static func isZombie(_ pid: pid_t) -> Bool {
        guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
              let commandEnd = stat.lastIndex(of: ")")
        else { return false }
        return stat[stat.index(after: commandEnd)...].split(separator: " ").first == "Z"
    }
}

/// Resumes its continuation exactly once: on the process event, on the timeout, or on cancellation.
private final class ExitLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var continuation: CheckedContinuation<Bool, Never>?
    private var source: (any DispatchSourceProtocol)?
    private var timer: DispatchSourceTimer?

    func start(
        pid: pid_t,
        timeoutNanoseconds: UInt64,
        continuation: CheckedContinuation<Bool, Never>
    ) {
        // Sources are created, activated and stored under the lock, only when not yet finished:
        // `finish` can then never cancel a source that was not resumed (libdispatch aborts on
        // releasing an inactive source), and a cancelled task never creates any.
        let cancelledBeforeStart = lock.withLock { () -> Bool in
            if finished { return true }
            #if canImport(Darwin)
                let source = DispatchSource.makeProcessSource(
                    identifier: pid,
                    eventMask: .exit,
                    queue: .global()
                )
                source.setEventHandler { [self] in finish(true) }
            #else
                let source = DispatchSource.makeTimerSource(queue: .global())
                source.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
                source.setEventHandler { [self] in if !ProcessExitWaiter.isAlive(pid) { finish(true) } }
            #endif
            let timer = DispatchSource.makeTimerSource(queue: .global())
            timer.schedule(deadline: .now() + .nanoseconds(Int(min(timeoutNanoseconds, UInt64(Int.max / 2)))))
            timer.setEventHandler { [self] in finish(false) }
            source.resume()
            timer.resume()
            self.continuation = continuation
            self.source = source
            self.timer = timer
            return false
        }
        if cancelledBeforeStart {
            continuation.resume(returning: false)
            return
        }
        // The process may have exited between the caller's check and the registration.
        if !ProcessExitWaiter.isAlive(pid) { finish(true) }
    }

    func finish(_ exited: Bool) {
        let (continuation, source, timer) = lock.withLock {
            () -> (CheckedContinuation<Bool, Never>?, (any DispatchSourceProtocol)?, DispatchSourceTimer?) in
            guard !finished else { return (nil, nil, nil) }
            finished = true
            defer {
                self.continuation = nil
                self.source = nil
                self.timer = nil
            }
            return (self.continuation, self.source, self.timer)
        }
        source?.cancel()
        timer?.cancel()
        continuation?.resume(returning: exited)
    }
}
