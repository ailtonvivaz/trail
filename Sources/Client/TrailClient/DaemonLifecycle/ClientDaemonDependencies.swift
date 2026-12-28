import Foundation
import TrailInstallation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import TrailLogging
#if canImport(Subprocess)
import Subprocess
#endif

protocol ClientDaemonClock: Sendable {
    func now() -> UInt64
    func sleep(untilMonotonicNanoseconds deadline: UInt64) async throws
}

struct ContinuousClientDaemonClock: ClientDaemonClock {
    private let clock: ContinuousClock
    private let origin: ContinuousClock.Instant

    init() {
        let clock = ContinuousClock()
        self.clock = clock
        self.origin = clock.now
    }

    func now() -> UInt64 {
        let components = origin.duration(to: clock.now).components
        guard components.seconds >= 0, components.attoseconds >= 0 else { return 0 }
        let seconds = UInt64(components.seconds)
        let nanoseconds = UInt64(components.attoseconds / 1_000_000_000)
        let (whole, multiplicationOverflow) = seconds.multipliedReportingOverflow(
            by: 1_000_000_000
        )
        guard !multiplicationOverflow else { return UInt64.max }
        let (result, additionOverflow) = whole.addingReportingOverflow(nanoseconds)
        return additionOverflow ? UInt64.max : result
    }

    func sleep(untilMonotonicNanoseconds deadline: UInt64) async throws {
        let current = now()
        guard deadline > current else { return }
        let remaining = min(deadline - current, UInt64(Int64.max))
        try await clock.sleep(for: .nanoseconds(Int64(remaining)))
    }
}

protocol ClientDaemonHealthChecking: Sendable {
    func health(
        endpoint: DaemonEndpoint,
        timeoutNanoseconds: UInt64
    ) async throws -> DaemonHealth
}

struct SystemClientDaemonHealthChecker: ClientDaemonHealthChecking {
    func health(
        endpoint: DaemonEndpoint,
        timeoutNanoseconds: UInt64
    ) async throws -> DaemonHealth {
#if os(Windows)
        throw TrailClientError(
            code: .hostTransportUnavailable,
            message: "The daemon host transport is unavailable on Windows in R1."
        )
#else
        guard timeoutNanoseconds > 0 else {
            throw TrailClientError(
                code: .timeout,
                message: "The daemon health deadline expired."
            )
        }
        let timeoutSeconds = max(0.001, Double(timeoutNanoseconds) / 1_000_000_000)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeoutSeconds
        configuration.timeoutIntervalForResource = timeoutSeconds
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        return try await OpenAPIWireClient(endpoint: endpoint, session: session).health()
#endif
    }
}

/// Retires a daemon from another build so the client can start its own.
protocol ClientDaemonReplacing: Sendable {
    /// The identity of the traild this client starts; `nil` when it cannot be read, in which case
    /// the running daemon is kept (the client could not start another anyway).
    func expectedBuildIdentity(configuredExecutable: URL?) -> String?
    func clientSide(configuredExecutable: URL?, buildIdentity: String?) -> DaemonCoexistence.Side
    /// Asks the daemon to shut down, as `trail daemon stop` does. Best effort: the caller waits
    /// for the process to go either way.
    func requestShutdown(endpoint: DaemonEndpoint, timeoutNanoseconds: UInt64) async throws
    /// Atomically close admission only if idle. A refusal leaves the daemon running.
    func requestRetirement(endpoint: DaemonEndpoint, timeoutNanoseconds: UInt64) async throws
    /// SIGTERM, for a daemon that did not go after being asked. The caller has just proved the
    /// process identity.
    func terminate(processID: Int32)
}

extension ClientDaemonReplacing {
    func clientSide(configuredExecutable: URL?, buildIdentity: String?) -> DaemonCoexistence.Side {
        .init(
            productVersion: .current,
            protocolMajor: TrailProtocolVersion.current.major,
            protocolMinor: TrailProtocolVersion.current.minor,
            buildIdentity: buildIdentity,
            executable: TrailExecutable.current?.path ?? configuredExecutable?.path
        )
    }
}

struct SystemClientDaemonReplacer: ClientDaemonReplacing {
    func expectedBuildIdentity(configuredExecutable: URL?) -> String? {
        TrailDaemonExecutable.resolve(configured: configuredExecutable)
            .flatMap(TrailBuildIdentity.of(executableAt:))
    }

    func requestShutdown(endpoint: DaemonEndpoint, timeoutNanoseconds: UInt64) async throws {
        try await requestStop(endpoint: endpoint, timeoutNanoseconds: timeoutNanoseconds, onlyIfIdle: false)
    }

    func requestRetirement(endpoint: DaemonEndpoint, timeoutNanoseconds: UInt64) async throws {
        try await requestStop(endpoint: endpoint, timeoutNanoseconds: timeoutNanoseconds, onlyIfIdle: true)
    }

    private func requestStop(endpoint: DaemonEndpoint, timeoutNanoseconds: UInt64, onlyIfIdle: Bool) async throws {
#if os(Windows)
        throw TrailClientError(
            code: .hostTransportUnavailable,
            message: "The daemon host transport is unavailable on Windows in R1."
        )
#else
        let timeoutSeconds = max(0.001, Double(timeoutNanoseconds) / 1_000_000_000)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeoutSeconds
        configuration.timeoutIntervalForResource = timeoutSeconds
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = OpenAPIWireClient(endpoint: endpoint, session: session)
        if onlyIfIdle {
            try await client.retireDaemon(bootID: endpoint.daemonBootID)
        } else {
            _ = try await client.shutdown()
        }
#endif
    }

