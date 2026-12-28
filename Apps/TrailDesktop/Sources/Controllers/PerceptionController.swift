import Foundation
import Observation
import TrailLogging

@MainActor
@Observable
final class PerceptionController {
    private(set) var availability: CapabilityAvailability = .unknown
    private(set) var presentationState: PerceptionPresentationState = .idle
    private(set) var snapshot: DesktopPerceptionSnapshot?
    private(set) var selectedElementID: String?
    private(set) var hoveredElementID: String?
    private(set) var refreshTier: PerceptionRefreshTier = .responsive
    private(set) var lastError: PresentationError?
    var query = ""
    var overlaysVisible = true

    private let deviceID: String
    private let service: any DesktopPerceptionServicing
    private var schedulerTask: Task<Void, Never>?
    @ObservationIgnored private var failurePauseTask: Task<Void, Never>?
    /// How long an unavailable tree may last before automatic refresh pauses.
    @ObservationIgnored private var failureTolerance = ObservedFailureTolerance()
    private var lifecycleRevision: UInt64 = 0
    /// What showed before the connection dropped, put back when it reconnects unchanged.
    @ObservationIgnored private var beforeStale: (state: PerceptionPresentationState, error: PresentationError?)?
    private var applicationID: String?
    private var selectedStableID: String?
    private var hoveredPoint: CGPoint?

    /// The daemon reads at the Desktop's fastest cadence; it reads one tree at a time, so a slow
    /// device spaces its own reads instead of piling them up.
    static let observedIntervalMilliseconds = 250
    static let observedTier: PerceptionRefreshTier = .fast
    private static let observationEnded = PresentationError(
        kind: .device,
        localizationKey: "error.device_unavailable",
        technicalCode: "observation_ended",
        retryable: true
    )

    init(deviceID: String, service: any DesktopPerceptionServicing) {
        self.deviceID = deviceID
        self.service = service
    }

    var tree: [PerceptionTreeNode] {
        PerceptionTree.project(snapshot?.elements ?? [])
    }

    var filteredTree: [PerceptionTreeNode] {
        PerceptionTree.filter(tree, query: query)
    }

    var selectedElement: DesktopPerceptionElement? {
        guard let selectedElementID else { return nil }
        return snapshot?.elements.first(where: { $0.id == selectedElementID })
    }

    var hoveredElement: DesktopPerceptionElement? {
        guard let hoveredElementID else { return nil }
        return snapshot?.elements.first(where: { $0.id == hoveredElementID })
    }

    func select(elementID: String?) {
        guard let elementID else {
            selectedElementID = nil
            selectedStableID = nil
            return
        }
        guard let element = snapshot?.elements.first(where: { $0.id == elementID }) else { return }
        selectedElementID = element.id
        selectedStableID = element.stableID
    }

    func hover(at normalizedPoint: CGPoint?) {
        hoveredPoint = normalizedPoint
        hoveredElementID = normalizedPoint.flatMap { point in
            snapshot.flatMap { Self.element(at: point, in: $0)?.id }
        }
    }

    func select(at normalizedPoint: CGPoint) {
        guard let snapshot,
              let element = Self.element(at: normalizedPoint, in: snapshot)
        else {
            select(elementID: nil)
            return
        }
        // A direct spatial selection must always be revealable in the hierarchy.
        // A stale search could otherwise hide the matching element and its ancestors.
        query = ""
        select(elementID: element.id)
    }

    nonisolated static func element(
        at normalizedPoint: CGPoint,
        in snapshot: DesktopPerceptionSnapshot
    ) -> DesktopPerceptionElement? {
        guard (0...1).contains(normalizedPoint.x),
              (0...1).contains(normalizedPoint.y),
              snapshot.geometry.viewportWidth > 0,
              snapshot.geometry.viewportHeight > 0
        else { return nil }

        let screenPoint = CGPoint(
            x: snapshot.geometry.viewportX + normalizedPoint.x * snapshot.geometry.viewportWidth,
            y: snapshot.geometry.viewportY + normalizedPoint.y * snapshot.geometry.viewportHeight
        )
        return snapshot.elements.enumerated()
            .filter { _, element in
                element.frame.width > 0
                    && element.frame.height > 0
                    && element.frame.contains(screenPoint)
            }
            .min { lhs, rhs in
                if lhs.element.depth != rhs.element.depth {
                    return lhs.element.depth > rhs.element.depth
                }
                let lhsArea = lhs.element.frame.width * lhs.element.frame.height
                let rhsArea = rhs.element.frame.width * rhs.element.frame.height
                if lhsArea != rhsArea { return lhsArea < rhsArea }
                return lhs.offset < rhs.offset
            }?
            .element
    }

