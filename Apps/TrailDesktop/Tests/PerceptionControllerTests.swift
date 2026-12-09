import Foundation
import Testing
import TrailMirror
@testable import TrailDesktop

@Suite("Desktop Perception", .serialized)
@MainActor
struct PerceptionControllerTests {
    @Test("Projection preserves hierarchy and promotes invalid parent relationships")
    func hierarchyProjection() throws {
        let roots = PerceptionTree.project([
            element(id: "root", stableID: "stable-root", label: "Screen"),
            element(id: "child", stableID: "stable-child", parentID: "root", depth: 1, label: "Form"),
            element(id: "leaf", stableID: "stable-leaf", parentID: "child", depth: 2, label: "Submit"),
            element(id: "orphan", stableID: "stable-orphan", parentID: "missing", depth: 7, label: "Orphan"),
            element(id: "cycle-a", stableID: "stable-cycle-a", parentID: "cycle-b", label: "Cycle A"),
            element(id: "cycle-b", stableID: "stable-cycle-b", parentID: "cycle-a", label: "Cycle B"),
            element(id: "child", stableID: "stable-duplicate", parentID: nil, label: "Duplicate ID"),
        ])

        #expect(roots.map(\.element.id) == ["root", "orphan", "cycle-a", "cycle-b"])
        let root = try #require(roots.first)
        let child = try #require(root.children?.first)
        let leaf = try #require(child.children?.first)
        #expect(child.element.id == "child")
        #expect(leaf.element.id == "leaf")
        #expect(roots[1].element.id == "orphan")
    }

    @Test("Search retains the ancestor path instead of flattening results")
    func searchRetainsAncestors() throws {
        let roots = PerceptionTree.project([
            element(id: "root", stableID: "stable-root", label: "Screen"),
            element(id: "child", stableID: "stable-child", parentID: "root", depth: 1, label: "Checkout Form"),
            element(id: "leaf", stableID: "stable-leaf", parentID: "child", depth: 2, label: "Submit order"),
            element(id: "other", stableID: "stable-other", parentID: "root", depth: 1, label: "Cancel"),
        ])

        let filtered = PerceptionTree.filter(roots, query: "submit button")
        let root = try #require(filtered.first)
        let child = try #require(root.children?.first)
        let leaf = try #require(child.children?.first)
        #expect(filtered.count == 1)
        #expect(root.element.id == "root")
        #expect(child.element.id == "child")
        #expect(leaf.element.id == "leaf")
        #expect(root.children?.count == 1)
    }

    @Test("Refresh policy follows latency and failure tiers")
    func refreshPolicy() {
        var policy = PerceptionRefreshPolicy()
        #expect(policy.record(durationMilliseconds: 120) == .fast)
        #expect(policy.recordFailure() == .fast)
        #expect(policy.recordFailure() == .fast)
        #expect(policy.recordFailure() == .manual)

        var slow = PerceptionRefreshPolicy()
        #expect(slow.record(durationMilliseconds: 800) == .slow)
        #expect(slow.record(durationMilliseconds: 1_700) == .manual)
    }

