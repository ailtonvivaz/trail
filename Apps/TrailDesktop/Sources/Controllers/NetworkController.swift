import Foundation
import Observation
import TrailLogging
import TrailAppUI

@MainActor
@Observable
final class NetworkController {
    private(set) var capability: DesktopNetworkCapability?
    private(set) var trafficState: DesktopNetworkTrafficState?
    private(set) var presentationState: NetworkPresentationState = .idle
    private(set) var flows: [DesktopNetworkFlow] = []
    private(set) var droppedEventCount: UInt64 = 0
    private(set) var selectedFlowID: String?
    private(set) var isVisible = false
    /// The selected app's React Native inspection, read with the traffic state.
    private(set) var reactNative: DesktopReactNativeStatus?
    var query = ""
    /// The network condition of the current traffic.
    let networkCondition: NetworkConditionController

    var conditionAvailability: NetworkConditionAvailability {
        NetworkConditionAvailability(
            trafficState: trafficState, usesJavaScriptSource: usesJavaScriptSource,
            supportsAppConnectivity: capability?.appConnectivity == true
        )
    }

    /// An instance has no proxy: it can only take its app offline, and only some can.
    var offersCondition: Bool { !isInstance || capability?.appConnectivity == true }

    /// The source is automatic. A React Native app with its Metro reachable is
    /// read from its JavaScript and the proxy controls go away; the origin is always stated.
    var usesJavaScriptSource: Bool {
        if let trafficState, trafficState.isActive { return trafficState.source == .javascript }
        // Taken by another debugger: still the JavaScript source, waiting for Reconnect, never the proxy.
        return reactNative?.isConnected == true || reactNative?.isDisplaced == true
    }

    private var startedInspectionID: String?
    private let deviceID: String
    let platform: DesktopDevicePlatform
    private let isInstance: Bool
    let canInspectAppMetro: Bool
    private let service: any DesktopNetworkServicing
    private let accumulator: NetworkFlowAccumulator
    private let maximumReconnectCount: Int
    private let maximumStatePollCount: Int
    private let pollInterval: Duration
    private let scheduler: DesktopNetworkScheduler
    private var applicationID: String?
    private var lifecycleRevision: UInt64 = 0
    private var observerTask: Task<Void, Never>?
    /// While the tab shows live traffic, it follows the daemon's `networkTraffic` observation
    /// (whose read probes the device's proxy and CA): a proxy removed on the device outside Trail
    /// turns the tab to "relaunch to reattach" instead of silently showing no traffic.
    private var verificationTask: Task<Void, Never>?
    /// After the reads that open the tab failed: waits for the `networkTraffic` topic to speak
    /// (or the daemon to come back) and reads again, so that failure has no button.
    private var recoveryTask: Task<Void, Never>?
    /// While the open tab shows no traffic, it follows the `networkTraffic` topic: a traffic started
    /// by the CLI, the MCP or another window shows here without reopening the tab (B7).
    private var idleFollowTask: Task<Void, Never>?
    var recoversByItself: Bool { recoveryTask != nil }

    var filterQuery: DesktopNetworkFilterQuery {
        DesktopNetworkFilterQuery(query)
    }

    var filteredFlows: [DesktopNetworkFlow] {
        let filter = filterQuery
        return flows.filter { $0.matches(filter: filter) }
    }

    var filterSuggestions: [DesktopNetworkFilterSuggestion] {
        let hosts = Set(flows.compactMap(\.host))
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            .prefix(8)
            .map { "host:\($0)" }
        let tokens = [
            "method:GET", "method:POST", "method:PUT", "method:PATCH", "method:DELETE",
            "status:2xx", "status:3xx", "status:4xx", "status:5xx",
            "type:json", "type:image", "type:text", "type:xml", "type:form",
        ] + hosts
        let activeTokens = Set(filterQuery.tokens.map { $0.displayValue.lowercased() })
        return tokens
            .filter { !activeTokens.contains($0.lowercased()) }
            .map { DesktopNetworkFilterSuggestion(token: $0) }
    }

    var selectedFlow: DesktopNetworkFlow? {
        guard let selectedFlowID else { return nil }
        return flows.first { $0.id == selectedFlowID }
    }

    var isBusy: Bool {
        switch presentationState {
        case .loading, .starting, .stopping:
            true
        default:
            false
        }
    }

    var usesDebugSource: Bool {
        if let trafficState, trafficState.isActive { return trafficState.source == .debug }
        return capability?.supportsDebugInspection == true && !usesJavaScriptSource
    }

    var usesIOSInspection: Bool { platform == .iOS && usesDebugSource }

    var canStart: Bool {
        guard !isBusy, let capability else { return false }
        return capability.canStart && trafficState?.isActive != true
    }

    var canStop: Bool {
        guard !isBusy, let capability else { return false }
        return capability.canStop && trafficState?.isActive == true
    }

