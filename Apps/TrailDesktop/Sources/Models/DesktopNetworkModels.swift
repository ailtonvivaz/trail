import Foundation

struct DesktopNetworkTarget: Hashable, Sendable {
    let deviceID: String
    let applicationID: String
}

struct DesktopNetworkCapability: Hashable, Sendable {
    let configure: DesktopToolOperationAvailability
    let probe: DesktopToolOperationAvailability
    let clear: DesktopToolOperationAvailability
    var appTraffic = false
    var appConnectivity = false
    var supportsDebugInspection = false

    var canStart: Bool {
        supportsDebugInspection || appTraffic
            || (configure.status != .unavailable && probe.status != .unavailable)
    }

    var canStop: Bool { supportsDebugInspection || appTraffic || clear.status != .unavailable }

    var isDegraded: Bool {
        configure.status == .degraded || probe.status == .degraded || clear.status == .degraded
    }
}

enum DesktopNetworkTrafficLifecycle: String, Hashable, Sendable {
    case off
    case starting
    case intercepting
    case reattachRequired = "reattach-required"
    case stopping
    case failed
}

/// Where the traffic's requests come from; chosen by the daemon, never by the user.
enum DesktopNetworkTrafficSource: Hashable, Sendable {
    case proxy
    case debug
    /// A React Native app in Debug read from its JavaScript through Metro (no proxy).
    case javascript
    /// The app runtime reports its own HTTP requests, without a device proxy.
    case instance
}

/// Whether the selected app's JavaScript is readable through Metro.
struct DesktopReactNativeStatus: Hashable, Sendable {
    enum State: Hashable, Sendable {
        case connected, noMetro, targetNotFound, ambiguousTarget
        /// Another debugger (React Native DevTools) took an app that allows one at a time.
        case displaced
    }

    let state: State
    let metro: String?
    let reactNativeVersion: String?
    /// The app allows one debugger at a time: opening DevTools takes it from Trail.
    var singleDebugger = false

    var isConnected: Bool { state == .connected }
    var isDisplaced: Bool { state == .displaced }
}

struct DesktopNetworkTrafficState: Hashable, Sendable {
    let deviceID: String
    let lifecycle: DesktopNetworkTrafficLifecycle
    let trafficID: String?
    let applicationID: String?
    let sessionID: String?
    let generation: UInt64?
    let proxy: String?
    let mechanism: String?
    let caInstalled: Bool?
    let requiresRelaunch: Bool?
    let verified: Bool?
    let openConnectionCount: Int
    let reason: String?
    var source: DesktopNetworkTrafficSource = .proxy
    /// Metro endpoint for a JavaScript traffic, e.g. `127.0.0.1:8081`.
    var inspectorEndpoint: String?
    var reactNativeVersion: String?

    var isActive: Bool {
        switch lifecycle {
        case .starting, .intercepting, .reattachRequired, .stopping:
            true
        case .off, .failed:
            false
        }
    }
}

struct DesktopNetworkBodySummary: Hashable, Sendable {
    let byteCount: Int
    let capturedByteCount: Int
    let truncated: Bool
    let contentType: String?
    /// Where the daemon keeps the captured bytes; nil when it kept none.
    var reference: DesktopNetworkBodyReference?
}

/// The daemon's handle to a captured body, read on demand by the request detail.
struct DesktopNetworkBodyReference: Hashable, Sendable {
    let sha256: String
    let byteCount: Int
    let capturedCount: Int
    let mediaType: String?
    let charset: String?
    let contentEncoding: String?
    let filename: String?
    let truncated: Bool
}

enum DesktopNetworkTimingPhaseKind: String, CaseIterable, Hashable, Sendable, Identifiable {
    case upload
    case wait
    case download

    var id: Self { self }
}

struct DesktopNetworkTimingPhase: Hashable, Sendable, Identifiable {
    let kind: DesktopNetworkTimingPhaseKind
    let startMilliseconds: Double
    let durationMilliseconds: Double

    var id: DesktopNetworkTimingPhaseKind { kind }
}

struct DesktopNetworkTiming: Hashable, Sendable {
    let totalMilliseconds: Double?
    let phases: [DesktopNetworkTimingPhase]
}

