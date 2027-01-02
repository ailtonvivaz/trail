import Foundation
import Observation
import TrailClient
import TrailLogging
import TrailMirror

@MainActor
@Observable
final class AccessibilityElementsController {
    private(set) var presentationState: AccessibilityElementsPresentationState = .idle
    private(set) var capability: DesktopAccessibilityCapability?
    private(set) var observation: DesktopAccessibilityObservation?
    private(set) var selectedNodeIndex: Int?
    private(set) var hoveredNodeIndex: Int?
    private(set) var refreshTier: AccessibilityRefreshTier = .responsive
    private(set) var lastError: PresentationError?
    /// The restart of a physical iPhone's silent accessibility service (D-AX-4), asked from the failure.
    private(set) var serviceRestart: AccessibilityServiceRestartPhase = .idle
    @ObservationIgnored private var restartTask: Task<Void, Never>?
    var query = ""
    /// Live: the topic keeps the tree current. Frozen: the last tree stays until `refresh()` reads the
    /// screen once. Each visit to the tab starts live.
    private(set) var isLive = true
    /// Bumped by each refresh of a frozen tree (the refresh symbol turns once).
    private(set) var refreshCount = 0
    private(set) var isRefreshing = false
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshGeneration: UInt64 = 0
    /// The layers the tree keeps beside the lean default (the filter menu), kept across launches.
    /// Changing them reads the tree again.
    var layers: Set<AccessibilityTreeLayer> = AccessibilityElementsController.storedLayers() {
        didSet {
            guard layers != oldValue else { return }
            UserDefaults.standard.set(
                AccessibilityTreeLayer.allCases.filter(layers.contains).map(\.rawValue),
                forKey: Self.layersDefaultsKey
            )
            guard presentationState != .idle else { return }
            if isLive { resubscribe() } else { refresh(restart: true) }
        }
    }
    private static let layersDefaultsKey = "accessibility.elements.layers"

    private static func storedLayers() -> Set<AccessibilityTreeLayer> {
        let raw = UserDefaults.standard.stringArray(forKey: layersDefaultsKey) ?? []
        return Set(raw.compactMap(AccessibilityTreeLayer.init(rawValue:)))
    }

    private let deviceID: String
    private let service: any DesktopAccessibilityServicing
    private var schedulerTask: Task<Void, Never>?
    @ObservationIgnored private var failurePauseTask: Task<Void, Never>?
    /// How long an unavailable tree may last before automatic refresh pauses.
    @ObservationIgnored private var failureTolerance = ObservedFailureTolerance()
    private var lifecycleRevision: UInt64 = 0
    /// The latest `follow()`, the only one whose end stops the tree.
    @ObservationIgnored private var visit: UInt64 = 0
    /// What showed before the connection dropped, put back when it reconnects unchanged.
    @ObservationIgnored private var beforeStale: (state: AccessibilityElementsPresentationState, error: PresentationError?)?
    private var selectedPoint: CGPoint?
    /// The element picked in the outline, so a live refresh keeps it even when its center now
    /// hits a different element (or it has no frame).
    private var selectedIdentity: NodeIdentity?
    private var hoveredPoint: CGPoint?
    /// The daemon reads at the Desktop's fastest cadence; it reads one tree at a time, so a slow
    /// device spaces its own reads instead of piling them up.
    static let observedIntervalMilliseconds = 250
    static let observedTier: AccessibilityRefreshTier = .fast
    private static let observationEnded = PresentationError(
        kind: .device,
        localizationKey: "error.device_unavailable",
        technicalCode: "observation_ended",
        retryable: true
    )

    init(deviceID: String, service: any DesktopAccessibilityServicing) {
        self.deviceID = deviceID
        self.service = service
    }

    var filteredNodes: [DesktopAccessibilityNode] {
        guard let observation else { return [] }
        return observation.nodes.filter { $0.matches(query: query) }
    }

    var selectedNode: DesktopAccessibilityNode? {
        guard let selectedNodeIndex else { return nil }
        return observation?.nodes.first { $0.index == selectedNodeIndex }
    }