    init(
        deviceID: String,
        platform: DesktopDevicePlatform,
        service: any DesktopNetworkServicing,
        isInstance: Bool = false,
        canInspectAppMetro: Bool = false,
        flowLimit: Int = 200,
        maximumReconnectCount: Int = 3,
        maximumStatePollCount: Int = 20,
        pollInterval: Duration = .milliseconds(250),
        scheduler: DesktopNetworkScheduler = .continuous
    ) {
        precondition(flowLimit > 0)
        precondition(maximumReconnectCount >= 0)
        precondition(maximumStatePollCount > 0)
        precondition(pollInterval > .zero)
        self.deviceID = deviceID
        self.platform = platform
        self.isInstance = isInstance
        self.canInspectAppMetro = canInspectAppMetro
        self.service = service
        networkCondition = NetworkConditionController(deviceID: deviceID, service: service)
        accumulator = NetworkFlowAccumulator(capacity: flowLimit)
        self.maximumReconnectCount = maximumReconnectCount
        self.maximumStatePollCount = maximumStatePollCount
        self.pollInterval = pollInterval
        self.scheduler = scheduler
    }

    func activate(applicationID: String?) async {
        isVisible = true
        let normalized = applicationID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextApplicationID = normalized?.isEmpty == false ? normalized : nil
        let targetChanged = self.applicationID != nextApplicationID
        self.applicationID = nextApplicationID
        lifecycleRevision &+= 1
        let revision = lifecycleRevision
        await cancelObserver()
        guard revision == lifecycleRevision, !Task.isCancelled else { return }

        if targetChanged {
            if platform == .iOS, let previous = trafficState, previous.source == .debug {
                do {
                    try await stopInspectionIfCurrent(previous)
                    guard revision == lifecycleRevision else { return }
                } catch {
                    guard revision == lifecycleRevision else { return }
                    presentationState = .failed(Self.presentationError(error))
                    return
                }
            }
            await resetLocalTrafficPresentation()
            capability = nil
            trafficState = nil
            reactNative = nil
        }
        guard let nextApplicationID else {
            presentationState = .requiresApplication
            return
        }
        presentationState = .loading
        await reconcile(
            applicationID: nextApplicationID,
            revision: revision,
            openObserver: true
        )
    }

    func deactivate() async {
        isVisible = false
        lifecycleRevision &+= 1
        let revision = lifecycleRevision
        await cancelObserver()
        guard revision == lifecycleRevision, !Task.isCancelled else { return }
        presentationState = .inactive(intercepting: trafficState?.isActive == true)
    }

    private func stopInspectionIfCurrent(_ previous: DesktopNetworkTrafficState) async throws {
        guard let id = previous.trafficID else { return }
        let current = try await service.networkTrafficState(deviceID: deviceID)
        guard current.source == .debug, current.trafficID == id,
              current.applicationID == previous.applicationID else { return }
        let stopped = try await service.stopNetworkTraffic(deviceID: deviceID)
        if stopped.reason == "ios_http_cleanup_pending" {
            throw Self.trafficFailedError(stopped)
        }
        if startedInspectionID == id { startedInspectionID = nil }
    }

    func stop() async {
        isVisible = false
        applicationID = nil
        lifecycleRevision &+= 1
        let revision = lifecycleRevision
        await cancelObserver()
        guard revision == lifecycleRevision, !Task.isCancelled else { return }
        if platform == .iOS, let previous = trafficState, previous.source == .debug,
           let startedInspectionID, startedInspectionID == previous.trafficID {
            do {
                try await stopInspectionIfCurrent(previous)
            } catch {
                DesktopLog.tools.debug("Could not confirm HTTP inspection stopped on workspace close")
                guard revision == lifecycleRevision else { return }
                presentationState = .failed(Self.presentationError(error))
                return
            }
            guard revision == lifecycleRevision else { return }
        }
        capability = nil
        trafficState = nil
        let snapshot = await accumulator.clear()
        apply(snapshot)
        presentationState = .idle
    }

    func retry() async {
        if case let .failed(error) = presentationState,
           error.reason == "android_debug_process_unavailable" || error.reason == "android_debugger_unavailable" {
            await startTraffic()
            return
        }
        if let state = trafficState, state.source == .debug, state.lifecycle == .failed,
           state.applicationID == applicationID {
            await startTraffic()
            return
        }
        guard let applicationID else {
            presentationState = .requiresApplication
            return
        }
        lifecycleRevision &+= 1
        let revision = lifecycleRevision
        await cancelObserver()
        guard revision == lifecycleRevision, !Task.isCancelled else { return }
        presentationState = .loading
        await reconcile(applicationID: applicationID, revision: revision, openObserver: isVisible)
    }

