#if canImport(Darwin)
import Darwin
import Dispatch
import Foundation
import Synchronization
import Testing
import TrailRuntimeTestSupport
import TrailTools

/// The children here are spawned with `posix_spawn` and collected with `waitpid`, never through
/// Foundation's `Process`: when the watcher's process source handles an exit (and cancels itself)
/// before Foundation's own monitor of the same pid, `Process.waitUntilExit()` never returns
/// (reproduced).
@Suite("Process exit watcher", .timeLimit(.minutes(1)))
struct ProcessExitWatcherTests {
    /// How long a test watches for a signal that must not come. The kernel reports an exit to a
    /// process source within microseconds; the window only covers scheduling under a loaded machine.
    private static let quietWindow: Duration = .milliseconds(200)

    @Test("A watched process exiting signals")
    func exitSignals() async throws {
        let child = try Child.sleeper()
        try await closingOnExit(child.reap) {
            let watcher = ProcessExitWatcher(label: "test.exit")
            let counter = Counter(watcher.changes())
            watcher.watch([child.pid])
            #expect(watcher.watchedProcessIDs == [child.pid])
            try await Task.sleep(for: Self.quietWindow)
            #expect(counter.count == 0)
            child.terminate()
            #expect(await counter.waitForCount(1))
            #expect(watcher.watchedProcessIDs.isEmpty)
        }
    }

    @Test("Replacing the set drops the old pid and watches the new one")
    func replacement() async throws {
        let first = try Child.sleeper()
        let second = try Child.sleeper()
        try await closingOnExit({ await first.reap(); await second.reap() }) {
            let watcher = ProcessExitWatcher(label: "test.replace")
            let counter = Counter(watcher.changes())
            watcher.watch([first.pid])
            watcher.watch([second.pid])
            #expect(watcher.watchedProcessIDs == [second.pid])
            // The dropped process is no longer watched: its exit does not signal. Collected first,
            // so its exit has certainly happened before the quiet window starts.
            await first.reap()
            try await Task.sleep(for: Self.quietWindow)
            #expect(counter.count == 0)
            second.terminate()
            #expect(await counter.waitForCount(1))
        }
    }

    @Test("A pid already gone signals at once and is not kept")
    func alreadyGone() async throws {
        let child = try Child.sleeper()
        await child.reap()
        let watcher = ProcessExitWatcher(label: "test.gone")
        let counter = Counter(watcher.changes())
        watcher.watch([child.pid])
        #expect(await counter.waitForCount(1))
        #expect(watcher.watchedProcessIDs.isEmpty)
    }
}

/// A `/bin/sleep 30` child, collected exactly once: a second `kill` after collection could hit
/// another process that reused the pid.
private final class Child: Sendable {
    let pid: pid_t
    private let reaped = Mutex(false)

    private init(pid: pid_t) { self.pid = pid }

    static func sleeper() throws -> Child {
        var pid: pid_t = 0
        var argv: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sleep"), strdup("30"), nil]
        defer { for argument in argv { free(argument) } }
        // Default dispositions and an empty mask, as Foundation's Process gives a child: the test
        // process may ignore or block SIGTERM, and a child inheriting that would never exit.
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var all = sigset_t()
        var none = sigset_t()
        sigfillset(&all)
        sigemptyset(&none)
        posix_spawnattr_setsigdefault(&attributes, &all)
        posix_spawnattr_setsigmask(&attributes, &none)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        let status = posix_spawn(&pid, "/bin/sleep", nil, &attributes, &argv, environ)
        guard status == 0 else { throw POSIXError(POSIXErrorCode(rawValue: status) ?? .EIO) }
        return Child(pid: pid)
    }

    /// Asks the child to exit; it stays ours (a zombie) until `reap`.
    func terminate() {
        // Under the lock: a concurrent `reap` cannot collect the child (and free its pid) between
        // the check and the signal.
        reaped.withLock { done in
            if !done { kill(pid, SIGTERM) }
        }
    }

    /// Kills the child if it still runs and collects it, off the cooperative pool; later calls do
    /// nothing.
    func reap() async {
        let first = reaped.withLock { done -> Bool in
            defer { done = true }
            return !done
        }
        guard first else { return }
        let pid = pid
        kill(pid, SIGKILL)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                var status: Int32 = 0
                while waitpid(pid, &status, 0) == -1, errno == EINTR {}
                continuation.resume()
            }
        }
    }
}

private final class Counter: Sendable {
    private final class Tally: Sendable {
        let value = Mutex(0)
    }

    private let tally = Tally()
    private let consumer: Task<Void, Never>

    init(_ stream: AsyncStream<Void>) {
        let tally = tally
        consumer = Task {
            for await _ in stream { tally.value.withLock { $0 += 1 } }
        }
    }

    deinit { consumer.cancel() }

    var count: Int { tally.value.withLock { $0 } }

    func waitForCount(_ target: Int, within: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + within
        while ContinuousClock.now < deadline {
            if count >= target { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
}
#endif