    @Test("Mirror hit testing prefers the deepest and smallest resident element")
    func mirrorHitTesting() throws {
        let snapshot = DesktopPerceptionSnapshot(
            id: "spatial-snapshot",
            applicationID: "app.example",
            geometry: geometry,
            quality: "complete",
            truncated: false,
            elements: [
                element(
                    id: "root",
                    stableID: "stable-root",
                    depth: 0,
                    label: "Screen",
                    frame: CGRect(x: 0, y: 0, width: 100, height: 200)
                ),
                element(
                    id: "container",
                    stableID: "stable-container",
                    parentID: "root",
                    depth: 1,
                    label: "Form",
                    frame: CGRect(x: 10, y: 20, width: 70, height: 100)
                ),
                element(
                    id: "button",
                    stableID: "stable-button",
                    parentID: "container",
                    depth: 2,
                    label: "Continue",
                    frame: CGRect(x: 20, y: 30, width: 20, height: 30)
                ),
            ],
            semanticFingerprint: "spatial"
        )

        let selected = try #require(PerceptionController.element(
            at: CGPoint(x: 0.25, y: 0.2),
            in: snapshot
        ))
        #expect(selected.id == "button")
        #expect(PerceptionController.element(at: CGPoint(x: 1.1, y: 0.2), in: snapshot) == nil)
    }

    @Test("Mirror hover and selection resolve from the resident snapshot")
    func mirrorSelection() async throws {
        let spatialSnapshot = DesktopPerceptionSnapshot(
            id: "spatial-snapshot",
            applicationID: "app.example",
            geometry: geometry,
            quality: "complete",
            truncated: false,
            elements: [
                element(
                    id: "button",
                    stableID: "stable-button",
                    label: "Continue",
                    frame: CGRect(x: 20, y: 30, width: 20, height: 30)
                ),
            ],
            semanticFingerprint: "spatial"
        )
        let service = PerceptionServiceSpy(snapshots: [spatialSnapshot])
        let controller = PerceptionController(deviceID: "ios:one", service: service)
        await controller.setTarget(applicationID: "app.example")
        #expect(await eventually { controller.snapshot != nil })

        let point = CGPoint(x: 0.25, y: 0.2)
        controller.hover(at: point)
        #expect(controller.hoveredElementID == "button")
        controller.query = "hidden by search"
        controller.select(at: point)
        #expect(controller.selectedElementID == "button")
        #expect(controller.query.isEmpty)
        controller.hover(at: nil)
        #expect(controller.hoveredElementID == nil)

        await controller.stop()
        #expect(controller.hoveredElementID == nil)
    }

    @Test("Live snapshots preserve selection by stable identity and stop releases the subscription")
    func liveSelectionAndStop() async {
        let first = snapshot(
            id: "snapshot-one",
            element: element(id: "ephemeral-one", stableID: "stable-button", label: "Continue")
        )
        let second = snapshot(
            id: "snapshot-two",
            element: element(id: "ephemeral-two", stableID: "stable-button", label: "Continue")
        )
        let service = PerceptionServiceSpy(snapshots: [first, second])
        let controller = PerceptionController(deviceID: "ios:one", service: service)

        await controller.setTarget(applicationID: "app.example")
        #expect(await eventually { controller.snapshot?.id == first.id })
        controller.select(elementID: "ephemeral-one")
        #expect(await eventually { controller.snapshot?.id == second.id })
        #expect(controller.selectedElementID == "ephemeral-two")
        #expect(controller.selectedElement?.stableID == "stable-button")
        #expect(await service.maximumConcurrentSubscriptions() == 1)

        await controller.stop()
        #expect(controller.presentationState == .idle)
        #expect(controller.snapshot == nil)
        #expect(controller.selectedElementID == nil)
    }

    @Test("One transient failure on a slow device keeps the live tree")
    func transientFailureKeepsTheTreeLive() async {
        let first = snapshot(
            id: "snapshot-one",
            element: element(id: "one", stableID: "stable-button", label: "Continue")
        )
        let second = snapshot(
            id: "snapshot-two",
            element: element(id: "two", stableID: "stable-button", label: "Continue")
        )
        let transient = PresentationError(
            kind: .device,
            localizationKey: "error.device_unavailable",
            technicalCode: "perception_read_timeout",
            retryable: true
        )
        // A device reading in about 900 ms fails once, then reads again well past one second.
        let service = PerceptionReadingsSpy(readings: [
            (.zero, .available(first)),
            (.milliseconds(900), .unavailable(transient)),
            (.milliseconds(1_500), .available(second)),
        ])
        let controller = PerceptionController(deviceID: "ios:one", service: service)

        await controller.setTarget(applicationID: "app.example")
        #expect(await eventually(attempts: 500) { controller.snapshot?.id == second.id })
        #expect(controller.presentationState == .live)
        #expect(controller.refreshTier == PerceptionController.observedTier)
        #expect(controller.lastError == nil)
        await controller.stop()
    }

    @Test("Stopping an inactive Perception tool restores mirror device input")
    func inactiveToolRestoresMirrorInput() async {
        let controller = PerceptionController(
            deviceID: "ios:one",
            service: PerceptionServiceSpy(snapshots: [])
        )

        await controller.setTarget(applicationID: nil)
        #expect(controller.presentationState == .requiresApplication)

        await controller.stop()

        #expect(controller.presentationState == .idle)
        let policy = MirrorInteractionPolicy(
            accessibilityInspecting: false,
            perceptionInspecting: controller.presentationState != .idle
        )
        #expect(policy.route(.pointerBegan) == .device)
        #expect(policy.route(.type) == .device)
    }
}