    func setTarget(applicationID: String?) async {
        guard self.applicationID != applicationID || schedulerTask == nil else { return }
        let targetChanged = self.applicationID != applicationID
        await cancelScheduler()
        self.applicationID = applicationID
        if targetChanged {
            snapshot = nil
            select(elementID: nil)
            hover(at: nil)
            query = ""
        }
        guard applicationID != nil else {
            availability = .unknown
            presentationState = .requiresApplication
            lastError = nil
            refreshTier = .responsive
            return
        }
        startScheduler()
    }

    func refreshNow() async {
        guard applicationID != nil else {
            presentationState = .requiresApplication
            return
        }
        await cancelScheduler()
        startScheduler()
    }

    /// An instance has one immutable application. Unmounting its inspector must release
    /// the input route synchronously, even if a subscription is still unwinding.
    func inspectInstance(_ id: String?) {
        _ = withdrawScheduler()
        resetTarget()
        guard let id else { return }
        applicationID = id
        startScheduler()
    }

    func stop() async {
        let task = withdrawScheduler()
        resetTarget()
        await task?.value
    }

    private func resetTarget() {
        applicationID = nil
        snapshot = nil
        select(elementID: nil)
        hover(at: nil)
        query = ""
        availability = .unknown
        presentationState = .idle
        refreshTier = .responsive
        lastError = nil
    }

    private func startScheduler() {
        guard schedulerTask == nil, let applicationID else { return }
        lifecycleRevision &+= 1
        let revision = lifecycleRevision
        presentationState = snapshot == nil ? .loading : .refreshing
        lastError = nil
        refreshTier = Self.observedTier
        beforeStale = nil
        failureTolerance.reset()
        schedulerTask = Task { [weak self] in
            await self?.observe(applicationID: applicationID, revision: revision)
        }
    }

    private func cancelScheduler() async {
        await withdrawScheduler()?.value
    }

    private func withdrawScheduler() -> Task<Void, Never>? {
        lifecycleRevision &+= 1
        failurePauseTask?.cancel()
        failurePauseTask = nil
        let task = schedulerTask
        schedulerTask = nil
        task?.cancel()
        return task
    }

    /// One subscription to the daemon's `perception` topic: the daemon reads the tree once per
    /// shared observation and only sends it when it changed, so every value here is applied. The
    /// client reconnects and resubscribes by itself; this loop never reopens it.
    private func observe(applicationID: String, revision: UInt64) async {
        let readings = await service.observePerception(
            deviceID: deviceID,
            applicationID: applicationID,
            intervalMilliseconds: Self.observedIntervalMilliseconds
        )
        do {
            for try await observed in readings {
                try Task.checkCancellation()
                guard revision == lifecycleRevision else { return }
                if case .value = observed { failureTolerance.recordReading() }
                switch observed {
                case let .value(.available(next)):
                    apply(next, applicationID: applicationID)
                case let .value(.unavailable(error)):
                    guard continueAfterFailure(error, applicationID: applicationID, revision: revision) else {
                        return
                    }
                case let .stale(error):
                    // The last tree stands while the client reconnects.
                    if beforeStale == nil { beforeStale = (presentationState, lastError) }
                    lastError = error
                    presentationState = snapshot == nil ? .loading : .refreshing
                    DesktopLog.tools.debug(
                        "Perception observation stale device=\(self.deviceID, privacy: .id) code=\(error: error)"
                    )
                case .current:
                    // Reconnected and nothing changed: what showed before the drop stands.
                    if let beforeStale {
                        presentationState = beforeStale.state
                        lastError = beforeStale.error
                        self.beforeStale = nil
                    }
                case .gap:
                    DesktopLog.tools.debug("Perception observation reported a gap; the next value replaces it")
                }
            }
            guard !Task.isCancelled, revision == lifecycleRevision else {
                DesktopLog.tools.debug("Perception observation cancelled")
                return
            }
            // The daemon ended the subscription for good (device gone, source ended): automatic
            // refresh stops, as after repeated failures; Refresh subscribes again.
            DesktopLog.tools.debug(
                "Perception observation ended device=\(self.deviceID, privacy: .id) app=\(applicationID, privacy: .hash)"
            )
            pauseAutomaticRefresh(after: lastError ?? Self.observationEnded)
        } catch is CancellationError {
            DesktopLog.tools.debug("Perception observation loop cancelled")
        } catch {
            guard revision == lifecycleRevision else { return }
            let mapped = PresentationError.map(error)
            DesktopLog.tools.debug(
                "Perception observation failed device=\(self.deviceID, privacy: .id) app=\(applicationID, privacy: .hash) code=\(error: mapped)"
            )
            lastError = mapped
            pauseAutomaticRefresh(after: mapped)
        }
    }

