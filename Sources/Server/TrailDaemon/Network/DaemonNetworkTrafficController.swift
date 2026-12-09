import Foundation
import TrailInstallation
import TrailRuntime
import TrailTools

protocol NetworkProxyServing: Sendable {
    func start() async throws -> NetworkProxyServerEndpoint
    func probe() async -> NetworkProxyServerProbe
    func applyNetworkCondition(_ condition: NetworkCondition) async throws -> NetworkConditionRuntimeState
    func clearNetworkCondition() async throws -> NetworkConditionRuntimeState
    func currentNetworkCondition() async throws -> NetworkConditionRuntimeState
    func reconcileNetworkCondition() async throws -> NetworkConditionRuntimeState
    func stop() async
}

extension NetworkProxyServer: NetworkProxyServing {}

actor DaemonNetworkTrafficController {
    typealias ProxyFactory = @Sendable (
        @escaping NetworkProxyEventSink,
        @escaping NetworkProxyDroppedEventSink,
        NetworkTrafficArtifactStore
    ) throws -> any NetworkProxyServing

    /// Finds the app's React Native inspector for this session, or nil when Trail cannot tell.
    typealias ReactNativeLocating = @Sendable (
        _ applicationID: String,
        _ access: DeviceSessionAccess
    ) async -> ReactNativeInspectorLocator.Located?

    typealias ReactNativeSourceFactory = @Sendable (
        _ target: MetroTarget,
        _ endpoint: MetroEndpoint,
        _ artifactStore: NetworkTrafficArtifactStore,
        _ eventSink: @escaping NetworkProxyEventSink,
        _ droppedSink: @escaping NetworkProxyDroppedEventSink,
        _ relocate: @escaping ReactNativeTrafficSource.Relocate
    ) -> ReactNativeTrafficSource

    /// One source per traffic, chosen when it starts: a React Native app in
    /// Debug with a reachable Metro is read from its JavaScript; anything else uses the proxy.
    private enum TrafficSource: Sendable {
        case proxy(any NetworkProxyServing)
        case reactNative(ReactNativeTrafficSource)
    }

    private struct ActiveTraffic: Sendable {
        var state: NetworkTrafficState
        let openedSession: DaemonRuntimeService.OpenedSession
        let source: TrafficSource

        var proxyServer: (any NetworkProxyServing)? {
            if case let .proxy(server) = source { server } else { nil }
        }
    }

    private enum Entry: Sendable {
        case transition(NetworkTrafficState)
        case active(ActiveTraffic)

        var state: NetworkTrafficState {
            switch self {
            case let .transition(state): state
            case let .active(traffic): traffic.state
            }
        }
    }

    private let runtimeService: DaemonRuntimeService
    private let broker: NetworkEventBroker
    private let dataDirectory: URL
    private let artifactRegistry: NetworkTrafficArtifactRegistry
    private let logger: TrailLogger
    private let proxyFactory: ProxyFactory
    private let locateReactNative: ReactNativeLocating
    private let reactNativeSourceFactory: ReactNativeSourceFactory
    private var entries: [DeviceID: Entry] = [:] {
        didSet { notifyChanges(from: oldValue) }
    }
    private let changeSignal = ChangeSignal<DeviceID>()
    private var closing = false
    private var terminationRequests: Set<DeviceID> = []
    private var transitionWaiters: [CheckedContinuation<Void, Never>] = []
    private var deviceTransitionWaiters: [DeviceID: [CheckedContinuation<Void, Never>]] = [:]

    init(
        runtimeService: DaemonRuntimeService,
        broker: NetworkEventBroker,
        dataDirectory: URL,
        logger: TrailLogger = TrailLogger(.daemon, "network-traffic"),
        proxyFactory: ProxyFactory? = nil,
        locateReactNative: ReactNativeLocating? = nil,
        reactNativeSourceFactory: ReactNativeSourceFactory? = nil,
    ) {
        self.runtimeService = runtimeService
        self.broker = broker
        self.dataDirectory = dataDirectory
        artifactRegistry = NetworkTrafficArtifactRegistry(
            directory: TrailPaths(dataHome: dataDirectory).networkTraffic,
            logger: logger
        )
        self.logger = logger
        let authorityStore = NetworkProxyCertificateAuthorityStore(
            storageDirectory: TrailPaths(dataHome: dataDirectory).certificateAuthority
                .appendingPathComponent("network-proxy", isDirectory: true),
        )
        self.proxyFactory = proxyFactory ?? { sink, droppedSink, artifactStore in
            try NetworkProxyServer(
                certificateAuthority: authorityStore.load(),
                artifactStore: artifactStore,
                eventSink: sink,
                droppedEventSink: droppedSink,
            )
        }
        self.locateReactNative = locateReactNative ?? { applicationID, access in
            do {
                return try await runtimeService.locateReactNative(applicationID: applicationID, using: access)
            } catch {
                // A platform without React Native support, or a host tool failure: use the proxy.
                TrailLogger(.daemon, "network-traffic").debug(
                    "React Native lookup failed; network traffic uses the proxy",
                    ["error.type": .type(of: error)]
                )
                return nil
            }
        }
        let sourceLogger = logger
        let inspectorConnect = runtimeService.inspectorConnect
        self.reactNativeSourceFactory = reactNativeSourceFactory ?? { target, endpoint, store, sink, dropped, relocate in
            ReactNativeTrafficSource(
                target: target, endpoint: endpoint, artifactStore: store,
                eventSink: sink, droppedSink: dropped, logger: sourceLogger,
                connect: inspectorConnect, relocate: relocate
            )
        }
    }

    /// Signals when the device's traffic state changes (start, stop, a lifecycle or attachment
    /// change, the JavaScript inspector connecting or losing its socket), so the `networkTraffic`
    /// and `reactNative` topics re-read on the change. Open connection counts are not signaled:
    /// they move with every request and are read on the observer's safety interval.
    nonisolated func changes(for deviceID: DeviceID) -> AsyncStream<Void> {
        changeSignal.changes(for: deviceID)
    }

    private func notifyChanges(from previous: [DeviceID: Entry]) {
        for deviceID in Set(previous.keys).union(entries.keys)
        where Self.materiallyDiffers(previous[deviceID]?.state, entries[deviceID]?.state) {
            changeSignal.notify(deviceID)
        }
    }

    /// Everything a reader of the state sees except `openConnectionCount`.
    static func materiallyDiffers(_ old: NetworkTrafficState?, _ new: NetworkTrafficState?) -> Bool {
        guard let old, let new else { return (old == nil) != (new == nil) }
        return old.lifecycle != new.lifecycle
            || old.trafficID != new.trafficID
            || old.applicationID != new.applicationID
            || old.sessionID != new.sessionID
            || old.generation != new.generation
            || old.proxy != new.proxy
            || old.mechanism != new.mechanism
            || old.caInstalled != new.caInstalled
            || old.requiresRelaunch != new.requiresRelaunch
            || old.verified != new.verified
            || old.reason != new.reason
            || old.source != new.source
            || old.inspector != new.inspector
    }

    func start(
        deviceID: DeviceID,
        request: NetworkTrafficStartRequest,
        owner: SessionOwnerRequest,
    ) async throws -> NetworkTrafficState {
        guard !closing else { throw unavailable() }
        if let existing = entries[deviceID] {
            if case let .active(traffic) = existing,
               traffic.state.applicationID == request.applicationID,
               request.trafficID == nil || request.trafficID == traffic.state.trafficID
            {
                return try await refresh(traffic, deviceID: deviceID)
            }
            // Traffic read from another app's JavaScript left nothing on the device (no proxy, no
            // certificate, no relaunch): picking another app replaces it. A proxy traffic still has
            // to be stopped first, since it changed the device.
            if case let .active(traffic) = existing, case .reactNative = traffic.source, request.trafficID == nil {
                Self.logger.debug(
                    "JavaScript traffic of another app replaced",
                    [
                        "previous.app": .hash(traffic.state.applicationID ?? ""),
                        "app": .hash(request.applicationID),
                    ]
                )
                _ = await stop(deviceID: deviceID)
                return try await start(deviceID: deviceID, request: request, owner: owner)
            }
            throw TrailError(
                code: .claimConflict,
                message: "A Network traffic already owns this device.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)],
            )
        }

        let trafficID = request.trafficID ?? UUID().uuidString.lowercased()
        if entries.values.contains(where: { $0.state.trafficID == trafficID }) {
            throw TrailError(
                code: .claimConflict,
                message: "A Network traffic ID is already active.",
                details: [.init(key: "trafficId", value: trafficID)]
            )
        }
        let artifactStore = try await artifactRegistry.openTraffic(trafficID)
        entries[deviceID] = .transition(NetworkTrafficState(
            deviceID: deviceID,
            lifecycle: .starting,
            trafficID: trafficID,
            applicationID: request.applicationID,
        ))

        var openedSession: DaemonRuntimeService.OpenedSession?
        var proxyServer: (any NetworkProxyServing)?
        var reactNativeSource: ReactNativeTrafficSource?
        var reactNativeRefusal: String?
        var brokerActivated = false
        var guestConfigured = false
        do {
            let opened = try await runtimeService.openSession(deviceID: deviceID, owner: owner)
            openedSession = opened
            try requireOpen(deviceID: deviceID)

            try await broker.activate(deviceID: deviceID, trafficID: trafficID)
            brokerActivated = true
            let eventBroker = broker
            let eventSink: NetworkProxyEventSink = { event in
                    do {
                        try await eventBroker.publish(
                            event,
                            deviceID: deviceID,
                            trafficID: trafficID,
                        )
                    } catch {
                        Self.logger.debug(
                            "Network traffic event could not be published",
                            [
                                "traffic": .id(trafficID),
                                "error.type": .type(of: error),
                            ]
                        )
                    }
                }
            let droppedSink: NetworkProxyDroppedEventSink = { count in
                    await eventBroker.publishDropped(
                        count: count,
                        deviceID: deviceID,
                        trafficID: trafficID,
                    )
                }

            let reactNative = try await startReactNative(
                deviceID: deviceID,
                trafficID: trafficID,
                applicationID: request.applicationID,
                opened: opened,
                artifactStore: artifactStore,
                eventSink: eventSink,
                droppedSink: droppedSink,
            )
            reactNativeRefusal = reactNative.refusal
            if let (state, source) = reactNative.started {
                reactNativeSource = source
                try requireOpen(deviceID: deviceID)
                entries[deviceID] = .active(ActiveTraffic(state: state, openedSession: opened, source: .reactNative(source)))
                resumeTransitionWaitersIfReady()
                return state
            }

            let server = try proxyFactory(eventSink, droppedSink, artifactStore)
            proxyServer = server
            let endpoint = try await server.start()
            try requireOpen(deviceID: deviceID)

            let certificatePath = try persistCertificate(
                endpoint.certificateAuthorityPEM,
            )
            let guestProxyHost = Self.guestProxyHost(
                for: deviceID,
                listenerHost: endpoint.host,
            )
            let configuration = try await runtimeService.configureNetworkProxy(
                NetworkProxyConfiguration(
                    host: guestProxyHost,
                    port: endpoint.port,
                    caCertificatePath: certificatePath.path,
                    trafficID: trafficID,
                    applicationID: request.applicationID,
                ),
                using: opened.handle.access,
            )
            guestConfigured = true
            try requireOpen(deviceID: deviceID)

            let lifecycle: NetworkTrafficLifecycle = configuration.requiresRelaunch
                ? .reattachRequired
                : .intercepting
            let state = NetworkTrafficState(
                deviceID: deviceID,
                lifecycle: lifecycle,
                trafficID: trafficID,
                applicationID: request.applicationID,
                sessionID: opened.snapshot.sessionID,
                generation: opened.snapshot.generation,
                proxy: configuration.proxy,
                mechanism: configuration.mechanism,
                caInstalled: configuration.caInstalled,
                requiresRelaunch: configuration.requiresRelaunch,
                verified: configuration.requiresRelaunch ? false : nil,
                reason: configuration.requiresRelaunch
                    ? "network-app-relaunch-required"
                    : nil,
                source: .proxy,
            )
            entries[deviceID] = .active(ActiveTraffic(
                state: state,
                openedSession: opened,
                source: .proxy(server),
            ))
            resumeTransitionWaitersIfReady()
            return state
        } catch {
            if guestConfigured, let openedSession {
                do {
                    _ = try await runtimeService.clearNetworkProxy(
                        using: openedSession.handle.access,
                    )
                } catch {
                    logger.debug(
                        "Network guest rollback failed after traffic start failure",
                        [
                            "traffic": .id(trafficID),
                            "device": .public(deviceID),
                            "error.type": .type(of: error),
                        ]
                    )
                }
            }
            if let proxyServer { await proxyServer.stop() }
            if let reactNativeSource { await reactNativeSource.stop() }
            if brokerActivated {
                await broker.closeTraffic(
                    deviceID: deviceID,
                    trafficID: trafficID,
                    reason: .invalidated,
                )
            }
            if let openedSession {
                await openedSession.handle.close()
            }
            entries.removeValue(forKey: deviceID)
            terminationRequests.remove(deviceID)
            resumeTransitionWaitersIfReady()
            resumeDeviceTransitionWaitersIfReady(deviceID: deviceID)
            // The app is React Native but refused its JavaScript network: say so, or the proxy's
            // own failure would hide why Trail did not read through Metro.
            if let reactNativeRefusal, let trailError = error as? TrailError {
                throw TrailError(
                    code: trailError.code,
                    message: trailError.message + " React Native network through Metro was refused first: \(reactNativeRefusal)",
                    retryable: trailError.retryable,
                    details: trailError.details + [.init(key: "reactNativeRefusal", value: reactNativeRefusal)],
                    causes: trailError.causes
                )
            }
            throw error
        }
    }

    /// Starts the JavaScript source when the app is React Native in Debug with a reachable Metro.
    /// Returns nil to fall back to the proxy (not React Native, no Metro, refused, or failed).
    private func startReactNative(
        deviceID: DeviceID,
        trafficID: String,
        applicationID: String,
        opened: DaemonRuntimeService.OpenedSession,
        artifactStore: NetworkTrafficArtifactStore,
        eventSink: @escaping NetworkProxyEventSink,
        droppedSink: @escaping NetworkProxyDroppedEventSink,
    ) async throws -> (started: (NetworkTrafficState, ReactNativeTrafficSource)?, refusal: String?) {
        let access = opened.handle.access
        let located = await locateReactNative(applicationID, access)
        // Another debugger took the app: its traffic is still JavaScript, waiting for Reconnect.
        // The proxy would change the device for an app Trail reads from Metro.
        if located?.status.state == .displaced {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Another debugger took this app's JavaScript; reconnect to read its traffic.",
                details: [
                    .init(key: "applicationId", value: applicationID),
                    .init(key: "reason", value: "inspector_displaced"),
                ]
            )
        }
        guard let located,
              located.status.state == .connected,
              let target = located.target,
              let endpoint = located.status.metro
        else { return (nil, nil) }
        let locate = locateReactNative
        let source = reactNativeSourceFactory(target, endpoint, artifactStore, eventSink, droppedSink) {
            guard let again = await locate(applicationID, access),
                  again.status.state == .connected,
                  let target = again.target,
                  let endpoint = again.status.metro
            else { return nil }
            return (target, endpoint)
        }
        // The inspector connecting or losing its socket changes what the topics read.
        let changeSignal = changeSignal
        await source.observeStatusChanges { changeSignal.notify(deviceID) }
        do {
            try await source.start()
        } catch {
            logger.debug(
                "React Native network could not attach; using the proxy",
                [
                    "traffic": .id(trafficID),
                    "target": .id(target.id),
                    "error.type": .type(of: error),
                ]
            )
            await source.stop()
            let refusal = if case let CDPError.remote(_, message) = error { message } else { String(describing: error) }
            return (nil, String(refusal.prefix(256)))
        }
        let status = await source.status()
        let state = NetworkTrafficState(
            deviceID: deviceID,
            lifecycle: .intercepting,
            trafficID: trafficID,
            applicationID: applicationID,
            sessionID: opened.snapshot.sessionID,
            generation: opened.snapshot.generation,
            mechanism: Self.reactNativeMechanism,
            requiresRelaunch: false,
            verified: true,
            source: .javascript,
            inspector: NetworkTrafficInspector(
                endpoint: status.endpoint.description,
                targetID: status.targetID,
                reactNativeVersion: status.reactNativeVersion
            ),
        )
        return ((state, source), nil)
    }

    static let reactNativeMechanism = "react-native-inspector"

    /// Android Emulator routes this reserved address to the host loopback where the proxy listens.
    /// The Simulator shares the host network. A physical iOS device's route belongs to its own network
    /// tool provider. A physical Android device refuses (`physical_unsupported`) and never reaches
    /// this host.
    private static func guestProxyHost(
        for deviceID: DeviceID,
        listenerHost: String,
    ) -> String {
        switch deviceID.namespace {
        case .androidEmulator: "10.0.2.2"
        case .iOSSimulator, .iOSDevice, .androidDevice: listenerHost
        }
    }

    func state(deviceID: DeviceID) async throws -> NetworkTrafficState {
        guard let entry = entries[deviceID] else {
            return NetworkTrafficState(deviceID: deviceID, lifecycle: .off)
        }
        switch entry {
        case let .transition(state):
            return state
        case let .active(traffic):
            return try await refresh(traffic, deviceID: deviceID)
        }
    }

    func readBody(
        trafficID: String,
        reference: NetworkBodyReference
    ) async throws -> Data {
        let store = try await artifactRegistry.existingTraffic(trafficID)
        return try await store.readBody(reference)
    }

    func exportHAR(trafficID: String) async throws -> Data {
        let store = try await artifactRegistry.existingTraffic(trafficID)
        return try await store.exportHAR()
    }

    func backfill(trafficID: String, limit: Int) async throws -> [NetworkEvent] {
        let store = try await artifactRegistry.existingTraffic(trafficID)
        return try await store.backfill(limit: limit)
    }

    func applyCondition(
        trafficID: String,
        condition: NetworkCondition
    ) async throws -> NetworkConditionState {
        let state = try await conditionProxy(trafficID: trafficID).applyNetworkCondition(condition)
        return try publicConditionState(state, trafficID: trafficID)
    }

    func clearCondition(trafficID: String) async throws -> NetworkConditionState {
        let state = try await conditionProxy(trafficID: trafficID).clearNetworkCondition()
        return try publicConditionState(state, trafficID: trafficID)
    }

    func conditionState(trafficID: String) async throws -> NetworkConditionState {
        let state = try await conditionProxy(trafficID: trafficID).currentNetworkCondition()
        return try publicConditionState(state, trafficID: trafficID)
    }

    func reconcileCondition(trafficID: String) async throws -> NetworkConditionState {
        let state = try await conditionProxy(trafficID: trafficID).reconcileNetworkCondition()
        return try publicConditionState(state, trafficID: trafficID)
    }

    func stop(deviceID: DeviceID) async -> NetworkTrafficState {
        guard let entry = entries[deviceID] else {
            return NetworkTrafficState(deviceID: deviceID, lifecycle: .off)
        }
        guard case let .active(traffic) = entry else {
            terminationRequests.insert(deviceID)
            entries[deviceID] = .transition(NetworkTrafficState(
                deviceID: deviceID,
                lifecycle: .stopping,
                trafficID: entry.state.trafficID,
                applicationID: entry.state.applicationID,
                sessionID: entry.state.sessionID,
                generation: entry.state.generation,
                proxy: entry.state.proxy,
                mechanism: entry.state.mechanism,
                caInstalled: entry.state.caInstalled,
                requiresRelaunch: entry.state.requiresRelaunch,
                verified: entry.state.verified,
                openConnectionCount: entry.state.openConnectionCount,
                reason: "network-traffic-stop-requested",
                source: entry.state.source,
                inspector: entry.state.inspector,
            ))
            await waitForDeviceTransition(deviceID: deviceID)
            return NetworkTrafficState(deviceID: deviceID, lifecycle: .off)
        }

        entries[deviceID] = .transition(state(from: traffic, lifecycle: .stopping))
        let cleanupReason = await cleanUp(traffic, terminal: .trafficStopped)
        entries.removeValue(forKey: deviceID)
        terminationRequests.remove(deviceID)
        resumeTransitionWaitersIfReady()
        resumeDeviceTransitionWaitersIfReady(deviceID: deviceID)
        return NetworkTrafficState(
            deviceID: deviceID,
            lifecycle: .off,
            reason: cleanupReason,
        )
    }

    func shutdown() async {
        guard !closing else {
            await waitForTransitions()
            return
        }
        closing = true
        await waitForTransitions()
        let traffic = entries.compactMap { key, entry -> (DeviceID, ActiveTraffic)? in
            guard case let .active(traffic) = entry else { return nil }
            return (key, traffic)
        }
        entries.removeAll(keepingCapacity: false)
        for (_, traffic) in traffic {
            _ = await cleanUp(traffic, terminal: .daemonShutdown)
        }
        resumeTransitionWaitersIfReady()
    }

    private func refresh(
        _ traffic: ActiveTraffic,
        deviceID: DeviceID,
    ) async throws -> NetworkTrafficState {
        guard case let .proxy(proxyServer) = traffic.source else {
            return await refreshReactNative(traffic, deviceID: deviceID)
        }
        let hostProbe = await proxyServer.probe()
        let trafficID = traffic.state.trafficID ?? ""
        let applicationID = traffic.state.applicationID ?? ""
        let guestProbe = try await runtimeService.probeNetworkProxy(
            NetworkProxyProbeRequest(
                trafficID: trafficID,
                applicationID: applicationID,
            ),
            using: traffic.openedSession.handle.access,
        )
        let verified = hostProbe.running && guestProbe.verified
        let lifecycle: NetworkTrafficLifecycle = verified ? .intercepting : .reattachRequired
        let reason = hostProbe.running
            ? (guestProbe.reason ?? (verified ? nil : "network-attachment-unverified"))
            : "network-proxy-not-running"
        let refreshed = NetworkTrafficState(
            deviceID: deviceID,
            lifecycle: lifecycle,
            trafficID: traffic.state.trafficID,
            applicationID: traffic.state.applicationID,
            sessionID: traffic.state.sessionID,
            generation: traffic.state.generation,
            proxy: traffic.state.proxy,
            mechanism: traffic.state.mechanism,
            caInstalled: traffic.state.caInstalled,
            // Settled once the attachment is verified after the relaunch (B7): a flag left on kept
            // clients showing "relaunch" over a traffic that was already intercepting.
            requiresRelaunch: verified ? false : traffic.state.requiresRelaunch,
            verified: verified,
            openConnectionCount: hostProbe.openConnectionCount,
            reason: reason,
            source: .proxy,
        )
        store(refreshed, for: traffic, deviceID: deviceID)
        return refreshed
    }

    /// A JavaScript traffic stays `intercepting` while it reconnects after an app relaunch or a
    /// Metro restart; `verified` false and the reason say it is momentarily detached.
    private func refreshReactNative(_ traffic: ActiveTraffic, deviceID: DeviceID) async -> NetworkTrafficState {
        guard case let .reactNative(source) = traffic.source else { return traffic.state }
        let status = await source.status()
        let refreshed = NetworkTrafficState(
            deviceID: deviceID,
            lifecycle: .intercepting,
            trafficID: traffic.state.trafficID,
            applicationID: traffic.state.applicationID,
            sessionID: traffic.state.sessionID,
            generation: traffic.state.generation,
            mechanism: traffic.state.mechanism,
            requiresRelaunch: false,
            verified: status.connected,
            reason: status.connected ? nil : "react-native-inspector-reconnecting",
            source: .javascript,
            inspector: NetworkTrafficInspector(
                endpoint: status.endpoint.description,
                targetID: status.targetID,
                reactNativeVersion: status.reactNativeVersion
            ),
        )
        store(refreshed, for: traffic, deviceID: deviceID)
        return refreshed
    }

    private func store(_ refreshed: NetworkTrafficState, for traffic: ActiveTraffic, deviceID: DeviceID) {
        if !closing,
           case let .active(current) = entries[deviceID],
           current.state.trafficID == traffic.state.trafficID
        {
            entries[deviceID] = .active(ActiveTraffic(
                state: refreshed,
                openedSession: traffic.openedSession,
                source: traffic.source,
            ))
        }
    }

    /// Network conditions are shaped in the proxy; a JavaScript traffic has none.
    private func conditionProxy(trafficID: String) throws -> any NetworkProxyServing {
        let traffic = try activeTraffic(trafficID: trafficID)
        guard let server = traffic.proxyServer else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Network conditions need the proxy; this traffic reads the app's JavaScript through Metro.",
                details: [
                    .init(key: "trafficId", value: trafficID),
                    .init(key: "source", value: NetworkTrafficSource.javascript.rawValue),
                ]
            )
        }
        return server
    }

    private func activeTraffic(trafficID: String) throws -> ActiveTraffic {
        for entry in entries.values {
            guard entry.state.trafficID == trafficID else { continue }
            if case let .active(traffic) = entry { return traffic }
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Network condition is unavailable while the traffic is transitioning.",
                retryable: true,
                details: [.init(key: "trafficId", value: trafficID)]
            )
        }
        throw TrailError(
            code: .targetNotFound,
            message: "Network traffic was not found.",
            details: [.init(key: "trafficId", value: trafficID)]
        )
    }

    private func publicConditionState(
        _ state: NetworkConditionRuntimeState,
        trafficID: String
    ) throws -> NetworkConditionState {
        try NetworkConditionState(
            trafficID: trafficID,
            condition: state.condition,
            generation: state.generation
        )
    }

    private func cleanUp(
        _ traffic: ActiveTraffic,
        terminal: NetworkEventStreamCloseReason,
    ) async -> String? {
        var reason: String?
        if case let .reactNative(source) = traffic.source {
            await source.stop()
        } else { do {
            _ = try await runtimeService.clearNetworkProxy(
                using: traffic.openedSession.handle.access,
            )
        } catch {
            reason = "network-guest-cleanup-failed"
            logger.debug(
                "Network guest cleanup failed",
                [
                    "traffic": .private(traffic.state.trafficID ?? "unknown"),
                    "device": .public(traffic.state.deviceID),
                    "error.type": .type(of: error),
                ]
            )
        }
        await traffic.proxyServer?.stop()
        }
        if let trafficID = traffic.state.trafficID {
            await broker.closeTraffic(
                deviceID: traffic.state.deviceID,
                trafficID: trafficID,
                reason: terminal,
            )
        }
        await traffic.openedSession.handle.close()
        return reason
    }

    private func state(
        from traffic: ActiveTraffic,
        lifecycle: NetworkTrafficLifecycle,
    ) -> NetworkTrafficState {
        NetworkTrafficState(
            deviceID: traffic.state.deviceID,
            lifecycle: lifecycle,
            trafficID: traffic.state.trafficID,
            applicationID: traffic.state.applicationID,
            sessionID: traffic.state.sessionID,
            generation: traffic.state.generation,
            proxy: traffic.state.proxy,
            mechanism: traffic.state.mechanism,
            caInstalled: traffic.state.caInstalled,
            requiresRelaunch: traffic.state.requiresRelaunch,
            verified: traffic.state.verified,
            openConnectionCount: traffic.state.openConnectionCount,
            reason: traffic.state.reason,
            source: traffic.state.source,
            inspector: traffic.state.inspector,
        )
    }

    private func persistCertificate(_ pem: String) throws -> URL {
        let directory = TrailPaths(dataHome: dataDirectory).certificateAuthority
            .appendingPathComponent("network-proxy", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("root-cert.pem", isDirectory: false)
        try Data(pem.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path,
        )
        return url
    }

    private func requireOpen(deviceID: DeviceID) throws {
        guard !closing else { throw unavailable() }
        guard !terminationRequests.contains(deviceID) else {
            throw TrailError(
                code: .cancelled,
                message: "Network traffic start was stopped before attachment completed.",
            )
        }
    }

    private func unavailable() -> TrailError {
        TrailError(
            code: .daemonUnavailable,
            message: "The daemon is stopping Network traffic admission.",
            retryable: true,
        )
    }

    private func waitForTransitions() async {
        guard entries.values.contains(where: {
            if case .transition = $0 { return true }
            return false
        }) else { return }
        await withCheckedContinuation { continuation in
            transitionWaiters.append(continuation)
        }
    }

    private func resumeTransitionWaitersIfReady() {
        guard !entries.values.contains(where: {
            if case .transition = $0 { return true }
            return false
        }) else { return }
        let waiters = transitionWaiters
        transitionWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func waitForDeviceTransition(deviceID: DeviceID) async {
        guard let entry = entries[deviceID], case .transition = entry else { return }
        await withCheckedContinuation { continuation in
            deviceTransitionWaiters[deviceID, default: []].append(continuation)
        }
    }

    private func resumeDeviceTransitionWaitersIfReady(deviceID: DeviceID) {
        if let entry = entries[deviceID], case .transition = entry { return }
        let waiters = deviceTransitionWaiters.removeValue(forKey: deviceID) ?? []
        for waiter in waiters {
            waiter.resume()
        }
    }

    private nonisolated static let logger = TrailLogger(.daemon, "network-traffic.events")
}