    func startTraffic() async {
        guard let applicationID, isVisible else { return }
        lifecycleRevision &+= 1
        let revision = lifecycleRevision
        await cancelObserver()
        guard revision == lifecycleRevision, !Task.isCancelled else { return }
        presentationState = .starting

        do {
            let capability = try await service.networkCapability(deviceID: deviceID)
            try Task.checkCancellation()
            guard revision == lifecycleRevision else { return }
            self.capability = capability
            // JavaScript through Metro needs no proxy, so the proxy's capability does not gate it.
            guard capability.canStart || reactNative?.isConnected == true else {
                presentationState = .unavailable(Self.capabilityUnavailableError(capability, platform: platform))
                return
            }

            let state = try await service.startNetworkTraffic(
                deviceID: deviceID,
                applicationID: applicationID,
                trafficID: nil,
                javascriptOnly: false
            )
            if platform == .iOS, state.source == .debug {
                if self.applicationID != applicationID || Task.isCancelled {
                    try await stopInspectionIfCurrent(state)
                    return
                }
                startedInspectionID = state.trafficID
            }
            try Task.checkCancellation()
            guard revision == lifecycleRevision else { return }
            let snapshot = await accumulator.clear()
            apply(snapshot)
            trafficState = state
            await applyLifecycle(
                state,
                applicationID: applicationID,
                revision: revision,
                openObserver: true
            )
        } catch is CancellationError {
            DesktopLog.tools.debug("Network traffic start cancelled")
        } catch {
            guard revision == lifecycleRevision else { return }
            presentationState = .failed(Self.presentationError(error))
        }
    }

    func confirmRelaunchAndAttach() async {
        guard let applicationID,
              trafficState?.lifecycle == .reattachRequired,
              isVisible
        else { return }
        lifecycleRevision &+= 1
        let revision = lifecycleRevision
        await cancelObserver()
        guard revision == lifecycleRevision, !Task.isCancelled else { return }
        presentationState = .starting

        do {
            let state = try await service.relaunchAndAttachNetwork(
                deviceID: deviceID,
                applicationID: applicationID
            )
            try Task.checkCancellation()
            guard revision == lifecycleRevision else { return }
            trafficState = state
            try startObserver(for: state, applicationID: applicationID, revision: revision)
        } catch is CancellationError {
            DesktopLog.tools.debug("Network traffic reattach cancelled")
        } catch {
            guard revision == lifecycleRevision else { return }
            presentationState = .failed(Self.presentationError(error))
        }
    }

    func stopTraffic() async {
        guard trafficState?.isActive == true else { return }
        lifecycleRevision &+= 1
        let revision = lifecycleRevision
        await cancelObserver()
        guard revision == lifecycleRevision, !Task.isCancelled else { return }
        presentationState = .stopping

        do {
            var state = try await service.stopNetworkTraffic(deviceID: deviceID)
            try Task.checkCancellation()
            if state.reason == "ios_http_cleanup_pending" {
                trafficState = state
                presentationState = .failed(Self.trafficFailedError(state))
                return
            }
            if state.lifecycle != .off {
                state = try await pollForTerminalLifecycle(
                    expectedApplicationID: nil,
                    accepting: { $0.lifecycle == .off },
                    revision: revision
                )
            }
            guard revision == lifecycleRevision else { return }
            trafficState = state
            presentationState = .ready
        } catch is CancellationError {
            DesktopLog.tools.debug("Network traffic stop cancelled")
        } catch {
            guard revision == lifecycleRevision else { return }
            presentationState = .failed(Self.presentationError(error))
        }
    }

    func clear() async {
        let snapshot = await accumulator.dismissAll()
        apply(snapshot)
        selectedFlowID = nil
    }

    /// The captured bytes of one body, read from the daemon when a request's detail shows it.
    func readBody(_ reference: DesktopNetworkBodyReference) async throws -> Data {
        guard let trafficID = trafficState?.trafficID else { throw DesktopNetworkServiceError.bodyUnavailable }
        return try await service.readNetworkBody(trafficID: trafficID, reference: reference)
    }

    func selectFlow(_ flowID: String?) {
        selectedFlowID = flowID.flatMap { candidate in
            flows.contains { $0.id == candidate } ? candidate : nil
        }
    }

    func addFilterSuggestion(_ suggestion: DesktopNetworkFilterSuggestion) {
        query = filterQuery.appending(suggestion.token)
    }

    func removeFilterToken(_ tokenID: Int) {
        query = filterQuery.removing(tokenID: tokenID)
    }

