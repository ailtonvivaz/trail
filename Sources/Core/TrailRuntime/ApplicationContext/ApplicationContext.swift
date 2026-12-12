import Foundation

public enum ApplicationSurface: Sendable, Hashable {
    case application(String)
    case home
    /// A system surface over the apps (a permission dialog). `owner` is the platform package that
    /// draws it when the platform reports one, so input can be grounded on it.
    case systemUI(owner: String?)
    case unknown
}

/// Which applications run, as far as the platform's record goes: the ones it saw running and the
/// ones it saw end. `complete` means the record covers the whole boot, so an application it never
/// saw does not run.
public struct ApplicationRunState: Sendable, Hashable {
    public let running: Set<String>
    public let ended: Set<String>
    public let complete: Bool

    public init(running: Set<String>, ended: Set<String> = [], complete: Bool) {
        self.running = running
        self.ended = ended.subtracting(running)
        self.complete = complete
    }

    /// Whether `applicationID` runs; nil when the record cannot tell.
    public func isRunning(_ applicationID: String) -> Bool? {
        if running.contains(applicationID) { return true }
        if ended.contains(applicationID) || complete { return false }
        return nil
    }
}

public struct ApplicationContextObservation: Sendable, Hashable {
    /// The application with focus, or what shows instead of one.
    public let surface: ApplicationSurface
    /// Every application on screen, the focused one first: more than one when the screen is split.
    public let visibleApplicationIDs: [String]
    public let evidence: ApplicationContextEvidence
    /// Which applications run, when the platform keeps that record; nil when it does not.
    public let runState: ApplicationRunState?
    /// The application that draws the Home screen (SpringBoard, the Android launcher) when the
    /// platform knows it. It always runs, and with Home showing it is the one in front.
    public let homeApplicationID: String?
    public let generation: UInt64
    public let sequence: UInt64
    public let observedAtMonotonicNanoseconds: UInt64

    public var revision: ApplicationContextRevision {
        ApplicationContextRevision(generation: generation, sequence: sequence)
    }

    public init(
        surface: ApplicationSurface,
        visibleApplicationIDs: [String]? = nil,
        evidence: ApplicationContextEvidence? = nil,
        runState: ApplicationRunState? = nil,
        homeApplicationID: String? = nil,
        generation: UInt64,
        sequence: UInt64,
        observedAtMonotonicNanoseconds: UInt64
    ) throws {
        guard generation > 0, sequence > 0 else {
            throw TrailError(
                code: .invalidArgument,
                message: "Application context generation and sequence must be positive."
            )
        }
        if case let .application(identifier) = surface {
            _ = try ApplicationTarget(identifier: identifier)
        }
        let resolvedEvidence = evidence ?? surface.defaultEvidence
        try resolvedEvidence.validate(for: surface)
        let focused: String? = if case let .application(identifier) = surface { identifier } else { nil }
        let visible = visibleApplicationIDs ?? focused.map { [$0] } ?? []
        guard visible.first == focused || focused == nil,
              Set(visible).count == visible.count
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Visible applications must start with the focused one, without repeats."
            )
        }
        for identifier in visible { _ = try ApplicationTarget(identifier: identifier) }
        self.surface = surface
        self.visibleApplicationIDs = visible
        self.evidence = resolvedEvidence
        self.runState = runState
        self.homeApplicationID = homeApplicationID
        self.generation = generation
        self.sequence = sequence
        self.observedAtMonotonicNanoseconds = observedAtMonotonicNanoseconds
    }
}

public typealias ApplicationContextObservationStream =
    AsyncThrowingStream<ApplicationContextObservation, any Error>

public protocol ApplicationContextConnection: DeviceSessionConnection {
    /// Hot platform events. Ending or throwing marks the context degraded until reconciliation.
    func observeApplicationContext() async throws -> ApplicationContextObservationStream

    /// Authoritative bootstrap/recovery read. It is never part of a healthy action hot path.
    func reconcileApplicationContext() async throws -> ApplicationContextObservation