    private func apply(_ next: DesktopPerceptionSnapshot, applicationID: String) {
        failurePauseTask?.cancel()
        failurePauseTask = nil
        beforeStale = nil
        snapshot = next
        availability = .available
        lastError = nil
        resolveSelection(in: next)
        resolveHover(in: next)
        presentationState = next.elements.isEmpty ? .empty : .live
        DesktopLog.tools.debug(
            "Perception snapshot device=\(self.deviceID, privacy: .id) app=\(applicationID, privacy: .hash) elements=\(next.elements.count, privacy: .public)"
        )
    }

    /// An unavailable reading. A lasting one is not resent (the daemon only sends changes), so
    /// the old "three failed reads stop automatic refresh" became a deadline: no available tree
    /// within `failureTolerance.pauseDelay` (about three reads of this device, at least 3 s)
    /// pauses, like the third failure did. A non-retryable failure ends the subscription at once.
    /// Returns false when the subscription must end now.
    private func continueAfterFailure(
        _ mapped: PresentationError,
        applicationID: String,
        revision: UInt64
    ) -> Bool {
        beforeStale = nil
        lastError = mapped
        if mapped.kind == .capability {
            availability = .unavailable(mapped)
        }
        DesktopLog.tools.debug(
            "Perception unavailable device=\(self.deviceID, privacy: .id) app=\(applicationID, privacy: .hash) code=\(error: mapped)"
        )
        guard mapped.retryable else {
            refreshTier = .manual
            presentationState = mapped.kind == .capability ? .unavailable(mapped) : .failed(mapped)
            schedulerTask = nil
            return false
        }
        if snapshot == nil {
            presentationState = .loading
        }
        guard failurePauseTask == nil else { return true }
        let delay = failureTolerance.pauseDelay
        failurePauseTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                DesktopLog.tools.debug("Perception failure deadline cancelled")
                return
            }
            guard let self, revision == self.lifecycleRevision, let lastError = self.lastError else { return }
            self.failurePauseTask = nil
            self.lifecycleRevision &+= 1
            self.schedulerTask?.cancel()
            self.pauseAutomaticRefresh(after: lastError)
        }
        return true
    }

    /// Automatic refresh stops: the tree that was shown stays (latency paused), else the failure
    /// shows. Refresh starts a new subscription.
    private func pauseAutomaticRefresh(after error: PresentationError) {
        failurePauseTask?.cancel()
        failurePauseTask = nil
        refreshTier = .manual
        if snapshot != nil, error.retryable {
            presentationState = .latencyPaused
        } else if error.kind == .capability {
            presentationState = .unavailable(error)
        } else {
            presentationState = .failed(error)
        }
        schedulerTask = nil
        DesktopLog.tools.debug(
            "Perception automatic refresh paused device=\(self.deviceID, privacy: .id) code=\(error: error)"
        )
    }

    private func resolveSelection(in snapshot: DesktopPerceptionSnapshot) {
        guard let selectedStableID else { return }
        guard let element = snapshot.elements.first(where: { $0.stableID == selectedStableID }) else {
            select(elementID: nil)
            return
        }
        selectedElementID = element.id
    }

    private func resolveHover(in snapshot: DesktopPerceptionSnapshot) {
        hoveredElementID = hoveredPoint.flatMap { Self.element(at: $0, in: snapshot)?.id }
    }
}