enum DesktopNetworkFailureStage: String, Hashable, Sendable {
    case request
    case response
    case connect
    case tls
    case proxy
    case unknown
}

enum DesktopNetworkFailureKind: String, Hashable, Sendable {
    case dns
    case connection
    case tls
    case timeout
    case cancelled
    case proxy
    case unknown
}

enum DesktopNetworkEvent: Hashable, Sendable {
    case request(
        flowID: String,
        observedAt: String,
        monotonicNanoseconds: UInt64?,
        method: String,
        url: String,
        headers: [String: [String]],
        body: DesktopNetworkBodySummary?
    )
    case response(
        flowID: String,
        observedAt: String,
        monotonicNanoseconds: UInt64?,
        status: Int,
        statusText: String?,
        headers: [String: [String]],
        body: DesktopNetworkBodySummary?
    )
    case timing(
        flowID: String,
        observedAt: String,
        monotonicNanoseconds: UInt64?,
        timing: DesktopNetworkTiming
    )
    case failure(
        flowID: String,
        observedAt: String,
        monotonicNanoseconds: UInt64?,
        stage: DesktopNetworkFailureStage,
        kind: DesktopNetworkFailureKind?,
        code: String?,
        message: String
    )

    var flowID: String {
        switch self {
        case let .request(flowID, _, _, _, _, _, _),
             let .response(flowID, _, _, _, _, _, _),
             let .timing(flowID, _, _, _),
             let .failure(flowID, _, _, _, _, _, _):
            flowID
        }
    }

    var observedAt: String {
        switch self {
        case let .request(_, observedAt, _, _, _, _, _),
             let .response(_, observedAt, _, _, _, _, _),
             let .timing(_, observedAt, _, _),
             let .failure(_, observedAt, _, _, _, _, _):
            observedAt
        }
    }
}

struct DesktopNetworkFailure: Hashable, Sendable {
    let stage: DesktopNetworkFailureStage
    let kind: DesktopNetworkFailureKind?
    let code: String?
    let message: String
}

struct DesktopNetworkFlow: Identifiable, Hashable, Sendable {
    let id: String
    var firstObservedAt: String
    var lastObservedAt: String
    var method: String?
    var url: String?
    var addressWithheld = false
    var status: Int?
    var statusText: String?
    var requestHeaders: [String: [String]]?
    var responseHeaders: [String: [String]]?
    var requestBody: DesktopNetworkBodySummary?
    var responseBody: DesktopNetworkBodySummary?
    var timing: DesktopNetworkTiming?
    var failure: DesktopNetworkFailure?

    var host: String? { url.flatMap { URL(string: $0)?.host() } }

    var endpoint: String? {
        guard let url, let components = URLComponents(string: url) else { return self.url }
        let path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        return components.percentEncodedQuery.map { "\(path)?\($0)" } ?? path
    }

    var durationMilliseconds: Double? { timing?.totalMilliseconds }

    var contentTypes: [String] {
        [requestBody?.contentType, responseBody?.contentType]
            .compactMap { $0 }
            + Self.headerValues(named: "content-type", in: requestHeaders)
            + Self.headerValues(named: "content-type", in: responseHeaders)
    }

    var requestHeadersText: String? {
        Self.headersText(requestHeaders)
    }

    var responseHeadersText: String? {
        Self.headersText(responseHeaders)
    }

    /// A deterministic command for the captured request metadata. The public Network model
    /// intentionally exposes only a bounded body summary, never body bytes, so this command must
    /// not imply that a request body can be replayed.
    var cURLCommandWithoutBody: String? {
        guard let method, !method.isEmpty, let url, !url.isEmpty else { return nil }
        var arguments = [
            "curl",
            "--request", Self.shellQuoted(method),
            "--url", Self.shellQuoted(url),
        ]
        for (name, values) in (requestHeaders ?? [:]).sorted(by: Self.headerSort) {
            for value in values {
                arguments.append("--header")
                arguments.append(Self.shellQuoted("\(name): \(value)"))
            }
        }
        return arguments.joined(separator: " ")
    }

    func matches(query: String) -> Bool {
        matches(filter: DesktopNetworkFilterQuery(query))
    }

    func matches(filter: DesktopNetworkFilterQuery) -> Bool {
        filter.matches(self)
    }