    var hoveredNode: DesktopAccessibilityNode? {
        guard let hoveredNodeIndex else { return nil }
        return observation?.nodes.first { $0.index == hoveredNodeIndex }
    }

    /// Keeps the tree while the caller's task runs, and stops when it ends. A visit that began before this
    /// one ended keeps the tree: the older one leaves without stopping it.
    func follow() async {
        visit &+= 1
        let current = visit
        start()
        let (untilCancelled, continuation) = AsyncStream<Never>.makeStream()
        for await _ in untilCancelled {}
        continuation.finish()
        guard current == visit else { return }
        await stop()
    }

    func start() {
        guard schedulerTask == nil else { return }
        lifecycleRevision &+= 1
        let revision = lifecycleRevision
        presentationState = observation == nil ? .loading : .refreshing
        lastError = nil
        failureTolerance.reset()
        schedulerTask = Task { [weak self] in
            await self?.runScheduler(revision: revision)
        }
    }

    /// A new subscription with other parameters (the layers changed); not a reload: the topic
    /// itself keeps the tree current.
    private func resubscribe() {
        failurePauseTask?.cancel()
        failurePauseTask = nil
        schedulerTask?.cancel()
        schedulerTask = nil
        start()
    }

    /// Restarts the iPhone's accessibility service after `accessibility_service_unresponsive`. The daemon asks
    /// the person's yes once per Session; the click is that yes, so the call always carries it.
    /// A service that answers again reads the tree anew; one that does not says so.
    func restartAccessibilityService() {
        guard restartTask == nil else { return }
        let revision = lifecycleRevision
        serviceRestart = .restarting
        restartTask = Task { [weak self] in
            guard let self else { return }
            defer { restartTask = nil }
            do {
                let recovered = try await DeviceEffectConfirmation.run(confirmed: true) {
                    try await service.restartAccessibilityService(deviceID: deviceID)
                }
                guard revision == lifecycleRevision else { return }
                DesktopLog.tools.debug(
                    "Accessibility service restarted device=\(self.deviceID, privacy: .id) recovered=\(recovered, privacy: .public)"
                )
                serviceRestart = recovered ? .idle : .notRecovered
                if recovered { resubscribe() }
            } catch is CancellationError {
                DesktopLog.tools.debug("Accessibility service restart cancelled")
            } catch {
                guard revision == lifecycleRevision else { return }
                serviceRestart = .idle
                let mapped = PresentationError.map(error)
                DesktopLog.tools.debug(
                    "Accessibility service restart failed device=\(self.deviceID, privacy: .id) code=\(error: mapped)"
                )
                lastError = mapped
                presentationState = .failed(mapped)
            }
        }
    }

    func stop() async {
        lifecycleRevision &+= 1
        restartTask?.cancel()
        restartTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        isRefreshing = false
        isLive = true
        serviceRestart = .idle
        failurePauseTask?.cancel()
        failurePauseTask = nil
        beforeStale = nil
        let task = schedulerTask
        schedulerTask = nil
        task?.cancel()
        // Cleared before waiting: a visit that starts during the wait owns the state from then on.
        capability = nil
        observation = nil
        selectedNodeIndex = nil
        hoveredNodeIndex = nil
        selectedPoint = nil
        selectedIdentity = nil
        hoveredPoint = nil
        lastError = nil
        refreshTier = .responsive
        presentationState = .idle
        await task?.value
    }

    /// Live follows the screen; frozen closes the subscription (the daemon stops reading for this tab) and
    /// keeps the last tree.
    func setLive(_ live: Bool) {
        guard live != isLive else { return }
        isLive = live
        if live {
            refreshTask?.cancel()
            refreshTask = nil
            isRefreshing = false
            start()
        } else {
            freeze()
        }
        DesktopLog.tools.debug(
            "Accessibility tree live=\(live, privacy: .public) device=\(self.deviceID, privacy: .id)"
        )
    }