    /// Who watches this context, handed over once before the first read. A platform that polls for the context
    /// keeps its shortest cadence only while watched; the default ignores it.
    func useApplicationContextDemand(_ demand: ApplicationContextDemand) async

    /// `observeApplicationContext` is itself a reading of the device on a cadence (the physical iPhone): a healthy
    /// context then needs no heartbeat pull on top of it, only the degraded recovery does.
    var applicationContextObservationReads: Bool { get }
}

extension ApplicationContextConnection {
    public func useApplicationContextDemand(_ demand: ApplicationContextDemand) async {}
    public var applicationContextObservationReads: Bool { false }
}

public enum ApplicationContextHealth: String, Sendable, Hashable {
    case starting
    case healthy
    case recovering
    case pullOnly
    case stopped
}

public struct ApplicationContextMetrics: Sendable, Hashable {
    public let eventCount: UInt64
    public let pullCount: UInt64
    public let recoveryCount: UInt64
    public let ignoredObservationCount: UInt64

    public init(
        eventCount: UInt64 = 0,
        pullCount: UInt64 = 0,
        recoveryCount: UInt64 = 0,
        ignoredObservationCount: UInt64 = 0
    ) {
        self.eventCount = eventCount
        self.pullCount = pullCount
        self.recoveryCount = recoveryCount
        self.ignoredObservationCount = ignoredObservationCount
    }
}

public struct ApplicationContextSnapshot: Sendable, Hashable {
    public let surface: ApplicationSurface
    /// Every application on screen, the focused one first.
    public let visibleApplicationIDs: [String]
    public let selectedApplicationID: String?
    public let applicationPresence: ApplicationPresenceSnapshot?
    /// The application that draws the Home screen, when the platform knows it.
    public var homeApplicationID: String? = nil
    public let generation: UInt64?
    public let sequence: UInt64?
    public let observedAtMonotonicNanoseconds: UInt64?
    public let health: ApplicationContextHealth
    public let lastFailureCode: TrailErrorCode?
    public let metrics: ApplicationContextMetrics
}

