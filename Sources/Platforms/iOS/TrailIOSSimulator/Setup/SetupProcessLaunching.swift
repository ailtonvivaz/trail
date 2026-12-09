import Darwin
import Foundation
import Synchronization

/// One long-running tool to spawn in its own process group (`xcodebuild -downloadPlatform`).
public struct SetupProcessSpec: Sendable, Hashable {
    public var executable: String
    public var arguments: [String]
    /// Added to (overriding) the daemon's own environment.
    public var environment: [String: String]

    public init(executable: String, arguments: [String], environment: [String: String] = [:]) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
    }
}

public struct SetupProcessChunk: Sendable, Hashable {
    public enum Stream: Sendable, Hashable {
        case standardOutput
        case standardError
    }

    public var stream: Stream
    public var data: Data

    public init(stream: Stream, data: Data) {
        self.stream = stream
        self.data = data
    }
}

public enum SetupProcessExit: Sendable, Hashable {
    case exited(Int32)
    case signaled(Int32)
}

/// A running process. `output` finishes when the process closed both streams (or shortly after
/// it exited); `waitForExit` answers once, then keeps answering the same value.
public protocol SetupProcessHandle: Sendable {
    var output: AsyncStream<SetupProcessChunk> { get }
    /// Signals every process of the child's group, while the child lives.
    func signalGroup(_ signal: Int32)
    func waitForExit() async -> SetupProcessExit
}

public struct SetupProcessLaunchError: Error, Sendable, Hashable {
    public var executable: String
    public var errnoValue: Int32

    public init(executable: String, errnoValue: Int32) {
        self.executable = executable
        self.errnoValue = errnoValue
    }
}

/// The seam setup spawns long-running tools through; tests inject a scripted fake.
public protocol SetupProcessLaunching: Sendable {
    func launch(_ spec: SetupProcessSpec) throws -> any SetupProcessHandle
}

/// `posix_spawn` with `POSIX_SPAWN_SETPGROUP`: the child leads its own group, so a signal sent to
/// the group reaches everything `xcodebuild` started, and nothing of the daemon's.
public struct PosixSetupProcessLauncher: SetupProcessLaunching {
    public init() {}

    public func launch(_ spec: SetupProcessSpec) throws -> any SetupProcessHandle {
        var outPipe: [Int32] = [0, 0]
        var errPipe: [Int32] = [0, 0]
        guard pipe(&outPipe) == 0 else {
            throw SetupProcessLaunchError(executable: spec.executable, errnoValue: errno)
        }
        guard pipe(&errPipe) == 0 else {
            let code = errno
            close(outPipe[0]); close(outPipe[1])
            throw SetupProcessLaunchError(executable: spec.executable, errnoValue: code)
        }
        for descriptor in outPipe + errPipe {
            _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, outPipe[1], 1)
        posix_spawn_file_actions_adddup2(&actions, errPipe[1], 2)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attributes, 0)

        var environment = ProcessInfo.processInfo.environment
        for (key, value) in spec.environment { environment[key] = value }
        let argv: [UnsafeMutablePointer<CChar>?] =
            ([spec.executable] + spec.arguments).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] =
            environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for pointer in argv { free(pointer) }
            for pointer in envp { free(pointer) }
        }

        var pid: pid_t = 0
        let status = posix_spawnp(&pid, spec.executable, &actions, &attributes, argv, envp)
        close(outPipe[1])
        close(errPipe[1])
        guard status == 0 else {
            close(outPipe[0]); close(errPipe[0])
            throw SetupProcessLaunchError(executable: spec.executable, errnoValue: status)
        }
        return PosixSetupProcess(pid: pid, outputDescriptor: outPipe[0], errorDescriptor: errPipe[0])
    }
}

private final class PosixSetupProcess: SetupProcessHandle, @unchecked Sendable {
    private struct State {
        var exit: SetupProcessExit?
        var waiters: [CheckedContinuation<SetupProcessExit, Never>] = []
        var openStreams = 2
    }

    /// After the child exits, a grandchild that kept a pipe open must not hold the output
    /// stream open forever.
    private static let outputGraceSeconds: Double = 1

    let output: AsyncStream<SetupProcessChunk>
    private let pid: pid_t
    private let state = Mutex(State())
    private let continuation: AsyncStream<SetupProcessChunk>.Continuation
    private let handles: [FileHandle]

    init(pid: pid_t, outputDescriptor: Int32, errorDescriptor: Int32) {
        self.pid = pid
        let (stream, continuation) = AsyncStream<SetupProcessChunk>.makeStream(bufferingPolicy: .unbounded)
        output = stream
        self.continuation = continuation
        let outHandle = FileHandle(fileDescriptor: outputDescriptor, closeOnDealloc: true)
        let errHandle = FileHandle(fileDescriptor: errorDescriptor, closeOnDealloc: true)
        handles = [outHandle, errHandle]
        Self.read(outHandle, as: .standardOutput, into: continuation) { [weak self] in self?.streamEnded() }
        Self.read(errHandle, as: .standardError, into: continuation) { [weak self] in self?.streamEnded() }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var status: Int32 = 0
            var result: pid_t
            repeat { result = waitpid(pid, &status, 0) } while result == -1 && errno == EINTR
            self?.reaped(status: result == -1 ? 255 << 8 : status)
        }
    }

    private static func read(
        _ handle: FileHandle,
        as stream: SetupProcessChunk.Stream,
        into continuation: AsyncStream<SetupProcessChunk>.Continuation,
        onEnd: @escaping @Sendable () -> Void
    ) {
        handle.readabilityHandler = { readable in
            let data = readable.availableData
            if data.isEmpty {
                readable.readabilityHandler = nil
                onEnd()
            } else {
                continuation.yield(SetupProcessChunk(stream: stream, data: data))
            }
        }
    }

    private func streamEnded() {
        let finished = state.withLock { state -> Bool in
            state.openStreams -= 1
            return state.openStreams == 0
        }
        if finished { continuation.finish() }
    }

    private func reaped(status: Int32) {
        let exit: SetupProcessExit
        if status & 0x7f == 0 {
            exit = .exited((status >> 8) & 0xff)
        } else {
            exit = .signaled(status & 0x7f)
        }
        let waiters = state.withLock { state -> [CheckedContinuation<SetupProcessExit, Never>] in
            state.exit = exit
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume(returning: exit) }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.outputGraceSeconds) { [weak self] in
            guard let self else { return }
            for handle in handles { handle.readabilityHandler = nil }
            continuation.finish()
        }
    }

    func signalGroup(_ signal: Int32) {
        let alive = state.withLock { $0.exit == nil }
        guard alive else { return }
        // The child leads its own group (pgid == pid), so the negative pid is the whole group.
        if kill(-pid, signal) != 0 {
            IOSSimulatorLog.runtime.debug(
                "Signalling the setup process group failed: errno \(errno, privacy: .public)"
            )
        }
    }

    func waitForExit() async -> SetupProcessExit {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> SetupProcessExit? in
                if let exit = state.exit { return exit }
                state.waiters.append(continuation)
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}