    private func reconcile(
        applicationID: String,
        revision: UInt64,
        openObserver: Bool
    ) async {
        do {
            async let capabilityRequest = service.networkCapability(deviceID: deviceID)
            async let stateRequest = service.networkTrafficState(deviceID: deviceID)
            async let reactNativeRequest = reactNativeStatus(applicationID: applicationID)
            let (capability, current, reactNative) = try await (capabilityRequest, stateRequest, reactNativeRequest)
            var state = current
            try Task.checkCancellation()
            guard revision == lifecycleRevision else { return }
            // Switching apps ends the previous app's read-only inspection. A device proxy
            // must be stopped explicitly.
            if state.isActive || (state.source == .debug && state.lifecycle == .failed),
               state.source != .proxy, state.applicationID != applicationID {
                state = try await service.stopNetworkTraffic(deviceID: deviceID)
                try Task.checkCancellation()
                if state.reason == "ios_http_cleanup_pending" {
                    throw Self.trafficFailedError(state)
                }
                guard revision == lifecycleRevision else { return }
            }
            self.capability = capability
            self.reactNative = reactNative
            trafficState = state
            if !state.isActive, reactNative?.isDisplaced == true {
                presentationState = .idle
                return
            }
            // A React Native app with Metro starts on its own: there is nothing for the user to choose.
            if state.lifecycle == .off, reactNative?.isConnected == true, openObserver {
                await startJavaScriptTraffic(applicationID: applicationID, revision: revision)
                return
            }
            guard capability.canStart || state.isActive else {
                presentationState = .unavailable(Self.capabilityUnavailableError(capability, platform: platform))
                return
            }
            await applyLifecycle(
                state,
                applicationID: applicationID,
                revision: revision,
                openObserver: openObserver
            )
        } catch is CancellationError {
            DesktopLog.tools.debug("Network lifecycle reconciliation cancelled")
        } catch {
            guard revision == lifecycleRevision else { return }
            presentationState = .failed(Self.presentationError(error))
            DesktopLog.tools.debug("Network lifecycle reconciliation failed code=\(error: error)")
            recoverAfterTopic(applicationID: applicationID, revision: revision)
        }
    }

    private func recoverAfterTopic(applicationID: String, revision: UInt64) {
        let service = self.service
        let deviceID = self.deviceID
        recoveryTask = Task { [weak self] in
            let signal = await service.observeNetworkTraffic(deviceID: deviceID)
            guard await ObservationRetrySignal.shouldRetry(after: signal),
                  let self, revision == self.lifecycleRevision else { return }
            lifecycleRevision &+= 1
            let next = lifecycleRevision
            recoveryTask = nil
            presentationState = .loading
            await reconcile(applicationID: applicationID, revision: next, openObserver: isVisible)
        }
    }

    /// With no verified debugger, use the native traffic source.
    private func reactNativeStatus(applicationID: String) async -> DesktopReactNativeStatus? {
        guard !isInstance || canInspectAppMetro else { return nil }
        do {
            return try await service.reactNativeStatus(deviceID: deviceID, applicationID: applicationID)
        } catch {
            DesktopLog.tools.debug("React Native status unavailable: \(error: error)")
            return nil
        }
    }

    private func startJavaScriptTraffic(applicationID: String, revision: UInt64) async {
        presentationState = .starting
        do {
            let state = try await service.startNetworkTraffic(
                deviceID: deviceID,
                applicationID: applicationID,
                trafficID: nil,
                javascriptOnly: true
            )
            try Task.checkCancellation()
            guard revision == lifecycleRevision else { return }
            let snapshot = await accumulator.clear()
            apply(snapshot)
            trafficState = state
            await applyLifecycle(state, applicationID: applicationID, revision: revision, openObserver: true)
        } catch is CancellationError {
            DesktopLog.tools.debug("React Native network start cancelled")
        } catch {
            guard revision == lifecycleRevision else { return }
            DesktopLog.tools.debug("Automatic JavaScript inspection unavailable: \(error: error)")
            reactNative = nil
            if platform == .iOS, capability?.canStart != true {
                presentationState = .failed(Self.presentationError(error))
                return
            }
            presentationState = .ready
            followTrafficChanges(applicationID: applicationID, revision: revision)
        }
    }

    private func applyLifecycle(
        _ state: DesktopNetworkTrafficState,
        applicationID: String,
        revision: UInt64,
        openObserver: Bool
    ) async {
        switch state.lifecycle {
        case .off:
            presentationState = openObserver ? .ready : .inactive(intercepting: false)
            if openObserver { followTrafficChanges(applicationID: applicationID, revision: revision) }
        case .starting, .stopping:
            do {
                let terminal = try await pollForTerminalLifecycle(
                    expectedApplicationID: applicationID,
                    accepting: { $0.lifecycle != .starting && $0.lifecycle != .stopping },
                    revision: revision
                )
                guard revision == lifecycleRevision else { return }
                trafficState = terminal
                await applyLifecycle(
                    terminal,
                    applicationID: applicationID,
                    revision: revision,
                    openObserver: openObserver
                )
            } catch is CancellationError {
                DesktopLog.tools.debug("Network lifecycle polling cancelled")
            } catch {
                guard revision == lifecycleRevision else { return }
                presentationState = .failed(Self.presentationError(error))
            }
        case .intercepting:
            guard Self.trafficIdentityMatches(state, applicationID: applicationID) else {
                presentationState = .failed(Self.identityConflictError())
                return
            }
            if openObserver {
                do {
                    try startObserver(for: state, applicationID: applicationID, revision: revision)
                } catch {
                    presentationState = .failed(Self.presentationError(error))
                }
            } else {
                presentationState = .inactive(intercepting: true)
            }
        case .reattachRequired:
            guard Self.trafficIdentityMatches(state, applicationID: applicationID) else {
                presentationState = .failed(Self.identityConflictError())
                return
            }
            guard openObserver else {
                presentationState = .inactive(intercepting: true)
                return
            }
            presentationState = .requiresRelaunch
            // Follows the traffic from here too (B7): relaunched by anyone (CLI, MCP, the app
            // itself), the topic's verified reading leaves the banner; the stream is open already,
            // and its replay brings what came before.
            do {
                try startObserver(for: state, applicationID: applicationID, revision: revision)
            } catch {
                presentationState = .failed(Self.presentationError(error))
            }
        case .failed:
            presentationState = .failed(Self.trafficFailedError(state))
            if openObserver, state.source == .debug {
                followTrafficChanges(applicationID: applicationID, revision: revision)
            }
        }
    }