    fileprivate func matchesUnqualifiedTerm(_ term: String) -> Bool {
        [
            method,
            url,
            host,
            endpoint,
            status.map(String.init),
            statusText,
            failure?.kind?.rawValue,
            failure?.code,
            failure?.message,
        ]
        .compactMap { $0 }
        .contains { $0.localizedCaseInsensitiveContains(term) }
    }

    fileprivate func matches(field: DesktopNetworkFilterField, value: String) -> Bool {
        switch field {
        case .method:
            method?.localizedCaseInsensitiveCompare(value) == .orderedSame
        case .host:
            host?.localizedCaseInsensitiveContains(value) == true
        case .status:
            status.map { Self.status($0, matches: value) } ?? false
        case .type:
            contentTypes.contains { contentType in
                contentType.localizedCaseInsensitiveContains(value)
                    || Self.contentTypeCategory(contentType)
                        .localizedCaseInsensitiveCompare(value) == .orderedSame
            }
        }
    }

    private static func status(_ status: Int, matches value: String) -> Bool {
        let normalized = value.lowercased()
        if normalized.count == 3,
           normalized.suffix(2) == "xx",
           let hundreds = Int(normalized.prefix(1))
        {
            return status / 100 == hundreds
        }
        if let separator = normalized.firstIndex(of: "-"),
           let lower = Int(normalized[..<separator]),
           let upper = Int(normalized[normalized.index(after: separator)...])
        {
            return (min(lower, upper)...max(lower, upper)).contains(status)
        }
        return Int(normalized) == status
    }

    private static func contentTypeCategory(_ contentType: String) -> String {
        let mediaType = contentType
            .split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        if mediaType.contains("json") { return "json" }
        if mediaType.contains("xml") { return "xml" }
        if mediaType.hasPrefix("image/") { return "image" }
        if mediaType.hasPrefix("video/") { return "video" }
        if mediaType.hasPrefix("audio/") { return "audio" }
        if mediaType.hasPrefix("text/") { return "text" }
        if mediaType.contains("javascript") { return "script" }
        if mediaType.contains("form") { return "form" }
        return "other"
    }

    private static func headersText(_ headers: [String: [String]]?) -> String? {
        guard let headers, !headers.isEmpty else { return nil }
        return headers
            .sorted(by: headerSort)
            .flatMap { name, values in values.map { "\(name): \($0)" } }
            .joined(separator: "\n")
    }

    private static func headerValues(
        named name: String,
        in headers: [String: [String]]?
    ) -> [String] {
        headers?
            .first(where: { $0.key.localizedCaseInsensitiveCompare(name) == .orderedSame })?
            .value ?? []
    }

    private static func headerSort(
        _ lhs: Dictionary<String, [String]>.Element,
        _ rhs: Dictionary<String, [String]>.Element
    ) -> Bool {
        lhs.key.localizedCaseInsensitiveCompare(rhs.key) == .orderedAscending
    }

    private static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
}

enum DesktopNetworkFilterField: String, CaseIterable, Hashable, Sendable, Identifiable {
    case method
    case host
    case status
    case type

    var id: Self { self }
}

struct DesktopNetworkFilterToken: Hashable, Sendable, Identifiable {
    let id: Int
    let rawValue: String
    let field: DesktopNetworkFilterField?
    let value: String

    var displayValue: String {
        field.map { "\($0.rawValue):\(value)" } ?? value
    }
}

struct DesktopNetworkFilterQuery: Hashable, Sendable {
    let source: String
    let tokens: [DesktopNetworkFilterToken]

