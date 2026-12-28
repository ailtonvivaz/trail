import Foundation
import TrailInstallation
import TrailLogging

actor DaemonLifecycle {
    private static let pollIntervalNanoseconds: UInt64 = 50_000_000
    /// Only an isolated development profile can terminate a daemon that outlives this grace period.
    private static let replacementGraceNanoseconds: UInt64 = 8_000_000_000
    private static let shutdownRequestTimeoutNanoseconds: UInt64 = 2_000_000_000
    private static let logger = TrailLogger(.client, "daemon-lifecycle")

    private let configuration: TrailClientConfiguration
    private let store: ClientDaemonStateStore
    private let clock: any ClientDaemonClock
    private let identityReader: any ClientProcessIdentityReading
    private let processLauncher: any ClientDaemonProcessLaunching
    private let healthChecker: any ClientDaemonHealthChecking
    private let replacer: (any ClientDaemonReplacing)?
    private let isolatedDevelopment: Bool
    /// Read once: the traild this client starts does not change under a running client.
    private var expectedBuildIdentity: String??

    init(configuration: TrailClientConfiguration) {
        self.init(
            configuration: configuration,
            clock: ContinuousClientDaemonClock(),
            identityReader: SystemClientProcessIdentityReader(),
            processLauncher: SystemClientDaemonProcessLauncher(),
            healthChecker: SystemClientDaemonHealthChecker(),
            replacer: SystemClientDaemonReplacer(),
            isolatedDevelopment: TrailDataHome.isDevelopmentBuild && Self.isDevelopmentProfile(
                configuration: configuration,
                environment: ProcessInfo.processInfo.environment,
                homeDirectory: TrailUserHome.directory
            )
        )
    }

    /// `replacer` nil keeps whatever daemon is registered, whichever build it is.
    init(
        configuration: TrailClientConfiguration,
        clock: any ClientDaemonClock,
        identityReader: any ClientProcessIdentityReading,
        processLauncher: any ClientDaemonProcessLaunching,
        healthChecker: any ClientDaemonHealthChecking,
        replacer: (any ClientDaemonReplacing)? = nil,
        isolatedDevelopment: Bool = false
    ) {
        self.configuration = configuration
        self.store = ClientDaemonStateStore(
            paths: ClientDaemonStatePaths(dataDirectory: configuration.dataDirectory)
        )
        self.clock = clock
        self.identityReader = identityReader
        self.processLauncher = processLauncher
        self.healthChecker = healthChecker
        self.replacer = replacer
        self.isolatedDevelopment = isolatedDevelopment
    }

    /// A configured home may be shared, even when it names the default folder of this build.
    static func isDevelopmentProfile(
        configuration: TrailClientConfiguration,
        environment: [String: String],
        homeDirectory: URL
    ) -> Bool {
        guard environment[TrailProduct.homeEnvironmentKey] == nil,
              let daemon = TrailDaemonExecutable.resolve(configured: configuration.daemonExecutable)
        else { return false }
        let expected = TrailDataHome.resolve(
            environment: environment, homeDirectory: homeDirectory,
            daemonExecutable: daemon, development: true
        )
        return configuration.dataDirectory.path == expected.path
    }

    /// Allow aliases of the user's home, but never of the development folder, build key or runtime.
    private func directProfileRuntime() -> Bool {
        let profile = configuration.dataDirectory
        let folder = profile.deletingLastPathComponent()
        let base = folder.deletingLastPathComponent().resolvingSymlinksInPath()
        let direct = base
            .appendingPathComponent(folder.lastPathComponent, isDirectory: true)
            .appendingPathComponent(profile.lastPathComponent, isDirectory: true)
        let runtime = TrailPaths(dataHome: profile).runtime
        return runtime.resolvingSymlinksInPath().path == TrailPaths(dataHome: direct).runtime.path
    }

    /// Read-only daemon inspection. This method never creates directories, acquires startup.lock,
    /// removes stale state, or launches a process.
    func status() async -> DaemonStatus {
        do {
            let deadline = try makeDeadline(operation: "daemon.status")
            let authenticationBudget = ClientAuthenticationRotationBudget()
            // Read-only: an unreadable own `traild` must not hide whether a daemon runs.
            switch try await inspect(
                deadline: deadline,
                authenticationBudget: authenticationBudget,
                readOnly: true
            ) {
            case .absent, .stale:
                return .stopped
            case let .ready(state), let .readyWithNotice(state), let .foreign(state), let .blocked(state, _):
                return .running(runningDaemon(from: state.registry))
            }
        } catch {
            let clientError = normalize(error)
            return .indeterminate(clientError.code.rawValue)
        }
    }

    /// Returns a verified endpoint for commands which must not auto-start the daemon (for example,
    /// status/stop). A stale registry is treated as absent but is deliberately left untouched.
    func existingEndpoint() async throws -> LoadedDaemonState? {
        try Task.checkCancellation()
        guard let registry = try store.loadRegistry() else { return nil }
        switch try identityReader.evidence(
            processID: registry.pid,
            expectedStartIdentity: registry.processStartIdentity
        ) {
        case .matching:
            return try store.load(exactly: registry)
        case .mismatchProven:
            return nil
        case let .indeterminate(reason):
            throw TrailClientError(
                code: .daemonUnavailable,
                message: "The daemon process identity could not be verified.",
                retryable: true,
                details: [.init(key: "reason", value: reason)]
            )
        }
    }

    /// Idempotently discovers or starts one independent daemon. Every wait, health attempt, lock
    /// retry and spawn acknowledgement consumes the single deadline from the client configuration.
    func ensure() async throws -> LoadedDaemonState {
        let deadline = try makeDeadline(operation: "daemon.ensure")
        let authenticationBudget = ClientAuthenticationRotationBudget()

        while true {
            try Task.checkCancellation()
            do {
                switch try await inspect(
                    deadline: deadline,
                    authenticationBudget: authenticationBudget
                ) {
                case let .ready(state), let .readyWithNotice(state):
                    return state
                case let .blocked(_, error):
                    throw error
                case .absent, .stale, .foreign:
                    if let lock = try ClientStartupLock.tryAcquire(at: store.paths.startupLockURL) {
                        return try await ensure(
                            whileHolding: lock,
                            deadline: deadline,
                            authenticationBudget: authenticationBudget
                        )
                    }
                    try await waitForNextAttempt(deadline: deadline)
                }
            } catch {
                let clientError = normalize(error)
                guard clientError.retryable else { throw clientError }
                try await waitForNextAttempt(deadline: deadline)
            }
        }
    }

    private func ensure(
        whileHolding lock: ClientStartupLock,
        deadline: ClientDaemonDeadline,
        authenticationBudget: ClientAuthenticationRotationBudget
    ) async throws -> LoadedDaemonState {
        do {
            let state = try await ensureLocked(
                lock: lock,
                deadline: deadline,
                authenticationBudget: authenticationBudget
            )
            try lock.release()
            return state
        } catch {
            do {
                try lock.release()
            } catch {
                Self.logger.debug(
                    "Best-effort startup lock release failed after daemon ensure failure.",
                    ["context": .public("daemon_ensure_failure")]
                )
            }
            throw normalize(error)
        }
    }

    private func ensureLocked(
        lock: ClientStartupLock,
        deadline: ClientDaemonDeadline,
        authenticationBudget: ClientAuthenticationRotationBudget
    ) async throws -> LoadedDaemonState {
        var launchedProcess = false
        var replacedDaemon = false

        while true {
            try Task.checkCancellation()
            do {
                switch try await inspect(
                    deadline: deadline,
                    authenticationBudget: authenticationBudget
                ) {
                case let .ready(state), let .readyWithNotice(state):
                    return state
                case let .blocked(_, error):
                    throw error
                case .absent:
                    if !launchedProcess {
                        try requireOwnBuildOnDisk()
                        try await launchDaemon(deadline: deadline)
                        launchedProcess = true
                    } else {
                        try await waitForNextAttempt(deadline: deadline)
                    }
                case var .foreign(state):
                    // Another build's daemon: retire it, then the next pass finds no registry
                    // (it removes its own on the way out) or a stale one, and starts ours.
                    guard !replacedDaemon else {
                        try await waitForNextAttempt(deadline: deadline)
                        continue
                    }
                    // A rebuild or update replaced our traild on disk while we ran: the daemon
                    // there is likely that newer build, and retiring it would only start it again.
                    try requireOwnBuildOnDisk()
                    switch try await retire(state, deadline: deadline) {
                    case .stopped:
                        replacedDaemon = true
                    case .busyCompatible:
                        state.notice = .daemonBusy
                        return state
                    }
                case let .stale(registry):
                    let removed = try store.removeStaleStateIfProven(
                        exactly: registry,
                        whileHolding: lock,
                        identityReader: identityReader
                    )
                    guard removed else {
                        try await waitForNextAttempt(deadline: deadline)
                        continue
                    }
                    Self.logger.notice(
                        "Removed the registry of a daemon that is gone.",
                        ["pid": .public(registry.pid)]
                    )
                    if !launchedProcess {
                        try requireOwnBuildOnDisk()
                        try await launchDaemon(deadline: deadline)
                        launchedProcess = true
                    } else {
                        try await waitForNextAttempt(deadline: deadline)
                    }
                }
            } catch {
                let clientError = normalize(error)
                Self.logger.debug(
                    "Daemon not ready yet.",
                    [
                        "error.code": .public(clientError.code),
                        "retryable": .public(clientError.retryable),
                        "message": .private(clientError.message),
                    ]
                )
                guard clientError.retryable else { throw clientError }
                try await waitForNextAttempt(deadline: deadline)
            }
        }
    }

    private func launchDaemon(deadline: ClientDaemonDeadline) async throws {
        let remaining = try deadline.remaining(using: clock, operation: "daemon.spawn")
        Self.logger.notice(
            "Starting the daemon.",
            [
                "home": .private(configuration.dataDirectory.path),
                "traild": .private(configuration.daemonExecutable?.path ?? "beside the client"),
                "expected": .id(currentExpectedBuildIdentity()),
            ]
        )
        try await processLauncher.launch(
            configuredExecutable: configuration.daemonExecutable,
            dataDirectory: configuration.dataDirectory,
            managedByClient: true,
            timeoutNanoseconds: remaining
        )
        _ = try deadline.remaining(using: clock, operation: "daemon.spawn")
    }

    private enum Retirement {
        case stopped
        case busyCompatible
    }

    /// Under startup.lock, wait for proof the registered process has exited before starting another.
    private func retire(_ state: LoadedDaemonState, deadline: ClientDaemonDeadline) async throws -> Retirement {
        let registry = state.registry
        Self.logger.notice(
            "Replacing a daemon from another build.",
            [
                "pid": .public(registry.pid),
                "running": .id(registry.buildIdentity),
                "expected": .id(currentExpectedBuildIdentity()),
                "protocol": .private(registry.protocolVersion),
            ]
        )
        guard let replacer else {
            throw TrailClientError(code: .daemonUnavailable, message: "Daemon replacement is unavailable.")
        }
        let remaining = try deadline.remaining(using: clock, operation: "daemon.replace")
        let timeout = min(Self.shutdownRequestTimeoutNanoseconds, remaining)
        // Recheck the live directories under the startup lock. A symlink can redirect a profile
        // to a shared daemon after this client was created.
        let mayForce = isolatedDevelopment && directProfileRuntime()
        if mayForce {
            do {
                try await replacer.requestShutdown(endpoint: state.endpoint, timeoutNanoseconds: timeout)
            } catch {
                Self.logger.debug(
                    "The development daemon shutdown request failed. Waiting for the process to exit.",
                    ["pid": .public(registry.pid), "cause": .error(error)]
                )
            }
        } else {
            do {
                try await replacer.requestRetirement(endpoint: state.endpoint, timeoutNanoseconds: timeout)
            } catch {
                Self.logger.debug(
                    "The daemon did not accept conditional retirement.",
                    ["pid": .public(registry.pid), "cause": .error(error)]
                )
                let failure = normalize(error)
                if failure.code == .cancelled { throw failure }
                if failure.code == .daemonUnavailable,
                   failure.details.first(where: { $0.key == "reason" })?.value == "daemon_busy" {
                    // Only this protocol went through the health and boot identity checks in inspect.
                    if registry.protocolVersion == .current {
                        _ = try deadline.remaining(using: clock, operation: "daemon.replace")
                        return .busyCompatible
                    }
                    throw TrailClientError(
                        code: .daemonUnavailable,
                        message: "The running Trail daemon is busy and uses a different protocol. "
                            + "Wait for its work to finish and try again.",
                        correlationID: failure.correlationID,
                        details: [.init(key: "reason", value: "daemon_busy")]
                    )
                }
                throw TrailClientError(
                    code: .daemonUnavailable,
                    message: "Trail could not safely replace the running daemon. "
                        + "When its work is finished, run `trail daemon stop` and try again.",
                    correlationID: failure.correlationID,
                    details: [
                        .init(key: "reason", value: "daemon_replacement_deferred"),
                        .init(key: "remedy", value: "trail daemon stop"),
                    ],
                    causes: [failure.code]
                )
            }
        }

        let graceEnd = clock.now().addingReportingOverflow(Self.replacementGraceNanoseconds)
        var terminated = false
        while true {
            switch try identityReader.evidence(
                processID: registry.pid,
                expectedStartIdentity: registry.processStartIdentity
            ) {
            case .mismatchProven:
                return .stopped
            case .matching where mayForce && !terminated && (graceEnd.overflow || clock.now() >= graceEnd.partialValue):
                Self.logger.notice(
                    "The daemon being replaced did not shut down when asked; sending SIGTERM.",
                    ["pid": .public(registry.pid)]
                )
                replacer.terminate(processID: registry.pid)
                terminated = true
            case .matching, .indeterminate:
                break
            }
            do {
                try await waitForNextAttempt(deadline: deadline)
            } catch {
                throw TrailClientError(
                    code: .daemonUnavailable,
                    message: "The running Trail daemon did not stop in time. Wait for it to exit and try again.",
                    retryable: false,
                    details: [
                        .init(key: "reason", value: "daemon_replacement_timed_out"),
                        .init(key: "pid", value: "\(registry.pid)"),
                    ]
                )
            }
        }
    }

    /// The client can only start the traild of its own build. When the file beside it is no
    /// longer that build (rebuilt in place, or the install updated), whatever it would start is
    /// another build, which this client would then retire again: the loop of a stale client
    /// fighting a fresh one. The older side stops instead, for good, and says to restart it.
    private func requireOwnBuildOnDisk() throws {
        guard let expected = try checkedExpectedBuildIdentity() else { return }
        let onDisk = replacer?.expectedBuildIdentity(configuredExecutable: configuration.daemonExecutable)
        guard onDisk != expected else { return }
        Self.logger.notice(
            "This client's traild was replaced on disk; not starting or replacing a daemon.",
            [
                "expected": .id(expected),
                "onDisk": .id(onDisk),
                "traild": .private(configuration.daemonExecutable?.path ?? "beside the client"),
            ]
        )
        throw TrailClientError(
            code: .daemonUnavailable,
            message: "This Trail was rebuilt or updated while it was running. Restart it.",
            retryable: false,
            details: [.init(key: "reason", value: Self.clientBuildReplacedReason)]
        )
    }

    /// `reason` detail of the error a client from a replaced build gets; long-lived clients stop on it.
    static let clientBuildReplacedReason = "client_build_replaced"

    private func currentExpectedBuildIdentity() -> String? {
        if let cached = expectedBuildIdentity { return cached }
        let identity = replacer?.expectedBuildIdentity(
            configuredExecutable: configuration.daemonExecutable
        )
        expectedBuildIdentity = .some(identity)
        return identity
    }

    private func checkedExpectedBuildIdentity() throws -> String? {
        let expected = currentExpectedBuildIdentity()
        guard expected == nil, replacer != nil, !isolatedDevelopment else { return expected }

        let executable = TrailDaemonExecutable.resolve(configured: configuration.daemonExecutable)
        let path = executable?.path ?? TrailProduct.daemonName
        throw TrailClientError(
            code: .daemonUnavailable,
            message: "Could not read this Trail installation's daemon at \(path).",
            retryable: false,
            details: [
                .init(key: "reason", value: "own_daemon_unreadable"),
                .init(key: "executable", value: path),
            ]
        )
    }

    private func inspect(
        deadline: ClientDaemonDeadline,
        authenticationBudget: ClientAuthenticationRotationBudget,
        readOnly: Bool = false
    ) async throws -> ClientDaemonInspection {
        do {
            return try await inspectOnce(deadline: deadline, readOnly: readOnly)
        } catch let error as TrailClientError where error.code == .unauthenticated {
            guard await authenticationBudget.consume() else { throw error }
            // Reloading the registry and credential is the only auth retry. It is safe because an
            // unauthenticated request cannot have admitted the health operation.
            return try await inspectOnce(deadline: deadline, readOnly: readOnly)
        }
    }

    /// `readOnly` (status): reports the daemon even when this installation's own `traild` cannot
    /// be read; only starting or replacing a daemon needs it.
    private func inspectOnce(deadline: ClientDaemonDeadline, readOnly: Bool) async throws
        -> ClientDaemonInspection
    {
        try Task.checkCancellation()
        _ = try deadline.remaining(using: clock, operation: "daemon.inspect")
        let expected = readOnly ? currentExpectedBuildIdentity() : try checkedExpectedBuildIdentity()
        let timing = TrailClientTiming.shared
        let registryStart = ContinuousClock.now
        guard let registry = try store.loadRegistry() else { return .absent }

        switch try identityReader.evidence(
            processID: registry.pid,
            expectedStartIdentity: registry.processStartIdentity
        ) {
        case .mismatchProven:
            return .stale(registry)
        case let .indeterminate(reason):
            throw TrailClientError(
                code: .daemonUnavailable,
                message: "The daemon process identity could not be verified.",
                retryable: true,
                details: [.init(key: "reason", value: reason)]
            )
        case .matching:
            break
        }

        let state = try store.load(exactly: registry)
        timing.record(TrailClientTiming.PhaseName.registry, since: registryStart)
        let inspection = coexistence(state, expected: expected)
        // An incompatible daemon need not be able to answer this client's health schema.
        // Its credential, registry and live process identity have already been checked.
        if registry.protocolVersion != TrailProtocolVersion.current {
            switch inspection {
            case .foreign, .blocked:
                return inspection
            default:
                // No coexistence verdict (no replacer or no build identity): an incompatible
                // daemon is never used as if it were compatible.
                throw TrailClientError(
                    code: .daemonUnavailable,
                    message: "The running Trail daemon speaks protocol \(registry.protocolVersion); "
                        + "this Trail speaks \(TrailProtocolVersion.current).",
                    retryable: false,
                    details: [.init(key: "reason", value: "protocol_mismatch")]
                )
            }
        }
        let healthTimeout = try deadline.remaining(using: clock, operation: "daemon.health")
        let health = try await timing.measure(TrailClientTiming.PhaseName.health) {
            try await healthChecker.health(
                endpoint: state.endpoint,
                timeoutNanoseconds: healthTimeout
            )
        }
        _ = try deadline.remaining(using: clock, operation: "daemon.health")
        guard health.daemonBootID == registry.daemonBootID else {
            throw TrailClientError(
                code: .daemonUnavailable,
                message: "The daemon health response does not match the registered daemon.",
                details: [.init(key: "reason", value: "daemon_boot_identity_mismatch")]
            )
        }
        return inspection
    }

    private func coexistence(_ state: LoadedDaemonState, expected: String?) -> ClientDaemonInspection {
        guard let expected, let replacer else { return .ready(state) }
        let registry = state.registry
        let client = replacer.clientSide(configuredExecutable: configuration.daemonExecutable, buildIdentity: expected)
        let daemon = DaemonCoexistence.Side(
            productVersion: registry.productVersion,
            protocolMajor: registry.protocolVersion.major,
            protocolMinor: registry.protocolVersion.minor,
            buildIdentity: registry.buildIdentity,
            executable: registry.executable
        )
        switch DaemonCoexistence.verdict(
            client: client,
            daemon: daemon,
            development: isolatedDevelopment,
            executableOnDisk: { DaemonCoexistence.ExecutableOnDisk.at($0) }
        ) {
        case .use:
            return .ready(state)
        case let .useWithNotice(notice):
            var state = state
            state.notice = notice
            return .readyWithNotice(state)
        case .replace:
            return .foreign(state)
        case .blockedByNewer:
            let executable = client.executable.map { URL(fileURLWithPath: $0) }
            let channel = TrailInstallationChannel.detect(executable: executable)
            let remedy = channel.updateInstruction(executable: executable)
            let daemonVersion = daemon.productVersion?.description ?? "unknown"
            let clientVersion = client.productVersion?.description ?? "unknown"
            let location = daemon.executable.map { " at \($0)" } ?? ""
            let error = TrailClientError(
                code: .daemonUnavailable,
                message: "A newer Trail (\(daemonVersion)) is running\(location). This Trail is \(clientVersion). Update this Trail: \(remedy).",
                retryable: false,
                details: [
                    .init(key: "reason", value: "newer_daemon_running"),
                    .init(key: "daemonVersion", value: daemonVersion),
                    .init(key: "daemonExecutable", value: daemon.executable ?? ""),
                    .init(key: "clientVersion", value: clientVersion),
                    .init(key: "clientChannel", value: channel.rawValue),
                    .init(key: "remedy", value: remedy),
                ]
            )
            return .blocked(state, error)
        }
    }

    private func waitForNextAttempt(deadline: ClientDaemonDeadline) async throws {
        let now = clock.now()
        let remaining = try deadline.remaining(using: clock, operation: "daemon.ensure")
        let delay = min(Self.pollIntervalNanoseconds, remaining)
        let (wake, overflow) = now.addingReportingOverflow(delay)
        try await clock.sleep(
            untilMonotonicNanoseconds: overflow ? deadline.terminalNanoseconds : wake
        )
        try Task.checkCancellation()
        _ = try deadline.remaining(using: clock, operation: "daemon.ensure")
    }

    private func makeDeadline(operation: String) throws -> ClientDaemonDeadline {
        try ClientDaemonDeadline(
            startNanoseconds: clock.now(),
            timeoutNanoseconds: configuration.ensureTimeoutNanoseconds,
            operation: operation
        )
    }

    private func runningDaemon(from registry: ClientDaemonRegistry) -> RunningDaemon {
        RunningDaemon(
            daemonBootID: registry.daemonBootID,
            processID: registry.pid,
            baseURL: registry.baseURL,
            protocolVersion: registry.protocolVersion,
            productVersion: registry.productVersion,
            executable: registry.executable
        )
    }

    private func normalize(_ error: any Error) -> TrailClientError {
        if let clientError = error as? TrailClientError { return clientError }
        if error is CancellationError {
            return TrailClientError(
                code: .cancelled,
                message: "The daemon lifecycle operation was cancelled."
            )
        }
        return TrailClientError(
            code: .daemonUnavailable,
            message: "The daemon lifecycle operation failed.",
            retryable: true,
            causes: [.internal]
        )
    }
}