    private func startObserver(
        for state: DesktopNetworkTrafficState,
        applicationID: String,
        revision: UInt64
    ) throws {
        guard observerTask == nil else { return }
        guard let trafficID = state.trafficID, !trafficID.isEmpty else {
            throw DesktopNetworkServiceError.responseTrafficMismatch
        }
        let service = self.service
        let accumulator = self.accumulator
        let deviceID = self.deviceID
        let maximumReconnectCount = self.maximumReconnectCount
        let scheduler = self.scheduler
        let pollInterval = self.pollInterval
        let update: ObserverUpdateHandler = { [weak self] update in
            self?.apply(update, revision: revision)
        }
        observerTask = Task {
            await Self.runObserver(
                service: service,
                accumulator: accumulator,
                deviceID: deviceID,
                applicationID: applicationID,
                trafficID: trafficID,
                maximumReconnectCount: maximumReconnectCount,
                reconnectBaseDelay: pollInterval,
                scheduler: scheduler,
                update: update
            )
            update(.finished)
        }
        verificationTask = Task {
            await Self.runVerification(
                service: service,
                deviceID: deviceID,
                trafficID: trafficID,
                update: update
            )
        }
    }

    private func cancelObserver() async {
        let task = observerTask
        let verification = verificationTask
        let recovery = recoveryTask
        let idleFollow = idleFollowTask
        observerTask = nil
        verificationTask = nil
        recoveryTask = nil
        idleFollowTask = nil
        task?.cancel()
        verification?.cancel()
        recovery?.cancel()
        idleFollow?.cancel()
        await task?.value
        await verification?.value
        await recovery?.value
        await idleFollow?.value
    }

    private func followTrafficChanges(applicationID: String, revision: UInt64) {
        idleFollowTask?.cancel()
        let failedID = trafficState?.lifecycle == .failed ? trafficState?.trafficID : nil
        let service = self.service
        let deviceID = self.deviceID
        idleFollowTask = Task { [weak self] in
            do {
                for try await reading in await service.observeNetworkTraffic(deviceID: deviceID) {
                    guard case let .value(.success(state)) = reading else { continue }
                    // The topic replays the current reading. Keep a disconnected debugger's
                    // error visible until a stop or a different capture replaces it.
                    if let failedID {
                        if state.lifecycle == .failed, state.trafficID == failedID { continue }
                    } else if state.lifecycle == .off {
                        continue
                    }
                    guard let self, revision == self.lifecycleRevision else { return }
                    self.idleFollowTask = nil
                    self.lifecycleRevision &+= 1
                    let next = self.lifecycleRevision
                    self.presentationState = .loading
                    await self.reconcile(applicationID: applicationID, revision: next, openObserver: self.isVisible)
                    return
                }
            } catch is CancellationError {
                DesktopLog.tools.debug("Network idle follow cancelled")
            } catch {
                DesktopLog.tools.debug("Network idle follow ended: \(error: error)")
            }
        }
    }

    private func resetLocalTrafficPresentation() async {
        let snapshot = await accumulator.clear()
        apply(snapshot)
        selectedFlowID = nil
    }

    private func apply(_ snapshot: DesktopNetworkAccumulatorSnapshot) {
        flows = snapshot.flows
        droppedEventCount = snapshot.droppedEventCount
        if let selectedFlowID, !flows.contains(where: { $0.id == selectedFlowID }) {
            self.selectedFlowID = nil
        }
    }