/// Session-owned reducer. Push events are the hot source; pulls only bootstrap and recover it.
public actor SessionApplicationContext {
    private let connection: any ApplicationContextConnection
    private let clock: any RuntimeClock
    private let snapshotHub = ApplicationContextSnapshotHub()
    private let heartbeatIntervalNanoseconds: UInt64
    private let degradedIntervalNanoseconds: UInt64
    private let degradedCeilingNanoseconds: UInt64

    private var observation: ApplicationContextObservation?
    private var selections: [ApplicationSelectionKey: String] = [:]
    private var selectedApplicationID: String? { selections[.shared] }
    private var applicationPresence: ApplicationPresenceSnapshot?
    private var health: ApplicationContextHealth = .starting
    private var lastFailureCode: TrailErrorCode?
    private var eventCount: UInt64 = 0
    private var pullCount: UInt64 = 0
    private var recoveryCount: UInt64 = 0
    private var ignoredObservationCount: UInt64 = 0
    private var observerTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var recoveryTask: Task<ApplicationContextObservation, Error>?
    private var stopped = false
    /// The observation stream is still being consumed (it ends on an error or when the platform closes it).
    private var observing = false
    /// An application a launch, activation or reset brought up that was not yet seen in front
    /// when its confirmation gave up, with the instant until which a screen read still waits
    /// for it. A cold launch can outlast the confirmation (a physical iPhone reads its process
    /// list in ~0.7 s, slower right after the Session opened), and a read right after it must
    /// not refuse an app that is still coming up.
    private var pendingForeground: (applicationID: String, deadline: UInt64)?
    /// How long after a launch's confirmation gave up a screen read keeps waiting for the app.
    public static let pendingForegroundGraceNanoseconds: UInt64 = 5_000_000_000

    public init(
        connection: any ApplicationContextConnection,
        clock: any RuntimeClock,
        heartbeatIntervalNanoseconds: UInt64 = 10_000_000_000,
        degradedIntervalNanoseconds: UInt64 = 2_000_000_000,
        degradedCeilingNanoseconds: UInt64 = 30_000_000_000
    ) {
        self.connection = connection
        self.clock = clock
        self.heartbeatIntervalNanoseconds = heartbeatIntervalNanoseconds
        self.degradedIntervalNanoseconds = degradedIntervalNanoseconds
        self.degradedCeilingNanoseconds = degradedCeilingNanoseconds
    }

    /// A first read that fails leaves the context `unknown` and degraded, retried on the
    /// degraded interval: a Session whose guest answers slowly (a large log right after boot)
    /// still streams and takes input, and its context arrives once a read succeeds.
    public func start() async throws {
        guard observerTask == nil, heartbeatTask == nil, !stopped else { return }
        await connection.useApplicationContextDemand(snapshotHub.demand)
        do {
            let initial = try await reconcile(isRecovery: false)
            apply(initial, source: .pull)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            health = .pullOnly
            lastFailureCode = trailError(from: error).code
            publishSnapshot()
        }

        observerTask = Task { [weak self] in
            guard let self else { return }
            await self.consumeEvents()
        }
        heartbeatTask = Task { [weak self] in
            guard let self else { return }
            await self.runHeartbeat()
        }
    }

    func restoreSelections(_ selections: [ApplicationSelectionKey: String]) {
        self.selections = selections
    }

    public func select(_ target: ApplicationTarget) throws -> String {
        try select(target, for: .shared)
    }

    func select(_ target: ApplicationTarget, for key: ApplicationSelectionKey) throws -> String {
        switch target {
        case let .identifier(identifier):
            selections[key] = identifier
            if pendingForeground?.applicationID != identifier { pendingForeground = nil }
            if key == .shared, let observation {
                applicationPresence = ApplicationPresenceReducer.reduce(
                    selectedApplicationID: identifier,
                    previous: applicationPresence,
                    observation: observation
                )
            }
            publishSnapshot()
            return identifier
        case .foreground:
            guard case let .application(identifier) = observation?.surface else {
                throw TrailError(
                    code: .applicationNotForeground,
                    message: "No foreground application is available for semantic input."
                )
            }
            return identifier
        }
    }

    /// Waits until `applicationID` is the observed foreground surface, pulling a fresh observation
    /// between short pauses. A platform reports a launch as done when the app starts (Android's
    /// `am start -W`), before the windows the context observes have switched, so input sent right
    /// after a launch would still see the previous app. Returns whether the app was observed in
    /// front before the deadline; a system surface over it (a permission dialog) keeps it hidden,
    /// which is not a failure of the launch. A failed pull is recorded like the heartbeat's.
    public func awaitForeground(
        _ applicationID: String,
        timeoutNanoseconds: UInt64,
        pollNanoseconds: UInt64 = 100_000_000
    ) async throws -> Bool {
        let deadline = adding(timeoutNanoseconds, to: clock.now())
        while true {
            if case let .application(identifier) = observation?.surface, identifier == applicationID {
                if pendingForeground?.applicationID == applicationID { pendingForeground = nil }
                return true
            }
            guard !stopped, clock.now() < deadline else {
                pendingForeground = (
                    applicationID,
                    adding(Self.pendingForegroundGraceNanoseconds, to: clock.now())
                )
                return false
            }
            try await clock.sleep(untilMonotonicNanoseconds: min(adding(pollNanoseconds, to: clock.now()), deadline))
            try Task.checkCancellation()
            do {
                apply(try await reconcile(isRecovery: false), source: .pull)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                health = .pullOnly
                lastFailureCode = trailError(from: error).code
                publishSnapshot()
            }
        }
    }

    public func clearSelection(ifMatching applicationID: String) {
        clearSelection(ifMatching: applicationID, for: .shared)
    }

    func clearSelection(ifMatching applicationID: String, for key: ApplicationSelectionKey) {
        if pendingForeground?.applicationID == applicationID { pendingForeground = nil }
        guard selections[key] == applicationID else { return }
        selections[key] = nil
        defer { publishSnapshot() }
        guard key == .shared, applicationPresence?.targetApplicationID == applicationID else { return }
        if let observation {
            applicationPresence = ApplicationPresenceReducer.reduce(
                selectedApplicationID: nil,
                previous: applicationPresence,
                observation: observation
            )
        }
    }

    public func requireUnchanged(
        expectedApplicationID: String,
        sinceSequence: UInt64
    ) throws {
        guard let observation else {
            throw TrailError(
                code: .applicationNotForeground,
                message: "Application context is not initialized."
            )
        }
        let observed: String? = switch observation.surface {
        case let .application(identifier): identifier
        case let .systemUI(owner): owner
        case .home, .unknown: nil
        }
        guard observed == expectedApplicationID,
              observation.sequence == sinceSequence
        else {
            throw TrailError(
                code: .applicationContextChanged,
                message: "Application context changed before input dispatch.",
                details: [
                    .init(key: "expected", value: expectedApplicationID),
                    .init(key: "observed", value: observation.surface.diagnosticValue),
                    .init(key: "sequence", value: String(observation.sequence)),
                ]
            )
        }
    }

    /// The cached observation puts another app in front of `applicationID`: before an action
    /// refuses, one fresh pull and a short wait for it. The cache trails a launch Trail did not make
    /// (`devicectl process launch --terminate-existing`): the old process is gone and the new one is
    /// not yet seen in front, and the heartbeat only reads again seconds later. Leaves no pending
    /// launch behind. Returns whether the app is in front now.
    public func confirmForeground(_ applicationID: String, timeoutNanoseconds: UInt64 = 1_500_000_000) async -> Bool {
        guard !stopped else { return false }
        let hadPending = pendingForeground != nil
        let inFront: Bool
        do {
            inFront = try await awaitForeground(applicationID, timeoutNanoseconds: timeoutNanoseconds)
        } catch {
            RuntimeLog.debug(
                category: "application-context",
                "Foreground confirmation stopped; applicationId=\(applicationID, privacy: .hash) error=\(String(describing: type(of: error)), privacy: .private)"
            )
            inFront = false
        }
        if !inFront, !hadPending { pendingForeground = nil }
        return inFront
    }

    /// What element input is grounded on: the foreground app, or the package that draws a system
    /// surface over it (a permission dialog), so a dialog's buttons can be tapped by text or ID.
    /// `isSystemSurface` keeps such a package from becoming the selected application.
    public func inputApplication() throws -> (identifier: String, sequence: UInt64, isSystemSurface: Bool) {
        if let observation, case let .systemUI(owner?) = observation.surface {
            return (owner, observation.sequence, true)
        }
        let current = try currentApplication()
        return (current.identifier, current.sequence, false)
    }

    public func currentApplication() throws -> (identifier: String, sequence: UInt64) {
        guard let observation,
              case let .application(identifier) = observation.surface
        else {
            throw TrailError(
                code: .applicationNotForeground,
                message: "No foreground application is available."
            )
        }
        return (identifier, observation.sequence)
    }

    /// `applicationID`'s presence for a screen read, or `nil` before the first observation. The
    /// selected application keeps its history (an app seen in front and then Home is inferred
    /// background); any other application is reduced from the latest observation alone, so
    /// without evidence it stays `unknown`. A presence that would refuse the read is confirmed
    /// by one fresh pull first: the push stream may still trail a launch that just happened.
    /// An app whose launch confirmation gave up moments ago is still coming up: the read waits
    /// for it in front until the grace deadline instead of refusing (one wait per launch).
    public func presenceForReading(_ applicationID: String) async -> ApplicationPresenceSnapshot? {
        guard let current = presence(of: applicationID) else { return nil }
        guard !current.presence.drawsReadableScreen, !stopped else { return current }
        do {
            apply(try await reconcile(isRecovery: false), source: .pull)
        } catch is CancellationError {
            return current
        } catch {
            // The cached presence stands; the failure is kept like a heartbeat's, so a broken
            // context shows in its health instead of passing silently.
            health = .pullOnly
            lastFailureCode = trailError(from: error).code
            publishSnapshot()
            return current
        }
        if let refreshed = presence(of: applicationID), !refreshed.presence.drawsReadableScreen,
           let pending = pendingForeground, pending.applicationID == applicationID
        {
            let now = clock.now()
            pendingForeground = nil
            if now < pending.deadline {
                do {
                    _ = try await awaitForeground(applicationID, timeoutNanoseconds: pending.deadline - now)
                } catch {
                    // Only cancellation reaches here (a failed pull is recorded inside the wait).
                    return presence(of: applicationID)
                }
                // A wait that ran out is this launch's last chance: the next read refuses at once.
                pendingForeground = nil
            }
        }
        return presence(of: applicationID)
    }

    private func presence(of applicationID: String) -> ApplicationPresenceSnapshot? {
        guard let observation else { return nil }
        if selectedApplicationID == applicationID, let applicationPresence {
            return applicationPresence
        }
        return ApplicationPresenceReducer.reduce(
            selectedApplicationID: applicationID,
            previous: nil,
            observation: observation
        )
    }

    /// An explicit target may have just been brought forward outside Trail. Only a
    /// conflicting or degraded observation needs a pull before resolving the operation.
    func operationSnapshot(for key: ApplicationSelectionKey, requested: String?) async throws -> ApplicationContextSnapshot {
        let current = snapshot(for: key)
        guard !stopped, current.health != .healthy || (requested != nil && requested != current.focusedOwner) else {
            return current
        }
        do {
            apply(try await reconcile(isRecovery: health != .healthy), source: .pull)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let failure = trailError(from: error)
            health = .pullOnly
            lastFailureCode = failure.code
            publishSnapshot()
            throw failure
        }
        return snapshot(for: key)
    }

    public func snapshot() -> ApplicationContextSnapshot { snapshot(for: .shared) }

    func snapshot(for key: ApplicationSelectionKey) -> ApplicationContextSnapshot {
        let selected = selections[key]
        let presence = key == .shared ? applicationPresence : observation.map {
            ApplicationPresenceReducer.reduce(selectedApplicationID: selected, previous: nil, observation: $0)
        }
        return ApplicationContextSnapshot(
            surface: observation?.surface ?? .unknown,
            visibleApplicationIDs: observation?.visibleApplicationIDs ?? [],
            selectedApplicationID: selected,
            applicationPresence: presence,
            homeApplicationID: observation?.homeApplicationID,
            generation: observation?.generation,
            sequence: observation?.sequence,
            observedAtMonotonicNanoseconds: observation?.observedAtMonotonicNanoseconds,
            health: health,
            lastFailureCode: lastFailureCode,
            metrics: ApplicationContextMetrics(
                eventCount: eventCount,
                pullCount: pullCount,
                recoveryCount: recoveryCount,
                ignoredObservationCount: ignoredObservationCount
            )
        )
    }

    /// Observes this Session's already-reduced application context without opening another
    /// platform observer, lease, or owner. The current snapshot is always the first value.
    public func observeSnapshots() -> ApplicationContextSnapshotStream {
        observeSnapshots(for: .shared)
    }

    func observeSnapshots(for key: ApplicationSelectionKey) -> ApplicationContextSnapshotStream {
        snapshotHub.subscribe(initial: snapshot(for: key), key: key)
    }

    var snapshotSubscriberCount: Int {
        snapshotHub.subscriberCount
    }

    public func stop() async {
        if !stopped {
            stopped = true
            health = .stopped
            observerTask?.cancel()
            heartbeatTask?.cancel()
            recoveryTask?.cancel()
        }

        // Keep the handles until every caller can observe the same completed drain. A second
        // concurrent stop must not return merely because the first caller already set `stopped`.
        let observerTask = observerTask
        let heartbeatTask = heartbeatTask
        let recoveryTask = recoveryTask
        await observerTask?.value
        await heartbeatTask?.value
        if let recoveryTask {
            _ = await recoveryTask.result
        }
        self.observerTask = nil
        self.heartbeatTask = nil
        self.recoveryTask = nil
        snapshotHub.finish { snapshot(for: $0) }
    }

    private enum ObservationSource {
        case event
        case pull
    }

    private func consumeEvents() async {
        observing = true
        defer { observing = false }
        do {
            let stream = try await connection.observeApplicationContext()
            for try await value in stream {
                guard !Task.isCancelled, !stopped else { return }
                apply(value, source: .event)
            }
            guard !Task.isCancelled, !stopped else { return }
            health = .pullOnly
            lastFailureCode = .hostTransportUnavailable
            publishSnapshot()
        } catch is CancellationError {
            return
        } catch {
            guard !stopped else { return }
            health = .pullOnly
            lastFailureCode = trailError(from: error).code
            publishSnapshot()
        }
    }

    /// A degraded context re-reads on a delay that doubles from the degraded interval up to its
    /// ceiling: a device service that keeps failing is not hammered every 2 s. The first healthy
    /// state (a pull or an event that went well) brings the delay back to the interval.
    private func runHeartbeat() async {
        var degradedBackoff = RetryBackoff(
            initialNanoseconds: degradedIntervalNanoseconds,
            ceilingNanoseconds: degradedCeilingNanoseconds
        )
        let observationReads = connection.applicationContextObservationReads
        while !Task.isCancelled, !stopped {
            let interval: UInt64
            if health == .healthy, observationReads, observing {
                // The observation reads the device itself: no pull on top of it while healthy.
                degradedBackoff.reset()
                do {
                    try await clock.sleep(untilMonotonicNanoseconds: adding(heartbeatIntervalNanoseconds, to: clock.now()))
                } catch is CancellationError {
                    return
                } catch {
                    RuntimeLog.debug(
                        category: "application-context",
                        "heartbeat pause failed error=\(String(describing: type(of: error)), privacy: .private)"
                    )
                }
                continue
            }
            if health == .healthy {
                degradedBackoff.reset()
                interval = heartbeatIntervalNanoseconds
            } else {
                interval = degradedBackoff.next()
            }
            do {
                try await clock.sleep(
                    untilMonotonicNanoseconds: adding(interval, to: clock.now())
                )
                guard !Task.isCancelled, !stopped else { return }
                let value = try await reconcile(isRecovery: health != .healthy)
                apply(value, source: .pull)
            } catch is CancellationError {
                return
            } catch {
                guard !stopped else { return }
                health = .pullOnly
                lastFailureCode = trailError(from: error).code
                publishSnapshot()
            }
        }
    }

    private func reconcile(isRecovery: Bool) async throws -> ApplicationContextObservation {
        if let recoveryTask {
            return try await recoveryTask.value
        }
        if isRecovery {
            health = .recovering
            recoveryCount &+= 1
        }
        pullCount &+= 1
        publishSnapshot()
        let connection = self.connection
        let task = Task { try await connection.reconcileApplicationContext() }
        recoveryTask = task
        defer { recoveryTask = nil }
        return try await task.value
    }

    private func apply(_ candidate: ApplicationContextObservation, source: ObservationSource) {
        if let current = observation {
            if candidate.generation < current.generation
                || (candidate.generation == current.generation && candidate.sequence < current.sequence)
            {
                ignoredObservationCount &+= 1
                publishSnapshot()
                return
            }
            if candidate.generation == current.generation,
               candidate.sequence == current.sequence
            {
                ignoredObservationCount &+= 1
                if source == .pull {
                    health = .healthy
                    lastFailureCode = nil
                }
                publishSnapshot()
                return
            }
            if candidate.generation == current.generation,
               candidate.surface == current.surface,
               candidate.evidence == current.evidence,
               candidate.visibleApplicationIDs == current.visibleApplicationIDs,
               candidate.homeApplicationID == current.homeApplicationID,
               selections.values.allSatisfy({ candidate.runState?.isRunning($0) == current.runState?.isRunning($0) })
            {
                // Platform observers may repeat the same foreground assertion. A fence changes
                // only when the semantic surface changes; duplicate assertions must not make an
                // already-grounded action fail spuriously.
                ignoredObservationCount &+= 1
                if source == .pull {
                    health = .healthy
                    lastFailureCode = nil
                }
                publishSnapshot()
                return
            }
        }
        applicationPresence = ApplicationPresenceReducer.reduce(
            selectedApplicationID: selectedApplicationID,
            previous: applicationPresence,
            observation: candidate
        )
        observation = candidate
        if source == .event { eventCount &+= 1 }
        health = .healthy
        lastFailureCode = nil
        publishSnapshot()
    }

    private func publishSnapshot() {
        snapshotHub.publish { snapshot(for: $0) }
    }

    private func adding(_ duration: UInt64, to instant: UInt64) -> UInt64 {
        let (result, overflow) = instant.addingReportingOverflow(duration)
        return overflow ? UInt64.max : result
    }

    private func trailError(from error: any Error) -> TrailError {
        if let error = error as? TrailError { return error }
        return TrailError(
            code: .hostTransportUnavailable,
            message: "Application context observation failed.",
            details: [.init(key: "errorType", value: String(reflecting: type(of: error)))]
        )
    }
}