    init(_ source: String) {
        self.source = source
        tokens = Self.lex(source).enumerated().compactMap { index, rawToken in
            let trimmed = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if let separator = trimmed.firstIndex(of: ":"),
               let field = DesktopNetworkFilterField(
                   rawValue: String(trimmed[..<separator]).lowercased()
               )
            {
                let value = String(trimmed[trimmed.index(after: separator)...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !value.isEmpty else { return nil }
                return DesktopNetworkFilterToken(
                    id: index,
                    rawValue: rawToken,
                    field: field,
                    value: value
                )
            }
            return DesktopNetworkFilterToken(
                id: index,
                rawValue: rawToken,
                field: nil,
                value: trimmed
            )
        }
    }

    var isEmpty: Bool { tokens.isEmpty }

    func matches(_ flow: DesktopNetworkFlow) -> Bool {
        let unqualified = tokens.filter { $0.field == nil }
        guard unqualified.allSatisfy({ flow.matchesUnqualifiedTerm($0.value) }) else {
            return false
        }

        let qualified = Dictionary(grouping: tokens.compactMap { token in
            token.field.map { ($0, token.value) }
        }, by: { $0.0 })
        return qualified.allSatisfy { field, clauses in
            clauses.contains { flow.matches(field: field, value: $0.1) }
        }
    }

    func removing(tokenID: Int) -> String {
        tokens
            .filter { $0.id != tokenID }
            .map { Self.serialized($0.displayValue) }
            .joined(separator: " ")
    }

    func appending(_ token: String) -> String {
        let trimmedSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedSource.isEmpty ? token : "\(trimmedSource) \(token)"
    }

    private static func lex(_ source: String) -> [String] {
        var result: [String] = []
        var current = ""
        var quote: Character?
        var isEscaped = false

        for character in source {
            if isEscaped {
                current.append(character)
                isEscaped = false
            } else if character == "\\" {
                isEscaped = true
            } else if let activeQuote = quote {
                if character == activeQuote {
                    quote = nil
                } else {
                    current.append(character)
                }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character.isWhitespace {
                if !current.isEmpty {
                    result.append(current)
                    current = ""
                }
            } else {
                current.append(character)
            }
        }
        if isEscaped { current.append("\\") }
        if !current.isEmpty { result.append(current) }
        return result
    }

    private static func serialized(_ token: String) -> String {
        guard token.contains(where: \.isWhitespace) else { return token }
        return "\"\(token.replacingOccurrences(of: "\"", with: "\\\""))\""
    }
}

struct DesktopNetworkFilterSuggestion: Hashable, Sendable, Identifiable {
    let token: String

    var id: String { token }
}

enum DesktopNetworkStreamCloseReason: String, Hashable, Sendable {
    case clientRequest
    case disconnected
    case cancelled
    case trafficStopped
    case daemonShutdown
    case invalidated

    var permitsReconnect: Bool {
        switch self {
        case .disconnected, .invalidated:
            true
        case .clientRequest, .cancelled, .trafficStopped, .daemonShutdown:
            false
        }
    }
}

enum DesktopNetworkStreamEvent: Hashable, Sendable {
    case event(sequence: UInt64, event: DesktopNetworkEvent)
    case dropped(sequence: UInt64, count: UInt64)
    case closed(sequence: UInt64, reason: DesktopNetworkStreamCloseReason)
}

struct DesktopNetworkEventSubscription: Sendable {
    let streamID: String
    let deviceID: String
    let sessionID: String
    let generation: UInt64
    let trafficID: String
    let events: AsyncThrowingStream<DesktopNetworkStreamEvent, any Error>
    private let closeOperation: @Sendable () async throws -> Void

    init(
        streamID: String,
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        trafficID: String,
        events: AsyncThrowingStream<DesktopNetworkStreamEvent, any Error>,
        close: @escaping @Sendable () async throws -> Void
    ) {
        self.streamID = streamID
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.trafficID = trafficID
        self.events = events
        closeOperation = close
    }