    private func apply(_ update: ObserverUpdate, revision: UInt64) {
        guard revision == lifecycleRevision else { return }
        switch update {
        case .intercepting:
            // The stream opening does not mean the app is attached: only the topic's verified
            // reading leaves the relaunch banner.
            if case .requiresRelaunch = presentationState { break }
            if trafficState?.lifecycle == .failed { break }
            presentationState = .intercepting
        case let .snapshot(snapshot):
            apply(snapshot)
        case let .trafficState(state):
            trafficState = state
        case let .verified(state):
            trafficState = state
            switch state.lifecycle {
            case .reattachRequired:
                presentationState = .requiresRelaunch
            case .intercepting:
                if case .requiresRelaunch = presentationState { presentationState = .intercepting }
            case .failed where state.source == .debug:
                presentationState = .failed(Self.trafficFailedError(state))
            default:
                break
            }
        case let .reconnecting(attempt):
            presentationState = .reconnecting(attempt: attempt)
        case .trafficEnded:
            if let state = trafficState, state.source == .debug, state.lifecycle == .failed {
                presentationState = .failed(Self.trafficFailedError(state))
                return
            }
            presentationState = isVisible ? .ready : .inactive(intercepting: false)
            if isVisible, let applicationID { followTrafficChanges(applicationID: applicationID, revision: revision) }
        case let .failed(error):
            presentationState = .failed(error)
        case .finished:
            observerTask = nil
            verificationTask?.cancel()
            verificationTask = nil
            if isVisible, let applicationID, trafficState?.source == .debug, trafficState?.lifecycle == .failed {
                followTrafficChanges(applicationID: applicationID, revision: revision)
            }
        }
    }