    private func freeze() {
        lifecycleRevision &+= 1
        failurePauseTask?.cancel()
        failurePauseTask = nil
        beforeStale = nil
        schedulerTask?.cancel()
        schedulerTask = nil
        refreshTier = .manual
        if observation == nil {
            // Frozen before the first tree arrived: read the screen once so the tab does not wait on nothing.
            refresh()
        } else if presentationState == .refreshing {
            presentationState = observation?.nodes.isEmpty == true ? .empty : .live
        }
    }

    /// Reads the screen once into a frozen tree.
    /// `restart` replaces a read in flight (the layers changed under it); otherwise a read in flight wins.
    func refresh(restart: Bool = false) {
        guard !isLive else { return }
        if refreshTask != nil {
            guard restart else { return }
            refreshTask?.cancel()
        }
        refreshCount &+= 1
        isRefreshing = true
        let revision = lifecycleRevision
        refreshGeneration &+= 1
        let generation = refreshGeneration
        refreshTask = Task { [weak self] in
            guard let self else { return }
            defer {
                // A cancelled read that unwinds late must not clear the read that replaced it.
                if generation == refreshGeneration {
                    refreshTask = nil
                    isRefreshing = false
                }
            }
            do {
                let next = try await service.captureAccessibilityObservation(deviceID: deviceID, include: layers)
                guard revision == lifecycleRevision, generation == refreshGeneration, !isLive else { return }
                apply(next)
            } catch is CancellationError {
                DesktopLog.tools.debug("Accessibility tree refresh cancelled")
            } catch {
                guard revision == lifecycleRevision, generation == refreshGeneration, !isLive else { return }
                let mapped = PresentationError.map(error)
                DesktopLog.tools.debug(
                    "Accessibility tree refresh failed device=\(self.deviceID, privacy: .id) code=\(error: mapped)"
                )
                lastError = mapped
                // The frozen tree stands (the live toggle stays on screen to go back); with none, the failure shows.
                if observation == nil { presentationState = .failed(mapped) }
            }
        }
    }

    func hover(at normalizedPoint: CGPoint?) {
        hoveredPoint = normalizedPoint
        hoveredNodeIndex = normalizedPoint.flatMap { point in
            observation.flatMap { Self.node(at: point, in: $0)?.index }
        }
    }

    func select(at normalizedPoint: CGPoint) {
        selectedPoint = normalizedPoint
        selectedIdentity = nil
        selectedNodeIndex = observation.flatMap { Self.node(at: normalizedPoint, in: $0)?.index }
    }

    func select(nodeIndex: Int?) {
        guard let nodeIndex else {
            selectedNodeIndex = nil
            selectedPoint = nil
            selectedIdentity = nil
            return
        }
        guard let observation,
              let node = observation.nodes.first(where: { $0.index == nodeIndex })
        else { return }
        selectedNodeIndex = node.index
        selectedPoint = Self.normalizedCenter(of: node, in: observation.geometry)
        selectedIdentity = NodeIdentity(node)
    }

    nonisolated static func node(
        at normalizedPoint: CGPoint,
        in observation: DesktopAccessibilityObservation
    ) -> DesktopAccessibilityNode? {
        guard (0...1).contains(normalizedPoint.x), (0...1).contains(normalizedPoint.y) else { return nil }
        let viewport = observation.geometry
        let screenPoint = CGPoint(
            x: viewport.viewportX + normalizedPoint.x * viewport.viewportWidth,
            y: viewport.viewportY + normalizedPoint.y * viewport.viewportHeight
        )
        return observation.nodes
            .filter { node in
                guard let frame = node.frame,
                      frame.width > 0,
                      frame.height > 0
                else { return false }
                return frame.contains(screenPoint)
            }
            .min { lhs, rhs in
                if lhs.depth != rhs.depth { return lhs.depth > rhs.depth }
                let lhsArea = lhs.frame.map { $0.width * $0.height } ?? .greatestFiniteMagnitude
                let rhsArea = rhs.frame.map { $0.width * $0.height } ?? .greatestFiniteMagnitude
                if lhsArea != rhsArea { return lhsArea < rhsArea }
                return lhs.index < rhs.index
            }
    }