private extension ApplicationContextEvidence {
    func validate(for surface: ApplicationSurface) throws {
        let applicationID: String?
        switch self {
        case let .foreground(identifier, _),
             let .obscured(identifier, _),
             let .background(identifier, _),
             let .notRunning(identifier, _):
            applicationID = identifier
        case .home, .systemUI, .unknown:
            applicationID = nil
        }
        if let applicationID {
            _ = try ApplicationTarget(identifier: applicationID)
        }

        let matchesSurface: Bool
        switch (self, surface) {
        case let (.foreground(applicationID, _), .application(surfaceApplicationID)):
            matchesSurface = applicationID == surfaceApplicationID
        case (.obscured, .systemUI),
             (.home, .home),
             (.systemUI, .systemUI),
             (.unknown, .unknown):
            matchesSurface = true
        case let (.background(applicationID, _), .application(surfaceApplicationID)),
             let (.notRunning(applicationID, _), .application(surfaceApplicationID)):
            matchesSurface = applicationID != surfaceApplicationID
        case (.background, _), (.notRunning, _):
            matchesSurface = true
        default:
            matchesSurface = false
        }
        guard matchesSurface else {
            throw TrailError(
                code: .invalidArgument,
                message: "Application context evidence conflicts with the observed surface."
            )
        }
    }
}

extension ApplicationSurface {
    var defaultEvidence: ApplicationContextEvidence {
        switch self {
        case let .application(identifier): .foreground(applicationID: identifier, instanceID: nil)
        case .home: .home
        case let .systemUI(owner): .systemUI(owner: owner)
        case .unknown: .unknown(reason: nil)
        }
    }

    /// The application drawn in front, when the surface is one (not Home, a system surface or unknown).
    var foregroundApplicationID: String? {
        if case let .application(identifier) = self { return identifier }
        return nil
    }

    /// The detail an `application_not_foreground` error carries to name the app in front, empty
    /// when the daemon does not know one or it is `applicationID` itself.
    func foregroundApplicationDetail(otherThan applicationID: String?) -> [TrailErrorDetail] {
        guard let identifier = foregroundApplicationID, identifier != applicationID else { return [] }
        return [.init(key: "foregroundApplicationId", value: identifier)]
    }

    var diagnosticValue: String {
        switch self {
        case let .application(identifier): identifier
        case .home: "home"
        case .systemUI: "system_ui"
        case .unknown: "unknown"
        }
    }
}
