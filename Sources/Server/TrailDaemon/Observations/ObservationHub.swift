import Foundation
import TrailLogging
import TrailRuntime

/// Shares one source per `ObservationKey` among every subscriber of the observation channel.
///
/// The first subscriber starts the source (`makeFeed`), later ones join it; the encoded value is
/// kept once and fanned out to per-subscriber mailboxes, which the hub fills without ever waiting
/// for a subscriber. When the last subscriber leaves, the source lingers for `linger` (a tab
/// switch or a reconnect comes back inside it) and is then cancelled: an observation nobody
/// watches has no live task.
actor ObservationHub {
    private static let logger = TrailLogger(.daemon, "observations")

    private let daemonBootID: String
    private let linger: Duration
    private let flowRingCapacity: Int
    private let flowSubscriberCapacity: Int
    private let clock = ContinuousRuntimeClock()

    private var observations: [ObservationKey: SharedObservation] = [:]
    private var startedSources: UInt64 = 0
    private var lastSubscriberID: UInt64 = 0
    private var lastLingerToken: UInt64 = 0
    /// The last state revision handed out, for any key. One counter for the whole hub, seeded from
    /// the wall clock, so a revision is never reused by a later source of the same key nor by a
    /// later daemon run: a caller holding revision N can always tell change from no change.
    private var lastRevision: UInt64
    private var isShutDown = false

    init(
        daemonBootID: String,
        linger: Duration = .seconds(2),
        flowRingCapacity: Int = 256,
        flowSubscriberCapacity: Int = 256
    ) {
        self.daemonBootID = daemonBootID
        self.linger = linger
        self.flowRingCapacity = flowRingCapacity
        self.flowSubscriberCapacity = flowSubscriberCapacity
        lastRevision = Self.revisionSeed()
    }

    /// Joins the shared observation for `key`, starting it with `makeFeed` when nobody observes it yet.
    /// state: suspends until the feed produced its first value (or failed → throws).
    func subscribe(
        key: ObservationKey,
        topicClass: ObservationTopicClass,
        resume: ObservationResume?,
        makeFeed: @escaping @Sendable () async throws -> any ObservationFeed
    ) async throws -> ObservationSubscription {
        guard !isShutDown else {
            throw TrailError(
                code: .daemonUnavailable,
                message: "The daemon is shutting down.",
                retryable: true,
                details: [.init(key: "topic", value: key.topic)]
            )
        }
        let shared = try join(key: key, topicClass: topicClass, makeFeed: makeFeed)
        lastSubscriberID += 1
        let subscriberID = lastSubscriberID
        // Counted from now on, so nobody else leaving can start the linger under this subscriber.
        shared.attaching.insert(subscriberID)
        if topicClass == .state, shared.body == nil, shared.terminal == nil {
            try await waitForFirstValue(of: shared, subscriberID: subscriberID)
        }
        return try attach(subscriberID, to: shared, resume: resume)
    }

    func inventory() -> [ObservationInventoryEntry] {
        observations.values
            .map { shared in
                ObservationInventoryEntry(
                    key: shared.key,
                    topicClass: shared.topicClass,
                    subscribers: shared.subscriberCount,
                    epoch: shared.epoch
                )
            }
            .sorted { $0.epoch < $1.epoch }
    }

    /// Ends every observation, refuses new ones and waits for every source to stop. Subscribers
    /// get `.ended(.error)` with a retryable `daemonUnavailable`: the daemon going away is not the
    /// source ending for good, so a client keeps its stream and resubscribes once a daemon is back.
    func shutdown() async {
        isShutDown = true
        let stopping = Array(observations.values)
        observations.removeAll()
        var feeds: [Task<Void, Never>] = []
        for shared in stopping {
            let unavailable = TrailError(
                code: .daemonUnavailable,
                message: "The daemon is shutting down.",
                retryable: true,
                details: [.init(key: "topic", value: shared.key.topic)]
            )
            terminate(
                shared,
                with: .ended(reason: .error, error: unavailable),
                waiterError: unavailable
            )
            if let feed = shared.feedTask {
                feed.cancel()
                feeds.append(feed)
            }
        }
        if !stopping.isEmpty {
            Self.logger.debug(
                "Observation hub shut down",
                ["observations": .public(stopping.count)]
            )
        }
        for feed in feeds {
            await feed.value
        }
    }

    // MARK: Joining and leaving

    private func join(
        key: ObservationKey,
        topicClass: ObservationTopicClass,
        makeFeed: @escaping @Sendable () async throws -> any ObservationFeed
    ) throws -> SharedObservation {
        guard let existing = observations[key] else {
            return start(key: key, topicClass: topicClass, makeFeed: makeFeed)
        }
        guard existing.topicClass == topicClass else {
            throw TrailError(
                code: .invalidArgument,
                message: "The topic is observed as another class.",
                details: [
                    .init(key: "topic", value: key.topic),
                    .init(key: "class", value: existing.topicClass.rawValue),
                ]
            )
        }
        if existing.lingerTask != nil {
            cancelLinger(of: existing)
            Self.logger.debug(
                "Observation reused inside its linger",
                ["topic": .private(key.topic), "epoch": .private(existing.epoch)]
            )
        }
        return existing
    }

    private func start(
        key: ObservationKey,
        topicClass: ObservationTopicClass,
        makeFeed: @escaping @Sendable () async throws -> any ObservationFeed
    ) -> SharedObservation {
        startedSources += 1
        let generation = startedSources
        let shared = SharedObservation(
            key: key,
            topicClass: topicClass,
            epoch: "\(daemonBootID).\(generation)",
            generation: generation,
            ringCapacity: flowRingCapacity
        )
        observations[key] = shared
        shared.feedTask = Task {
            var failure: (any Error)?
            do {
                let feed = try await makeFeed()
                try await feed.run { body in
                    await self.publish(key: key, generation: generation, body: body)
                }
            } catch {
                failure = error
            }
            await self.feedFinished(key: key, generation: generation, failure: failure)
        }
        Self.logger.debug(
            "Observation source started",
            [
                "topic": .private(key.topic),
                "device.id": .id(key.deviceID?.rawValue ?? "-"),
                "epoch": .private(shared.epoch),
            ]
        )
        return shared
    }

    private func waitForFirstValue(of shared: SharedObservation, subscriberID: UInt64) async throws {
        let key = shared.key
        let generation = shared.generation
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                shared.firstValueWaiters[subscriberID] = continuation
            }
        } onCancel: {
            Task {
                await self.abandonFirstValue(key: key, generation: generation, subscriberID: subscriberID)
            }
        }
    }

    private func attach(
        _ subscriberID: UInt64,
        to shared: SharedObservation,
        resume: ObservationResume?
    ) throws -> ObservationSubscription {
        shared.attaching.remove(subscriberID)
        let opening: ObservationOpening
        do {
            opening = try shared.opening(resume: resume)
        } catch {
            lingerIfUnobserved(shared)
            throw error
        }
        let key = shared.key
        let generation = shared.generation
        let mailbox = ObservationMailbox(
            policy: shared.topicClass == .state ? .latest : .bounded(flowSubscriberCapacity),
            onConsumerCancelled: {
                Task { await self.leave(key: key, generation: generation, subscriberID: subscriberID) }
            }
        )
        if let terminal = shared.terminal {
            // The source ended between this subscriber's first value and now.
            mailbox.end(with: terminal)
        } else {
            shared.mailboxes[subscriberID] = mailbox
            logSubscribers(of: shared, change: "joined")
        }
        return ObservationSubscription(
            opening: opening,
            messages: mailbox.makeStream(),
            close: {
                mailbox.finish()
                await self.leave(key: key, generation: generation, subscriberID: subscriberID)
            }
        )
    }

    private func abandonFirstValue(key: ObservationKey, generation: UInt64, subscriberID: UInt64) async {
        guard let shared = current(key: key, generation: generation),
              let waiter = shared.firstValueWaiters.removeValue(forKey: subscriberID)
        else { return }
        shared.attaching.remove(subscriberID)
        waiter.resume(throwing: CancellationError())
        lingerIfUnobserved(shared)
    }

    private func leave(key: ObservationKey, generation: UInt64, subscriberID: UInt64) async {
        guard let shared = current(key: key, generation: generation),
              let mailbox = shared.mailboxes.removeValue(forKey: subscriberID)
        else { return }
        mailbox.finish()
        logSubscribers(of: shared, change: "left")
        lingerIfUnobserved(shared)
    }

    /// Inventory: one debug line per subscriber joining or leaving a shared observation,
    /// never per message.
    private func logSubscribers(of shared: SharedObservation, change: String) {
        Self.logger.debug(
            "Observation subscriber \(change, privacy: .private)",
            [
                "topic": .private(shared.key.topic),
                "device.id": .id(shared.key.deviceID?.rawValue ?? "-"),
                "subscribers": .public(shared.subscriberCount),
                "epoch": .private(shared.epoch),
            ]
        )
    }

    // MARK: Linger

    private func lingerIfUnobserved(_ shared: SharedObservation) {
        guard shared.subscriberCount == 0, current(key: shared.key, generation: shared.generation) != nil
        else { return }
        cancelLinger(of: shared)
        lastLingerToken += 1
        let token = lastLingerToken
        let key = shared.key
        let generation = shared.generation
        let delay = self.linger
        shared.lingerToken = token
        shared.lingerTask = Task {
            do {
                try await Task.sleep(for: delay)
            } catch {
                Self.logger.debug(
                    "Observation linger interrupted: a subscriber came back",
                    ["topic": .private(key.topic), "error": .type(of: error)]
                )
                return
            }
            await self.expire(key: key, generation: generation, token: token)
        }
    }

    private func cancelLinger(of shared: SharedObservation) {
        shared.lingerTask?.cancel()
        shared.lingerTask = nil
        shared.lingerToken = nil
    }

    private func expire(key: ObservationKey, generation: UInt64, token: UInt64) async {
        guard let shared = current(key: key, generation: generation),
              shared.lingerToken == token,
              shared.subscriberCount == 0
        else { return }
        observations[key] = nil
        shared.lingerTask = nil
        shared.lingerToken = nil
        shared.terminal = .ended(reason: .sourceEnded, error: nil)
        Self.logger.debug(
            "Observation source stopped: nobody observed it through its linger",
            ["topic": .private(key.topic), "epoch": .private(shared.epoch)]
        )
        let feed = shared.feedTask
        feed?.cancel()
        await feed?.value
    }

    // MARK: Source output

    private func publish(key: ObservationKey, generation: UInt64, body: Data) async {
        guard let shared = current(key: key, generation: generation) else { return }
        switch shared.topicClass {
        case .state:
            guard shared.isNewState(body) else { return }
            let message = shared.acceptState(
                body,
                revision: nextRevision(),
                observedAtMonotonicNanoseconds: clock.now()
            )
            for mailbox in shared.mailboxes.values {
                mailbox.deliver(message)
            }
            let waiters = shared.firstValueWaiters
            shared.firstValueWaiters.removeAll()
            for waiter in waiters.values {
                waiter.resume()
            }
        case .flow:
            let message = ObservationMessage.event(shared.acceptEvent(body))
            for mailbox in shared.mailboxes.values {
                mailbox.deliver(message)
            }
        }
    }

    private func feedFinished(key: ObservationKey, generation: UInt64, failure: (any Error)?) async {
        // A source the hub stopped (linger, shutdown) is no longer current: its end is expected.
        guard let shared = current(key: key, generation: generation) else { return }
        observations[key] = nil
        cancelLinger(of: shared)
        let (reason, error) = Self.ending(for: failure, key: key)
        Self.logger.debug(
            "Observation source ended",
            [
                "topic": .private(key.topic),
                "epoch": .private(shared.epoch),
                "reason": .public(reason),
                "error": .private(failure.map { String(describing: $0) } ?? "-"),
            ]
        )
        terminate(
            shared,
            with: .ended(reason: reason, error: error),
            waiterError: error ?? TrailError(
                code: .observationStale,
                message: "The observation ended before its first value.",
                retryable: true,
                details: [.init(key: "topic", value: key.topic)]
            )
        )
    }

    /// Delivers the last message to every subscriber and fails the ones still waiting for a value.
    private func terminate(
        _ shared: SharedObservation,
        with terminal: ObservationMessage,
        waiterError: TrailError
    ) {
        cancelLinger(of: shared)
        shared.terminal = terminal
        for mailbox in shared.mailboxes.values {
            mailbox.end(with: terminal)
        }
        shared.mailboxes.removeAll()
        let waiters = shared.firstValueWaiters
        shared.firstValueWaiters.removeAll()
        for (subscriberID, waiter) in waiters {
            shared.attaching.remove(subscriberID)
            waiter.resume(throwing: waiterError)
        }
    }

    private func nextRevision() -> UInt64 {
        lastRevision += 1
        return lastRevision
    }

    /// Microseconds since 1970: above anything an earlier daemon run handed out unless the clock
    /// went back or a run produced more than a million values per second.
    private static func revisionSeed() -> UInt64 {
        let microseconds = Date().timeIntervalSince1970 * 1_000_000
        return microseconds > 0 ? UInt64(microseconds) : 0
    }

    private func current(key: ObservationKey, generation: UInt64) -> SharedObservation? {
        guard let shared = observations[key], shared.generation == generation else { return nil }
        return shared
    }

    /// A source that returns ended; one that threw failed. A missing device ends it as `deviceGone`.
    private static func ending(
        for failure: (any Error)?,
        key: ObservationKey
    ) -> (ObservationEndReason, TrailError?) {
        guard let failure, !(failure is CancellationError) else { return (.sourceEnded, nil) }
        if let trailError = failure as? TrailError {
            return (trailError.code == .deviceNotFound ? .deviceGone : .error, trailError)
        }
        return (
            .error,
            TrailError(
                code: .internal,
                message: "The observation source failed.",
                details: [.init(key: "topic", value: key.topic)]
            )
        )
    }
}