    nonisolated static func normalizedCenter(
        of node: DesktopAccessibilityNode,
        in geometry: MirrorScreenGeometry
    ) -> CGPoint? {
        guard let frame = node.frame,
              geometry.viewportWidth > 0,
              geometry.viewportHeight > 0
        else { return nil }
        return CGPoint(
            x: (frame.midX - geometry.viewportX) / geometry.viewportWidth,
            y: (frame.midY - geometry.viewportY) / geometry.viewportHeight
        )
    }

    private func runScheduler(revision: UInt64) async {
        await loadCapabilityIfNeeded()
        guard revision == lifecycleRevision, !Task.isCancelled else { return }
        if let capability, !capability.canCaptureTree {
            // Not final: a device that just booted reports the tree unavailable before its accessibility is up.
            // The topic below says when the tree comes (and when it stays unavailable); the capability is read
            // again with its next reading.
            presentationState = .unavailable(Self.capabilityError(capability.tree))
            self.capability = nil
        }
        await observe(revision: revision)
    }

    /// A failed read is retried with the topic's next reading (see `observe`); the tree topic
    /// itself says when the tree is unavailable.
    private func loadCapabilityIfNeeded() async {
        guard capability == nil else { return }
        do {
            let loaded = try await service.accessibilityCapability(deviceID: deviceID)
            // A stopped subscription leaves nothing behind.
            guard !Task.isCancelled else { return }
            capability = loaded
        } catch {
            DesktopLog.tools.debug(
                "Accessibility capability read failed; retried with the next reading code=\(error: error)"
            )
        }
    }

    /// One subscription to the daemon's `accessibilityTree` topic: the daemon reads the tree once
    /// per shared observation and only sends it when it changed. The client reconnects and
    /// resubscribes by itself; this loop never reopens it.
    private func observe(revision: UInt64) async {
        refreshTier = Self.observedTier
        let readings = await service.observeAccessibilityTree(
            deviceID: deviceID,
            include: layers,
            intervalMilliseconds: Self.observedIntervalMilliseconds
        )
        do {
            for try await observed in readings {
                try Task.checkCancellation()
                guard revision == lifecycleRevision else { return }
                if case .value = observed {
                    failureTolerance.recordReading()
                    if capability == nil {
                        await loadCapabilityIfNeeded()
                        guard revision == lifecycleRevision else { return }
                    }
                }
                switch observed {
                case let .value(.available(next)):
                    apply(next)
                case let .value(.unavailable(error)):
                    showUnavailableReading(error, revision: revision)
                case let .stale(error):
                    // The last tree stands while the client reconnects.
                    if beforeStale == nil { beforeStale = (presentationState, lastError) }
                    lastError = error
                    presentationState = observation == nil ? .loading : .refreshing
                    DesktopLog.tools.debug(
                        "Accessibility observation stale device=\(self.deviceID, privacy: .id) code=\(error: error)"
                    )
                case .current:
                    // Reconnected and nothing changed: what showed before the drop stands.
                    if let beforeStale {
                        presentationState = beforeStale.state
                        lastError = beforeStale.error
                        self.beforeStale = nil
                    }
                case .gap:
                    DesktopLog.tools.debug("Accessibility observation reported a gap; the next value replaces it")
                }
            }
            guard !Task.isCancelled, revision == lifecycleRevision else {
                DesktopLog.tools.debug("Accessibility observation cancelled")
                return
            }
            // The daemon ended the subscription for good (device gone, source ended): the failure
            // shows; opening the tab again subscribes anew.
            DesktopLog.tools.debug("Accessibility observation ended device=\(self.deviceID, privacy: .id)")
            endObservation(after: lastError ?? Self.observationEnded)
        } catch is CancellationError {
            DesktopLog.tools.debug("Accessibility observation loop cancelled")
        } catch {
            guard revision == lifecycleRevision else { return }
            let mapped = PresentationError.map(error)
            DesktopLog.tools.debug(
                "Accessibility observation failed device=\(self.deviceID, privacy: .id) code=\(error: mapped)"
            )
            lastError = mapped
            endObservation(after: mapped)
        }
    }