    /// The traffic state once it reaches what `accepting` wants, from the daemon's
    /// `networkTraffic` observation: the daemon re-reads on its own signals, this only listens.
    /// Bounded by `maximumStatePollCount` × `pollInterval`; past that, one finite read decides.
    private func pollForTerminalLifecycle(
        expectedApplicationID: String?,
        accepting: @escaping @Sendable (DesktopNetworkTrafficState) -> Bool,
        revision: UInt64
    ) async throws -> DesktopNetworkTrafficState {
        let service = service
        let deviceID = deviceID
        let scheduler = scheduler
        let deadline = pollInterval * maximumStatePollCount
        let observed: DesktopNetworkTrafficState? = try await withThrowingTaskGroup(
            of: DesktopNetworkTrafficState?.self
        ) { group in
            group.addTask {
                for try await reading in await service.observeNetworkTraffic(deviceID: deviceID) {
                    guard case let .value(.success(state)) = reading else { continue }
                    if let expectedApplicationID,
                       state.isActive,
                       state.applicationID != expectedApplicationID
                    {
                        throw DesktopNetworkServiceError.responseApplicationMismatch
                    }
                    if accepting(state) { return state }
                }
                return nil
            }
            group.addTask {
                try await scheduler.sleep(deadline)
                return nil
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
        try Task.checkCancellation()
        guard revision == lifecycleRevision else { throw CancellationError() }
        if let observed { return observed }
        let state = try await service.networkTrafficState(deviceID: deviceID)
        if let expectedApplicationID, state.isActive, state.applicationID != expectedApplicationID {
            throw DesktopNetworkServiceError.responseApplicationMismatch
        }
        guard accepting(state) else { throw NetworkControllerError.stateTransitionTimedOut }
        return state
    }

    nonisolated static func capabilityUnavailableError(
        _ capability: DesktopNetworkCapability,
        platform: DesktopDevicePlatform
    ) -> PresentationError {
        if capability.configure.diagnostic?.code == "ios_http_unavailable" {
            return PresentationError(
                kind: .capability,
                localizationKey: "error.ios_http_unavailable",
                technicalCode: "ios_http_unavailable",
                retryable: false
            )
        }
        let physicalUnsupported = platform == .android && [
            capability.configure.diagnostic?.code,
            capability.probe.diagnostic?.code,
            capability.clear.diagnostic?.code,
        ].contains("physical_unsupported")
        let technicalCode = capability.configure.diagnostic?.code
            ?? capability.probe.diagnostic?.code
            ?? "network_capability_unavailable"
        return PresentationError(
            kind: .capability,
            localizationKey: physicalUnsupported
                ? "network.physical_unsupported.android"
                : "error.capability_unavailable",
            technicalCode: physicalUnsupported ? "physical_unsupported" : technicalCode,
            retryable: false
        )
    }
}

private extension NetworkController {
    enum ObserverUpdate: Sendable {
        case intercepting
        case snapshot(DesktopNetworkAccumulatorSnapshot)
        case trafficState(DesktopNetworkTrafficState)
        /// A periodic re-read of the attachment (proxy + CA on the device).
        case verified(DesktopNetworkTrafficState)
        case reconnecting(attempt: Int)
        case trafficEnded
        case failed(PresentationError)
        case finished
    }

    typealias ObserverUpdateHandler = @MainActor @Sendable (ObserverUpdate) -> Void

    /// How long verification ignores readings of another traffic before taking one as the end of
    /// this one. Joining a shared `networkTraffic` observation that lingered starts with its cached
    /// reading, which can be the previous traffic (or none) and up to a daemon read old.
    nonisolated static let verificationAdoptionGrace: Duration = .seconds(15)

    /// Follows the daemon's `networkTraffic` observation. Ends when the traffic is no longer this
    /// one (stopped, replaced): the event stream reports that. Readings of another traffic count
    /// only once this one was read, or past `verificationAdoptionGrace`; before that they are an
    /// older reading, not the end. A failed reading or a lost connection keeps the last state; the
    /// client below reconnects by itself.
    nonisolated static func runVerification(
        service: any DesktopNetworkServicing,
        deviceID: String,
        trafficID: String,
        update: ObserverUpdateHandler
    ) async {
        let subscribedAt = ContinuousClock.now
        var matched = false
        let observation = await service.observeNetworkTraffic(deviceID: deviceID)
        do {
            for try await observed in observation {
                switch observed {
                case let .value(.success(state)):
                    guard state.trafficID == trafficID else {
                        if matched || ContinuousClock.now - subscribedAt >= verificationAdoptionGrace {
                            DesktopLog.tools.debug(
                                "Network attachment follow ended: the traffic is no longer this one"
                            )
                            return
                        }
                        DesktopLog.tools.debug(
                            "Network attachment follow ignoring a reading of another traffic while this one is adopted"
                        )
                        continue
                    }
                    matched = true
                    await update(.verified(state))
                case let .value(.failure(error)):
                    DesktopLog.tools.debug(
                        "Network attachment re-read failed; keeping the last state: \(error: error)"
                    )
                case let .stale(error):
                    DesktopLog.tools.debug(
                        "Network attachment follow stale while the client reconnects: \(error: error)"
                    )
                case .current, .gap:
                    break
                }
            }
        } catch is CancellationError {
            DesktopLog.tools.debug("Network attachment follow cancelled")
        } catch {
            DesktopLog.tools.debug(
                "Network attachment follow ended: \(error: error)"
            )
        }
    }

    nonisolated static func runObserver(
        service: any DesktopNetworkServicing,
        accumulator: NetworkFlowAccumulator,
        deviceID: String,
        applicationID: String,
        trafficID: String,
        maximumReconnectCount: Int,
        reconnectBaseDelay: Duration,
        scheduler: DesktopNetworkScheduler,
        update: ObserverUpdateHandler
    ) async {
        var reconnectCount = 0

        while !Task.isCancelled {
            let subscription: DesktopNetworkEventSubscription
            do {
                subscription = try await service.openNetworkEvents(
                    deviceID: deviceID,
                    trafficID: trafficID
                )
                try Task.checkCancellation()
                guard subscription.deviceID == deviceID, subscription.trafficID == trafficID else {
                    throw DesktopNetworkServiceError.responseTrafficMismatch
                }
                await update(.intercepting)
            } catch is CancellationError {
                return
            } catch {
                let shouldContinue = await reconcileAfterObserverFailure(
                    error: error,
                    service: service,
                    deviceID: deviceID,
                    applicationID: applicationID,
                    trafficID: trafficID,
                    reconnectCount: &reconnectCount,
                    maximumReconnectCount: maximumReconnectCount,
                    reconnectBaseDelay: reconnectBaseDelay,
                    scheduler: scheduler,
                    update: update
                )
                if shouldContinue { continue }
                return
            }

            var terminalReason: DesktopNetworkStreamCloseReason?
            var streamFailure: (any Error)?
            await withTaskCancellationHandler {
                do {
                    for try await event in subscription.events {
                        try Task.checkCancellation()
                        switch event {
                        case let .event(_, event):
                            await update(.snapshot(await accumulator.ingest(event)))
                        case let .dropped(_, count):
                            await update(.snapshot(await accumulator.recordDropped(count)))
                        case let .closed(_, reason):
                            terminalReason = reason
                        }
                        if terminalReason != nil { break }
                    }
                } catch is CancellationError {
                    // The cancellation handler owns deterministic close below.
                } catch {
                    streamFailure = error
                }
            } onCancel: {
                Task {
                    do {
                        try await subscription.close()
                    } catch {
                        DesktopLog.tools.debug(
                            "Network observer cancellation close failed stream=\(subscription.streamID, privacy: .id) error=\(error: error)"
                        )
                    }
                }
            }

            do {
                try await subscription.close()
            } catch {
                DesktopLog.tools.debug(
                    "Network observer close failed stream=\(subscription.streamID, privacy: .id) error=\(error: error)"
                )
                if streamFailure == nil { streamFailure = error }
            }
            if Task.isCancelled { return }

            let reasonAllowsReconnect = terminalReason?.permitsReconnect ?? true
            let failure = streamFailure ?? NetworkControllerError.observerEnded(
                terminalReason ?? .disconnected
            )
            guard reasonAllowsReconnect else {
                await reconcileTerminalState(
                    service: service,
                    deviceID: deviceID,
                    applicationID: applicationID,
                    trafficID: trafficID,
                    update: update
                )
                return
            }

            let shouldContinue = await reconcileAfterObserverFailure(
                error: failure,
                service: service,
                deviceID: deviceID,
                applicationID: applicationID,
                trafficID: trafficID,
                reconnectCount: &reconnectCount,
                maximumReconnectCount: maximumReconnectCount,
                reconnectBaseDelay: reconnectBaseDelay,
                scheduler: scheduler,
                update: update
            )
            if !shouldContinue { return }
        }
    }

    nonisolated static func reconcileAfterObserverFailure(
        error: any Error,
        service: any DesktopNetworkServicing,
        deviceID: String,
        applicationID: String,
        trafficID: String,
        reconnectCount: inout Int,
        maximumReconnectCount: Int,
        reconnectBaseDelay: Duration,
        scheduler: DesktopNetworkScheduler,
        update: ObserverUpdateHandler
    ) async -> Bool {
        do {
            let state = try await service.networkTrafficState(deviceID: deviceID)
            try Task.checkCancellation()
            await update(.trafficState(state))
            if state.lifecycle == .failed, state.trafficID == trafficID {
                await update(.failed(trafficFailedError(state)))
                return false
            }
            guard state.lifecycle == .intercepting,
                  state.applicationID == applicationID,
                  state.trafficID == trafficID
            else {
                await update(.trafficEnded)
                return false
            }

            let mapped = presentationError(error)
            guard mapped.retryable || error is NetworkControllerError,
                  reconnectCount < maximumReconnectCount
            else {
                await update(.failed(mapped))
                return false
            }
            reconnectCount += 1
            await update(.reconnecting(attempt: reconnectCount))
            try await scheduler.sleep(reconnectDelay(
                attempt: reconnectCount,
                base: reconnectBaseDelay
            ))
            return !Task.isCancelled
        } catch is CancellationError {
            return false
        } catch {
            await update(.failed(presentationError(error)))
            return false
        }
    }

    nonisolated static func reconcileTerminalState(
        service: any DesktopNetworkServicing,
        deviceID: String,
        applicationID: String,
        trafficID: String,
        update: ObserverUpdateHandler
    ) async {
        do {
            let state = try await service.networkTrafficState(deviceID: deviceID)
            try Task.checkCancellation()
            await update(.trafficState(state))
            if state.lifecycle == .failed, state.trafficID == trafficID {
                await update(.failed(trafficFailedError(state)))
            } else if state.lifecycle == .intercepting,
               state.applicationID == applicationID,
               state.trafficID == trafficID
            {
                await update(.failed(presentationError(
                    NetworkControllerError.observerEnded(.clientRequest)
                )))
            } else {
                await update(.trafficEnded)
            }
        } catch is CancellationError {
            return
        } catch {
            await update(.failed(presentationError(error)))
        }
    }

    nonisolated static func reconnectDelay(attempt: Int, base: Duration) -> Duration {
        guard attempt > 1 else { return base }
        var delay = base
        for _ in 1..<min(attempt, 4) { delay += delay }
        return delay
    }

    nonisolated static func trafficIdentityMatches(
        _ state: DesktopNetworkTrafficState,
        applicationID: String
    ) -> Bool {
        state.applicationID == applicationID
            && state.trafficID?.isEmpty == false
    }

    nonisolated static func presentationError(_ error: any Error) -> PresentationError {
        if let error = error as? PresentationError { return error }
        if let error = error as? DesktopNetworkServiceError {
            return PresentationError(
                kind: .unexpected,
                localizationKey: "error.unexpected",
                technicalCode: error.technicalCode,
                retryable: error == .streamEndedWithoutTerminalEvent
                    || error == .localBufferOverflow
            )
        }
        if let error = error as? NetworkControllerError {
            return PresentationError(
                kind: .unexpected,
                localizationKey: error.localizationKey,
                technicalCode: error.technicalCode,
                retryable: error.isRetryable
            )
        }
        return PresentationError.map(error)
    }

    nonisolated static func identityConflictError() -> PresentationError {
        PresentationError(
            kind: .unexpected,
            localizationKey: "network.error.traffic_conflict",
            technicalCode: "network_traffic_identity_conflict",
            retryable: false
        )
    }

    nonisolated static func trafficFailedError(
        _ state: DesktopNetworkTrafficState
    ) -> PresentationError {
        PresentationError(
            kind: .unexpected,
            localizationKey: state.reason.flatMap(TrailErrorWording.reasonKey) ?? "network.error.traffic_failed",
            technicalCode: state.reason ?? "network_traffic_failed",
            retryable: true
        )
    }
}

enum NetworkControllerError: Error, Hashable, Sendable {
    case stateTransitionTimedOut
    case observerEnded(DesktopNetworkStreamCloseReason)

    var technicalCode: String {
        switch self {
        case .stateTransitionTimedOut: "network_state_transition_timeout"
        case let .observerEnded(reason): "network_observer_ended_\(reason.rawValue)"
        }
    }

    var localizationKey: LocalizedStringResource {
        switch self {
        case .stateTransitionTimedOut: "network.error.transition_timeout"
        case .observerEnded: "network.error.observer_ended"
        }
    }

    var isRetryable: Bool {
        switch self {
        case .stateTransitionTimedOut, .observerEnded:
            true
        }
    }
}