/// Plays the daemon's `perception` topic: each snapshot is one changed value, `spacing` apart,
/// and the subscription stays open until the controller drops it.
private actor PerceptionServiceSpy: DesktopPerceptionServicing {
    private let snapshots: [DesktopPerceptionSnapshot]
    private let spacing: Duration
    private var liveSubscriptions = 0
    private var maximumSubscriptions = 0

    init(snapshots: [DesktopPerceptionSnapshot], spacing: Duration = .milliseconds(200)) {
        self.snapshots = snapshots
        self.spacing = spacing
    }

    func observePerception(
        deviceID _: String,
        applicationID _: String,
        intervalMilliseconds _: Int
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopPerceptionReading>, any Error> {
        liveSubscriptions += 1
        maximumSubscriptions = max(maximumSubscriptions, liveSubscriptions)
        let (stream, continuation) = AsyncThrowingStream<DesktopObserved<DesktopPerceptionReading>, any Error>
            .makeStream()
        let snapshots = self.snapshots
        let spacing = self.spacing
        let feed = Task {
            for (index, snapshot) in snapshots.enumerated() {
                if index > 0 {
                    do {
                        try await Task.sleep(for: spacing)
                    } catch {
                        return
                    }
                }
                continuation.yield(.value(.available(snapshot)))
            }
        }
        continuation.onTermination = { _ in
            feed.cancel()
            Task { await self.subscriptionEnded() }
        }
        return stream
    }

    private func subscriptionEnded() {
        liveSubscriptions -= 1
    }

    func maximumConcurrentSubscriptions() -> Int { maximumSubscriptions }
}

/// Plays the daemon's `perception` topic from a script: each reading after its own delay, then
/// the subscription stays open until the controller drops it.
private actor PerceptionReadingsSpy: DesktopPerceptionServicing {
    private let readings: [(delay: Duration, reading: DesktopPerceptionReading)]

    init(readings: [(delay: Duration, reading: DesktopPerceptionReading)]) {
        self.readings = readings
    }

    func observePerception(
        deviceID _: String,
        applicationID _: String,
        intervalMilliseconds _: Int
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopPerceptionReading>, any Error> {
        let (stream, continuation) = AsyncThrowingStream<DesktopObserved<DesktopPerceptionReading>, any Error>
            .makeStream()
        let readings = self.readings
        let feed = Task {
            for (delay, reading) in readings {
                if delay > .zero {
                    do {
                        try await Task.sleep(for: delay)
                    } catch {
                        return
                    }
                }
                continuation.yield(.value(reading))
            }
        }
        continuation.onTermination = { _ in feed.cancel() }
        return stream
    }
}

@MainActor
private func eventually(
    attempts: Int = 120,
    condition: @MainActor () -> Bool
) async -> Bool {
    for _ in 0..<attempts {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

private func snapshot(
    id: String,
    element: DesktopPerceptionElement
) -> DesktopPerceptionSnapshot {
    DesktopPerceptionSnapshot(
        id: id,
        applicationID: "app.example",
        geometry: geometry,
        quality: "complete",
        truncated: false,
        elements: [element],
        semanticFingerprint: id
    )
}

private func element(
    id: String,
    stableID: String,
    parentID: String? = nil,
    depth: Int = 0,
    role: String = "button",
    label: String,
    frame: CGRect = CGRect(x: 10, y: 20, width: 30, height: 40)
) -> DesktopPerceptionElement {
    DesktopPerceptionElement(
        id: id,
        stableID: stableID,
        parentID: parentID,
        depth: depth,
        role: role,
        platformRole: "Button",
        accessibilityIdentifier: nil,
        label: label,
        title: nil,
        value: nil,
        placeholder: nil,
        frame: frame,
        enabled: true,
        focused: false,
        selected: false
    )
}

private let geometry = MirrorScreenGeometry(
    viewportX: 0,
    viewportY: 0,
    viewportWidth: 100,
    viewportHeight: 200,
    pixelWidth: 200,
    pixelHeight: 400,
    scale: 2,
    orientation: "portrait",
    physicalOrientation: nil
)