    func close() async throws {
        try await closeOperation()
    }
}

struct DesktopNetworkAccumulatorSnapshot: Hashable, Sendable {
    let flows: [DesktopNetworkFlow]
    let droppedEventCount: UInt64
}

actor NetworkFlowAccumulator {
    private let capacity: Int
    private var flowsByID: [String: DesktopNetworkFlow] = [:]
    private var orderedIDs: [String] = []
    private var droppedEventCount: UInt64 = 0
    /// The events already applied, newest last. A new subscription replays the traffic's retained
    /// events first (B6); an event seen before is skipped, so a reconnect neither brings back flows
    /// the user cleared or the capacity evicted nor re-adds anything. Later events of such a flow
    /// still arrive. Twice the daemon's retention (512 events), so a replay is always covered.
    private var seenEvents: Set<DesktopNetworkEvent> = []
    private var seenOrder: [DesktopNetworkEvent] = []
    private static let seenLimit = 1_024

    init(capacity: Int = 200) {
        precondition(capacity > 0)
        self.capacity = capacity
    }

    func ingest(_ event: DesktopNetworkEvent) -> DesktopNetworkAccumulatorSnapshot {
        guard remember(event) else { return snapshot() }
        let flowID = event.flowID
        var flow = flowsByID[flowID] ?? DesktopNetworkFlow(
            id: flowID,
            firstObservedAt: event.observedAt,
            lastObservedAt: event.observedAt
        )
        if flowsByID[flowID] == nil {
            orderedIDs.insert(flowID, at: 0)
        }
        flow.lastObservedAt = event.observedAt

        switch event {
        case let .request(_, _, _, method, url, headers, body):
            flow.method = method
            flow.addressWithheld = url == "urn:trail:redacted"
            flow.url = flow.addressWithheld ? nil : url
            flow.requestHeaders = headers
            flow.requestBody = body
        case let .response(_, _, _, status, statusText, headers, body):
            flow.status = status
            flow.statusText = statusText
            flow.responseHeaders = headers
            flow.responseBody = body
        case let .timing(_, _, _, timing):
            flow.timing = timing
        case let .failure(_, _, _, stage, kind, code, message):
            flow.failure = DesktopNetworkFailure(
                stage: stage,
                kind: kind,
                code: code,
                message: message
            )
        }
        flowsByID[flowID] = flow
        trimIfNeeded()
        return snapshot()
    }

    func recordDropped(_ count: UInt64) -> DesktopNetworkAccumulatorSnapshot {
        let (sum, overflow) = droppedEventCount.addingReportingOverflow(count)
        droppedEventCount = overflow ? .max : sum
        return snapshot()
    }

    /// Empties the list for a new traffic: nothing of the old one can come back.
    func clear() -> DesktopNetworkAccumulatorSnapshot {
        flowsByID.removeAll(keepingCapacity: true)
        orderedIDs.removeAll(keepingCapacity: true)
        droppedEventCount = 0
        seenEvents.removeAll(keepingCapacity: true)
        seenOrder.removeAll(keepingCapacity: true)
        return snapshot()
    }

    /// The user's Clear on the same traffic: the flows shown so far stay gone even when a
    /// reconnect replays them; a later event of one of them shows it again, as before replay.
    func dismissAll() -> DesktopNetworkAccumulatorSnapshot {
        flowsByID.removeAll(keepingCapacity: true)
        orderedIDs.removeAll(keepingCapacity: true)
        droppedEventCount = 0
        return snapshot()
    }

    func currentSnapshot() -> DesktopNetworkAccumulatorSnapshot { snapshot() }

    private func trimIfNeeded() {
        guard orderedIDs.count > capacity else { return }
        let overflowCount = orderedIDs.count - capacity
        let evicted = orderedIDs.suffix(overflowCount)
        orderedIDs.removeLast(overflowCount)
        for id in evicted { flowsByID.removeValue(forKey: id) }
    }

    /// Whether the event is new (and records it).
    private func remember(_ event: DesktopNetworkEvent) -> Bool {
        guard seenEvents.insert(event).inserted else { return false }
        seenOrder.append(event)
        if seenOrder.count > Self.seenLimit {
            seenEvents.remove(seenOrder.removeFirst())
        }
        return true
    }

    private func snapshot() -> DesktopNetworkAccumulatorSnapshot {
        DesktopNetworkAccumulatorSnapshot(
            flows: orderedIDs.compactMap { flowsByID[$0] },
            droppedEventCount: droppedEventCount
        )
    }
}

enum NetworkPresentationState: Hashable, Sendable {
    case idle
    case requiresApplication
    case loading
    case ready
    case starting
    case requiresRelaunch
    case intercepting
    case reconnecting(attempt: Int)
    case stopping
    case inactive(intercepting: Bool)
    case unavailable(PresentationError)
    case failed(PresentationError)
}

struct DesktopNetworkScheduler: Sendable {
    var sleep: @Sendable (Duration) async throws -> Void

    static let continuous = Self { duration in
        try await Task.sleep(for: duration)
    }
}
