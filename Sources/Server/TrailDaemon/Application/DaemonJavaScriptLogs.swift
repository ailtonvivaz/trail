import Foundation
import TrailRuntime
import TrailTools

/// The JavaScript side of the Logs Tool for a React Native app with its Metro reachable
///. Each read opens its own inspector session, so it coexists
/// with the network source and with React Native DevTools when the target allows several.
struct DaemonJavaScriptLogs: Sendable {
    typealias Locate = DaemonReactNativeInspector.Locate
    typealias Connect = DaemonReactNativeInspector.Connect

    private let connect: Connect
    private let symbolicatorPost: MetroSymbolicator.Post
    private let logger: TrailLogger
    private let reattachDelay: Duration

    init(
        connect: @escaping Connect = DaemonReactNativeInspector.connect,
        symbolicatorPost: @escaping MetroSymbolicator.Post = MetroSymbolicator.urlSessionPost,
        logger: TrailLogger = TrailLogger(.daemon, "javascript-logs"),
        reattachDelay: Duration = .seconds(1)
    ) {
        self.connect = connect
        self.symbolicatorPost = symbolicatorPost
        self.logger = logger
        self.reattachDelay = reattachDelay
    }

    /// Adds the app's buffered console to a system backfill (or answers alone for `source: js`).
    func backfill(
        _ request: LogBackfillRequest,
        system: LogBackfillResult,
        locate: Locate,
        now: Date = Date()
    ) async throws -> LogBackfillResult {
        guard request.source != .system, request.scope == .application, let applicationID = request.applicationID else {
            return system
        }
        let javascript: [LogEntry]
        do {
            let (target, endpoint) = try await inspector(applicationID: applicationID, locate: locate)
            let oldest = now.addingTimeInterval(-TimeInterval(request.lookbackSeconds))
            let read = try await ReactNativeConsoleReader.backfill(try await connect(target, endpoint), limit: request.limit)
                .filter { LogSourceMerge.date($0.sourceTimestamp).map { $0 >= oldest } ?? true }
            javascript = await MetroSymbolicator(endpoint: endpoint, post: symbolicatorPost).symbolicate(read)
        } catch {
            // Asked for JavaScript only: say why there is none. Otherwise the system logs stand.
            if request.source == .javascript { throw error }
            logger.debug("JavaScript logs unavailable for backfill", ["error.type": .type(of: error), "error": .private(error)])
            return system
        }
        let merged = LogSourceMerge.merge(system: system.entries, javascript: javascript)
        return LogBackfillResult(
            deviceID: system.deviceID,
            sessionID: system.sessionID,
            generation: system.generation,
            request: request,
            entries: Array(merged.suffix(request.limit)),
            truncated: system.truncated || merged.count > request.limit,
            droppedLineCount: system.droppedLineCount,
            diagnostics: system.diagnostics,
            coverageStart: system.coverageStart
        )
    }

    /// A follow of the app's console that outlives a relaunch: when the session ends it looks
    /// the app up again and reattaches, taking the new process's replay (all of it is new).
    func follow(
        applicationID: String,
        locate: @escaping Locate
    ) async throws -> LogFollowProviderSubscription {
        // The first attach happens now so a caller asking for JavaScript only hears why not.
        let (target, endpoint) = try await inspector(applicationID: applicationID, locate: locate)
        let first = try await ReactNativeConsoleReader.follow(try await connect(target, endpoint))

        let (stream, continuation) = AsyncThrowingStream<LogFollowProviderEvent, any Error>.makeStream(
            bufferingPolicy: .bufferingNewest(LogFollowLimits.maximumBufferedEvents)
        )
        let current = CurrentSubscription(first)
        let connect = connect
        let post = symbolicatorPost
        let logger = logger
        let delay = reattachDelay
        let pump = Task {
            var subscription: LogFollowProviderSubscription? = first
            var symbolicator = MetroSymbolicator(endpoint: endpoint, post: post)
            while !Task.isCancelled {
                if let active = subscription {
                    do {
                        for try await event in active.events {
                            if case let .entry(entry) = event {
                                let resolved = await symbolicator.symbolicate([entry])
                                continuation.yield(.entry(resolved.first ?? entry))
                            } else {
                                continuation.yield(event)
                            }
                        }
                    } catch {
                        logger.debug("JavaScript log session ended", ["error.type": .type(of: error), "error": .private(error)])
                    }
                    await active.close()
                    subscription = nil
                }
                do {
                    try await Task.sleep(for: delay)
                    let (target, endpoint) = try await DaemonReactNativeInspector.connected(applicationID: applicationID, locate: locate)
                    let next = try await ReactNativeConsoleReader.follow(try await connect(target, endpoint), includeReplay: true)
                    await current.replace(with: next)
                    subscription = next
                    symbolicator = MetroSymbolicator(endpoint: endpoint, post: post)
                    logger.debug("JavaScript log session reattached", ["target": .id(target.id)])
                } catch is CancellationError {
                    break
                } catch {
                    logger.debug("JavaScript log reattach pending", ["error.type": .type(of: error), "error": .private(error)])
                }
            }
            continuation.finish()
        }
        return LogFollowProviderSubscription(events: stream) {
            pump.cancel()
            await current.close()
            continuation.finish()
        }
    }

    private func inspector(applicationID: String, locate: Locate) async throws -> (MetroTarget, MetroEndpoint) {
        try await DaemonReactNativeInspector.connected(applicationID: applicationID, locate: locate)
    }

    /// The session a follow currently reads, so closing the follow closes whichever is live.
    private actor CurrentSubscription {
        private var subscription: LogFollowProviderSubscription?

        init(_ subscription: LogFollowProviderSubscription) {
            self.subscription = subscription
        }

        func replace(with next: LogFollowProviderSubscription) {
            subscription = next
        }

        func close() async {
            await subscription?.close()
            subscription = nil
        }
    }
}