    private func apply(_ next: DesktopAccessibilityObservation) {
        failurePauseTask?.cancel()
        failurePauseTask = nil
        beforeStale = nil
        // A new Session generation can carry the same rows: republishing an unchanged tree
        // rebuilds the outline and blinks it.
        if observation?.nodes != next.nodes || observation?.geometry != next.geometry {
            observation = next
            resolvePointers(in: next)
        }
        lastError = nil
        let settled: AccessibilityElementsPresentationState = next.nodes.isEmpty ? .empty : .live
        if presentationState != settled { presentationState = settled }
        DesktopLog.tools.debug(
            "Accessibility observation device=\(self.deviceID, privacy: .id) nodes=\(next.nodes.count, privacy: .public)"
        )
    }

    /// An unavailable reading. A lasting one is not resent (the daemon only sends changes), so
    /// the tolerance is a deadline: no available tree within
    /// `failureTolerance.pauseDelay` (about three reads of this device, at least 3 s) shows the
    /// failure. The subscription stays open: the next available reading replaces it.
    private func showUnavailableReading(_ mapped: PresentationError, revision: UInt64) {
        beforeStale = nil
        lastError = mapped
        DesktopLog.tools.debug(
            "Accessibility tree unavailable device=\(self.deviceID, privacy: .id) code=\(error: mapped)"
        )
        guard mapped.retryable else {
            presentationState = .failed(mapped)
            return
        }
        presentationState = observation == nil ? .loading : .refreshing
        guard failurePauseTask == nil else { return }
        let delay = failureTolerance.pauseDelay
        failurePauseTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                DesktopLog.tools.debug("Accessibility failure deadline cancelled")
                return
            }
            guard let self, revision == self.lifecycleRevision, let lastError = self.lastError else { return }
            self.failurePauseTask = nil
            self.presentationState = .failed(lastError)
            DesktopLog.tools.debug(
                "Accessibility tree still unavailable device=\(self.deviceID, privacy: .id) code=\(error: lastError)"
            )
        }
    }

    /// The subscription is over for good: the failure shows.
    private func endObservation(after error: PresentationError) {
        failurePauseTask?.cancel()
        failurePauseTask = nil
        refreshTier = .manual
        presentationState = .failed(error)
        schedulerTask = nil
        DesktopLog.tools.debug(
            "Accessibility observation ended device=\(self.deviceID, privacy: .id) code=\(error: error)"
        )
    }

    private func resolvePointers(in observation: DesktopAccessibilityObservation) {
        if let selectedIdentity,
           let same = observation.nodes.filter({ NodeIdentity($0) == selectedIdentity })
               .min(by: { abs($0.index - (selectedNodeIndex ?? 0)) < abs($1.index - (selectedNodeIndex ?? 0)) }) {
            selectedNodeIndex = same.index
        } else {
            selectedNodeIndex = selectedPoint.flatMap { Self.node(at: $0, in: observation)?.index }
        }
        hoveredNodeIndex = hoveredPoint.flatMap { Self.node(at: $0, in: observation)?.index }
    }

    private static func capabilityError(
        _ availability: DesktopToolOperationAvailability
    ) -> PresentationError {
        PresentationError(
            kind: .capability,
            localizationKey: "error.capability_unavailable",
            technicalCode: availability.diagnostic?.code ?? "accessibility_tree_unavailable",
            retryable: false
        )
    }

    /// What makes an element the same one across two reads of the screen.
    private struct NodeIdentity: Equatable {
        let depth: Int
        let role: String?
        let label: String?
        let identifier: String?

        init(_ node: DesktopAccessibilityNode) {
            depth = node.depth
            role = node.role
            label = node.label
            identifier = node.identifier
        }
    }
}

/// Where the restart of the iPhone's accessibility service stands (D-AX-4).
enum AccessibilityServiceRestartPhase: Equatable, Sendable {
    case idle
    case restarting
    /// The service was restarted but did not answer within the daemon's wait.
    case notRecovered
}