private enum ClientDaemonInspection: Sendable {
    case absent
    case stale(ClientDaemonRegistry)
    case ready(LoadedDaemonState)
    case readyWithNotice(LoadedDaemonState)
    case blocked(LoadedDaemonState, TrailClientError)
    /// Another live build. Only a compatible protocol has passed the health check.
    case foreign(LoadedDaemonState)
}

private struct ClientDaemonDeadline: Sendable {
    let terminalNanoseconds: UInt64

    init(startNanoseconds: UInt64, timeoutNanoseconds: UInt64, operation: String) throws {
        guard timeoutNanoseconds > 0 else {
            throw TrailClientError(
                code: .timeout,
                message: "The daemon lifecycle deadline expired.",
                details: [.init(key: "operation", value: operation)]
            )
        }
        let (terminal, overflow) = startNanoseconds.addingReportingOverflow(timeoutNanoseconds)
        self.terminalNanoseconds = overflow ? UInt64.max : terminal
    }

    func remaining(
        using clock: any ClientDaemonClock,
        operation: String
    ) throws -> UInt64 {
        let now = clock.now()
        guard now < terminalNanoseconds else {
            throw TrailClientError(
                code: .timeout,
                message: "The daemon lifecycle deadline expired.",
                details: [.init(key: "operation", value: operation)]
            )
        }
        return terminalNanoseconds - now
    }
}

private actor ClientAuthenticationRotationBudget {
    private var isAvailable = true

    func consume() -> Bool {
        guard isAvailable else { return false }
        isAvailable = false
        return true
    }
}