    func terminate(processID: Int32) {
#if !os(Windows)
        guard processID > 0 else { return }
        kill(processID, SIGTERM)
#endif
    }
}

protocol ClientDaemonProcessLaunching: Sendable {
    func launch(
        configuredExecutable: URL?,
        dataDirectory: URL,
        managedByClient: Bool,
        timeoutNanoseconds: UInt64
    ) async throws
}

struct SystemClientDaemonProcessLauncher: ClientDaemonProcessLaunching {
    private static let logger = TrailLogger(.client, "daemon-launcher")

    func launch(
        configuredExecutable: URL?,
        dataDirectory: URL,
        managedByClient: Bool,
        timeoutNanoseconds: UInt64
    ) async throws {
#if os(Windows)
        throw TrailClientError(
            code: .hostTransportUnavailable,
            message: "The daemon host transport is unavailable on Windows in R1."
        )
#elseif !canImport(Subprocess)
        throw TrailClientError(
            code: .hostTransportUnavailable,
            message: "This platform reaches a daemon that already runs; it never starts traild."
        )
#else
        guard timeoutNanoseconds > 0 else {
            throw TrailClientError(
                code: .timeout,
                message: "The daemon launch deadline expired."
            )
        }
        let executable = try resolveExecutable(configuredExecutable)
        guard executable.isFileURL,
              FileManager.default.isExecutableFile(atPath: executable.path)
        else {
            throw TrailClientError(
                code: .daemonUnavailable,
                message: "The traild executable could not be found or is not executable.",
                details: [.init(key: "reason", value: "daemon_executable_unavailable")]
            )
        }

        guard managedByClient,
              let homeKey = Environment.Key(rawValue: TrailProduct.homeEnvironmentKey),
              let managedKey = Environment.Key(rawValue: "TRAIL_DAEMON_MANAGED")
        else {
            throw TrailClientError(
                code: .internal,
                message: "The daemon environment could not be constructed."
            )
        }
        let signal = ClientDaemonSpawnSignal()
        var options = PlatformOptions()
        options.createSession = true
        let executionTask = Task {
            do {
                _ = try await Subprocess.run(
                    .name(executable.path),
                    environment: Environment.inherit.updating([
                        homeKey: dataDirectory.standardizedFileURL.path,
                        managedKey: "1",
                    ]),
                    platformOptions: options,
                    output: .discarded,
                    error: .discarded
                ) { _ in
                    _ = await signal.resolve(.success(()))
                }
            } catch is CancellationError {
                _ = await signal.resolve(.failure(
                    TrailClientError(
                        code: .cancelled,
                        message: "Starting the Trail daemon was cancelled."
                    )
                ))
            } catch {
                let delivered = await signal.resolve(.failure(
                    TrailClientError(
                        code: .daemonUnavailable,
                        message: "The Trail daemon process could not be started.",
                        retryable: true,
                        details: [.init(key: "reason", value: "daemon_spawn_failed")]
                    )
                ))
                if !delivered {
                    Self.logger.debug(
                        "The spawned Trail daemon process ended after launch acknowledgement.",
                        ["reason": .public("daemon_process_terminated")]
                    )
                }
            }
        }

        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await signal.wait() }
                group.addTask {
                    let clock = ContinuousClock()
                    let bounded = min(timeoutNanoseconds, UInt64(Int64.max))
                    try await clock.sleep(for: .nanoseconds(Int64(bounded)))
                    throw TrailClientError(
                        code: .timeout,
                        message: "The daemon process did not start before the deadline."
                    )
                }
                _ = try await group.next()
                group.cancelAll()
            }
        } catch {
            executionTask.cancel()
            if let clientError = error as? TrailClientError { throw clientError }
            if error is CancellationError {
                throw TrailClientError(
                    code: .cancelled,
                    message: "Starting the Trail daemon was cancelled."
                )
            }
            throw TrailClientError(
                code: .daemonUnavailable,
                message: "The Trail daemon process could not be started.",
                retryable: true
            )
        }
#endif
    }

    private func resolveExecutable(_ configuredExecutable: URL?) throws -> URL {
        guard let executable = TrailDaemonExecutable.resolve(configured: configuredExecutable) else {
            throw TrailClientError(
                code: .daemonUnavailable,
                message: "The traild executable location could not be resolved."
            )
        }
        return executable
    }
}

private actor ClientDaemonSpawnSignal {
    private var result: Result<Void, TrailClientError>?
    private var waiters: [UUID: CheckedContinuation<Result<Void, TrailClientError>, Never>] = [:]

    @discardableResult
    func resolve(_ result: Result<Void, TrailClientError>) -> Bool {
        guard self.result == nil else { return false }
        self.result = result
        let continuations = waiters.values
        waiters.removeAll()
        for continuation in continuations {
            continuation.resume(returning: result)
        }
        return true
    }

    func wait() async throws {
        if let result { return try result.get() }
        let waiterID = UUID()
        let outcome = await withTaskCancellationHandler {
            if Task.isCancelled {
                return Result<Void, TrailClientError>.failure(Self.cancellationError())
            }
            return await withCheckedContinuation { continuation in
                if let resolved = self.result {
                    continuation.resume(returning: resolved)
                } else {
                    waiters[waiterID] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiterID) }
        }
        return try outcome.get()
    }

    private func cancelWaiter(_ waiterID: UUID) {
        guard let continuation = waiters.removeValue(forKey: waiterID) else { return }
        continuation.resume(returning: .failure(Self.cancellationError()))
    }

    private static func cancellationError() -> TrailClientError {
        TrailClientError(
            code: .cancelled,
            message: "Waiting for the daemon process was cancelled."
        )
    }
}
