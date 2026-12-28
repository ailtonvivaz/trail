import AppKit
import Foundation
import SwiftUI
import Testing
import TrailClient
import TrailMirror
@testable import TrailDesktop

@Suite("Desktop Accessibility")
struct AccessibilityControllerTests {
    @Test("Refresh policy selects the measured latency tier")
    func refreshPolicyTiers() {
        var fast = AccessibilityRefreshPolicy()
        #expect(fast.record(durationMilliseconds: 138) == .fast)

        var responsive = AccessibilityRefreshPolicy()
        #expect(responsive.record(durationMilliseconds: 420) == .responsive)

        var slow = AccessibilityRefreshPolicy()
        #expect(slow.record(durationMilliseconds: 900) == .slow)

        var manual = AccessibilityRefreshPolicy()
        #expect(manual.record(durationMilliseconds: 1_600) == .slow)
        #expect(manual.record(durationMilliseconds: 1_700) == .slow)
        #expect(manual.record(durationMilliseconds: 1_650) == .manual)
        #expect(manual.recordFailure() == .manual)
    }

    @Test("One slow read among normal ones keeps the tree live")
    func slowOutlierStaysLive() {
        var policy = AccessibilityRefreshPolicy()
        #expect(policy.record(durationMilliseconds: 2_400) == .slow)
        for _ in 0..<4 { _ = policy.record(durationMilliseconds: 950) }
        #expect(policy.record(durationMilliseconds: 1_800) == .slow)
    }

    @Test("Three consecutive failures pause automatic refresh")
    func failuresPauseRefresh() {
        var policy = AccessibilityRefreshPolicy()
        #expect(policy.recordFailure() == .responsive)
        #expect(policy.recordFailure() == .responsive)
        #expect(policy.recordFailure() == .manual)
    }

    @Test("An unavailable tree pauses only after about three reads of the device, never under 3 s")
    func failureToleranceFollowsReadSpacing() {
        #expect(ObservedFailureTolerance.pauseDelay(lastGap: nil) == .seconds(3))
        #expect(ObservedFailureTolerance.pauseDelay(lastGap: .milliseconds(250)) == .seconds(3))
        #expect(ObservedFailureTolerance.pauseDelay(lastGap: .milliseconds(1_400)) == .milliseconds(4_200))
        #expect(ObservedFailureTolerance.pauseDelay(lastGap: .seconds(60)) == .seconds(15))

        var tolerance = ObservedFailureTolerance()
        let start = ContinuousClock.now
        tolerance.recordReading(at: start)
        #expect(tolerance.lastGap == nil)
        #expect(tolerance.pauseDelay == .seconds(3))
        tolerance.recordReading(at: start + .seconds(2))
        #expect(tolerance.lastGap == .seconds(2))
        #expect(tolerance.pauseDelay == .seconds(6))
        tolerance.reset()
        #expect(tolerance.pauseDelay == .seconds(3))
    }

    @Test("Point resolution chooses the deepest then smallest node in one observation")
    func resolvesMostSpecificNode() throws {
        let observation = accessibilityObservation(nodes: [
            accessibilityNode(index: 0, depth: 0, frame: CGRect(x: 0, y: 0, width: 100, height: 100)),
            accessibilityNode(index: 1, depth: 1, frame: CGRect(x: 10, y: 10, width: 80, height: 80)),
            accessibilityNode(index: 2, depth: 1, frame: CGRect(x: 40, y: 40, width: 20, height: 20)),
        ])

        let resolved = AccessibilityElementsController.node(
            at: CGPoint(x: 0.5, y: 0.5),
            in: observation
        )

        #expect(resolved?.index == 2)
    }

    @Test("Search requires every term and never exposes secure values")
    func filtersAndRedacts() {
        let node = DesktopAccessibilityNode(
            index: 1,
            parentIndex: nil,
            depth: 0,
            role: "Button",
            subrole: "Primary",
            label: "Buy ticket",
            identifier: "checkout.buy",
            value: nil,
            help: nil,
            placeholder: nil,
            roleDescription: nil,
            frame: nil,
            enabled: true,
            focused: false,
            selected: false,
            secure: true
        )

        #expect(node.matches(query: "buy button"))
        #expect(node.matches(query: "checkout primary"))
        #expect(!node.matches(query: "buy field"))
        #expect(node.value == nil)
    }

    @MainActor
    @Test("Restarting the iPhone's accessibility service carries the person's yes at once, then reads the tree again")
    func serviceRestartCarriesConfirmationThenRereads() async {
        let service = AccessibilityServiceSpy()
        let controller = AccessibilityElementsController(deviceID: "ios-device:one", service: service)

        controller.restartAccessibilityService()
        #expect(await eventually { await service.restarts == 1 })
        #expect(await eventually { controller.observation != nil })
        #expect(controller.serviceRestart == .idle)
        await controller.stop()
    }

    @MainActor
    @Test("A restarted service that did not answer again says so, and reads nothing")
    func serviceRestartNotRecovered() async {
        let service = AccessibilityServiceSpy()
        await service.setRestartRecovers(false)
        let controller = AccessibilityElementsController(deviceID: "ios-device:one", service: service)

        controller.restartAccessibilityService()
        #expect(await eventually { controller.serviceRestart == .notRecovered })
        #expect(controller.observation == nil)
        #expect(await service.snapshot().subscribeCalls == 0)
        await controller.stop()
        #expect(controller.serviceRestart == .idle)
    }

    @MainActor
    @Test("Freezing closes the subscription and keeps the tree; refresh reads once; live subscribes again")
    func freezeAndRefresh() async {
        let service = AccessibilityServiceSpy()
        let controller = AccessibilityElementsController(deviceID: "ios:one", service: service)

        controller.start()
        #expect(await eventually { controller.observation != nil })

        controller.setLive(false)
        #expect(!controller.isLive)
        #expect(controller.observation != nil)
        #expect(controller.presentationState == .live)
        #expect(await eventually { await service.snapshot().liveSubscriptions == 0 })

        controller.refresh()
        #expect(controller.refreshCount == 1)
        #expect(await eventually { !controller.isRefreshing })
        #expect(await service.snapshot().captureCalls == 1)
        #expect(await service.snapshot().liveSubscriptions == 0)

        controller.setLive(true)
        #expect(await eventually { await service.snapshot().subscribeCalls == 2 })
        controller.refresh()
        #expect(controller.refreshCount == 1, "refresh only acts on a frozen tree")

        controller.setLive(false)
        await controller.stop()
        #expect(controller.isLive, "each visit to the tab starts live")
    }

    @MainActor
    @Test("Live controller publishes the observed tree and stop clears ownership")
    func liveLifecycle() async {
        let service = AccessibilityServiceSpy()
        let controller = AccessibilityElementsController(deviceID: "ios:one", service: service)

        controller.start()
        #expect(await eventually { controller.observation != nil })
        #expect(controller.presentationState == .live)
        #expect(controller.refreshTier == .fast)

        controller.hover(at: CGPoint(x: 0.5, y: 0.5))
        controller.select(at: CGPoint(x: 0.5, y: 0.5))
        #expect(controller.hoveredNodeIndex == 1)
        #expect(controller.selectedNodeIndex == 1)

        await controller.stop()
        #expect(controller.presentationState == .idle)
        #expect(controller.observation == nil)
        #expect(controller.hoveredNodeIndex == nil)
        #expect(controller.selectedNodeIndex == nil)
        #expect(await service.snapshot().maximumConcurrentSubscriptions == 1)
    }

    @MainActor
    @Test("Showing another device with Elements open reads that device's tree and leaves the first one", .timeLimit(.minutes(1)))
    func elementsFollowTheDeviceShown() async {
        let firstService = AccessibilityServiceSpy()
        let secondService = AccessibilityServiceSpy()
        let first = AccessibilityController(deviceID: "ios:one", service: firstService)
        let second = AccessibilityController(deviceID: "ios:two", service: secondService)

        func hasTree(_ controller: AccessibilityController) async {
            for await isRead in Observations({ controller.elements.observation != nil }) where isRead { return }
        }
        func isIdle(_ controller: AccessibilityController) async {
            for await isIdle in Observations({ controller.elements.presentationState == .idle }) where isIdle { return }
        }

        // Beyond every display: the view only runs its tasks inside a window.
        let left = NSScreen.screens.map(\.frame.minX).min() ?? 0
        let window = NSPanel(
            contentRect: CGRect(x: left - 4000, y: 0, width: 365, height: 600),
            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        let host = NSHostingView(rootView: AccessibilityInspectorView(controller: first, lens: .elements))
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        await hasTree(first)

        host.rootView = AccessibilityInspectorView(controller: second, lens: .elements)
        await hasTree(second)
        await isIdle(first)
        #expect(await eventually { await firstService.snapshot().liveSubscriptions == 0 })

        host.rootView = AccessibilityInspectorView(controller: first, lens: .elements)
        await hasTree(first)
        await isIdle(second)
        #expect(await eventually { await secondService.snapshot().liveSubscriptions == 0 })
    }

    @MainActor
    @Test("A tree opened again while the last visit is still closing stays")
    func startDuringStop() async {
        let service = AccessibilityServiceSpy(holdsFirstCapability: true)
        let controller = AccessibilityElementsController(deviceID: "ios:one", service: service)

        controller.start()
        #expect(await eventually { await service.isHoldingCapability })
        var isStopping = false
        let stopping = Task {
            isStopping = true
            await controller.stop()
        }
        #expect(await eventually { isStopping })

        controller.start()
        #expect(await eventually { controller.observation != nil })
        await service.releaseCapability()
        await stopping.value
        #expect(controller.observation != nil)
        #expect(controller.presentationState == .live)
        await controller.stop()
    }

    @MainActor
    @Test("A visit that ends after the next one began does not stop its tree")
    func overlappingVisits() async {
        let service = AccessibilityServiceSpy()
        let controller = AccessibilityElementsController(deviceID: "ios:one", service: service)

        let earlier = Task { await controller.follow() }
        #expect(await eventually { controller.observation != nil })
        var hasBegun = false
        let later = Task {
            hasBegun = true
            await controller.follow()
        }
        #expect(await eventually { hasBegun })
        earlier.cancel()
        await earlier.value
        #expect(controller.observation != nil)
        #expect(await service.snapshot().liveSubscriptions == 1)

        later.cancel()
        await later.value
        #expect(controller.presentationState == .idle)
        #expect(await eventually { await service.snapshot().liveSubscriptions == 0 })
    }

    @MainActor
    @Test("Settings publish only confirmed mutations and restore the baseline")
    func confirmedSettingsAndRestore() async {
        let service = AccessibilityServiceSpy()
        let controller = AccessibilitySettingsController(deviceID: "ios:one", service: service)

        let following = Task { await controller.follow() }
        #expect(await eventually { controller.presentationState == .ready })
        #expect(controller.current?.state(for: .boldText)?.value == "off")

        controller.requestMutation(key: .boldText, value: "on")
        #expect(await eventually { controller.current?.state(for: .boldText)?.value == "on" })
        #expect(controller.hasConfirmedChanges)

        controller.restore()
        #expect(await eventually { controller.current?.state(for: .boldText)?.value == "off" })
        #expect(!controller.hasConfirmedChanges)

        following.cancel()
        await following.value
        await controller.stop()
        #expect(controller.presentationState == .idle)
        let snapshot = await service.snapshot()
        #expect(snapshot.mutations == ["bold-text=on"])
        #expect(snapshot.restoreCalls == 1)
    }

    @MainActor
    @Test("A change on the topic shows without any refresh and keeps the form through a failed reading")
    func topicShowsOutsideChanges() async {
        let service = AccessibilityServiceSpy()
        let controller = AccessibilitySettingsController(deviceID: "ios:one", service: service)
        // The first reading opens the form.
        let following = Task { await controller.follow() }
        #expect(await eventually { controller.presentationState == .ready })
        #expect(controller.current?.state(for: .boldText)?.value == "off")

        await service.sendFollowed(.value(.success(makeAccessibilitySettings(value: "on"))))
        #expect(await eventually { controller.current?.state(for: .boldText)?.value == "on" })
        // The form never falls back to the loading state.
        #expect(controller.presentationState == .ready)

        await service.sendFollowed(.value(.failure(CancellationError())))
        for _ in 0..<200 { await Task.yield() }
        #expect(controller.current?.state(for: .boldText)?.value == "on")
        #expect(controller.presentationState == .ready)
        // The baseline Restore goes back to is still the first read.
        #expect(controller.hasConfirmedChanges)

        following.cancel()
        await following.value
        await controller.stop()
    }

    @MainActor
    @Test("A failed first reading shows and the next reading opens the form")
    func failedFirstReadingIsReplaced() async {
        let service = AccessibilityServiceSpy(firstReading: .failure(CancellationError()))
        let controller = AccessibilitySettingsController(deviceID: "ios:one", service: service)
        let following = Task { await controller.follow() }
        #expect(await eventually {
            if case .failed = controller.presentationState { return true }
            return false
        })

        await service.sendFollowed(.value(.success(makeAccessibilitySettings(value: "off"))))
        #expect(await eventually { controller.presentationState == .ready })

        following.cancel()
        await following.value
        await controller.stop()
    }
}

private actor AccessibilityServiceSpy: DesktopAccessibilityServicing {
    struct Snapshot: Sendable {
        let subscribeCalls: Int
        let maximumConcurrentSubscriptions: Int
        let mutations: [String]
        let restoreCalls: Int
        let liveSubscriptions: Int
        let captureCalls: Int
    }

    private var subscribeCalls = 0
    private var captureCalls = 0
    private var liveSubscriptions = 0
    private var maximumConcurrentSubscriptions = 0
    private var mutations: [String] = []
    private var restoreCalls = 0
    private var restartCalls = 0
    private var restartRecovers = true
    private var settings = makeAccessibilitySettings(value: "off")

    private var holdsNextCapability: Bool
    private var heldCapability: CheckedContinuation<Void, Never>?
    var isHoldingCapability: Bool { heldCapability != nil }

    /// The first read may wait for `releaseCapability()`, even when its caller is cancelled.
    func accessibilityCapability(deviceID: String) async throws -> DesktopAccessibilityCapability {
        if holdsNextCapability {
            holdsNextCapability = false
            await withCheckedContinuation { heldCapability = $0 }
        }
        return makeAccessibilityCapability()
    }

    func releaseCapability() {
        heldCapability?.resume()
        heldCapability = nil
    }

    /// Plays the daemon's `accessibilityTree` topic: one tree, then the subscription stays open
    /// until the controller drops it.
    func captureAccessibilityObservation(
        deviceID: String,
        include: Set<AccessibilityTreeLayer>
    ) async throws -> DesktopAccessibilityObservation {
        try Task.checkCancellation()
        captureCalls += 1
        return accessibilityObservation(nodes: [
            accessibilityNode(index: 1, depth: 1, frame: CGRect(x: 25, y: 25, width: 50, height: 50)),
        ])
    }

    func observeAccessibilityTree(
        deviceID: String,
        include: Set<AccessibilityTreeLayer>,
        intervalMilliseconds: Int
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopAccessibilityReading>, any Error> {
        subscribeCalls += 1
        liveSubscriptions += 1
        maximumConcurrentSubscriptions = max(maximumConcurrentSubscriptions, liveSubscriptions)
        let (stream, continuation) = AsyncThrowingStream<DesktopObserved<DesktopAccessibilityReading>, any Error>
            .makeStream()
        continuation.yield(.value(.available(accessibilityObservation(nodes: [
            accessibilityNode(index: 1, depth: 1, frame: CGRect(x: 25, y: 25, width: 50, height: 50)),
        ]))))
        continuation.onTermination = { _ in
            Task { await self.subscriptionEnded() }
        }
        return stream
    }

    private func subscriptionEnded() {
        liveSubscriptions -= 1
    }

    func accessibilitySettings(deviceID: String) async throws -> DesktopAccessibilitySettings {
        settings
    }

    private var followed: AsyncThrowingStream<
        DesktopObserved<Result<DesktopAccessibilitySettings, any Error>>, any Error
    >.Continuation?
    private let firstReading: Result<DesktopAccessibilitySettings, any Error>?

    init(
        firstReading: Result<DesktopAccessibilitySettings, any Error>? = nil,
        holdsFirstCapability: Bool = false
    ) {
        self.firstReading = firstReading
        holdsNextCapability = holdsFirstCapability
    }

    /// Plays the daemon's `accessibilitySettings` topic: a snapshot on subscribe, then whatever
    /// the test sends.
    func observeAccessibilitySettings(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopAccessibilitySettings, any Error>>, any Error> {
        let (stream, continuation) = AsyncThrowingStream<
            DesktopObserved<Result<DesktopAccessibilitySettings, any Error>>, any Error
        >.makeStream()
        followed = continuation
        continuation.yield(.value(firstReading ?? .success(settings)))
        return stream
    }

    func sendFollowed(_ element: DesktopObserved<Result<DesktopAccessibilitySettings, any Error>>) {
        followed?.yield(element)
    }

    func applyAccessibilitySetting(
        deviceID: String,
        key: DesktopAccessibilitySettingKey,
        value: String
    ) async throws -> DesktopAccessibilitySettingMutation {
        let previous = settings.state(for: key)!
        let current = DesktopAccessibilitySettingState(
            key: key,
            value: value,
            supported: true,
            reasonCode: nil
        )
        settings = settings.replacing(current)
        mutations.append("\(key.rawValue)=\(value)")
        return DesktopAccessibilitySettingMutation(previous: previous, current: current)
    }

    func restoreAccessibilitySettings(
        deviceID: String,
        settings baseline: DesktopAccessibilitySettings
    ) async throws -> DesktopAccessibilitySettings {
        restoreCalls += 1
        settings = baseline
        return baseline
    }

    /// Plays the daemon's confirmation gate: refused `confirmation_required` until the call carries the yes.
    func restartAccessibilityService(deviceID: String) async throws -> Bool {
        guard TrailCallConfirmation.isConfirmed else {
            throw TrailClientError(
                code: .confirmationRequired,
                message: "Needs the person's yes.",
                details: [.init(key: "effect", value: "accessibility.service.restart")]
            )
        }
        restartCalls += 1
        return restartRecovers
    }

    func setRestartRecovers(_ recovers: Bool) { restartRecovers = recovers }

    var restarts: Int { restartCalls }

    func snapshot() -> Snapshot {
        Snapshot(
            subscribeCalls: subscribeCalls,
            maximumConcurrentSubscriptions: maximumConcurrentSubscriptions,
            mutations: mutations,
            restoreCalls: restoreCalls,
            liveSubscriptions: liveSubscriptions,
            captureCalls: captureCalls
        )
    }
}

private func makeAccessibilityCapability() -> DesktopAccessibilityCapability {
    let ready = DesktopToolOperationAvailability(status: .ready, diagnostic: nil)
    return DesktopAccessibilityCapability(
        tree: ready,
        hitTest: ready,
        settingsRead: ready,
        settingsSet: ready,
        settingsRestore: ready
    )
}

private func accessibilityObservation(
    nodes: [DesktopAccessibilityNode]
) -> DesktopAccessibilityObservation {
    DesktopAccessibilityObservation(
        id: UUID(),
        sessionID: "session-one",
        generation: 1,
        capturedAt: .now,
        geometry: MirrorScreenGeometry(
            viewportX: 0,
            viewportY: 0,
            viewportWidth: 100,
            viewportHeight: 100,
            pixelWidth: 200,
            pixelHeight: 200,
            scale: 2,
            orientation: "portrait",
            physicalOrientation: nil
        ),
        nodes: nodes
    )
}

private func accessibilityNode(
    index: Int,
    depth: Int,
    frame: CGRect
) -> DesktopAccessibilityNode {
    DesktopAccessibilityNode(
        index: index,
        parentIndex: nil,
        depth: depth,
        role: "Button",
        subrole: nil,
        label: "Node \(index)",
        identifier: "node.\(index)",
        value: nil,
        help: nil,
        placeholder: nil,
        roleDescription: nil,
        frame: frame,
        enabled: true,
        focused: false,
        selected: false,
        secure: false
    )
}

@MainActor
private func eventually(
    attempts: Int = 200,
    _ condition: @MainActor () async -> Bool
) async -> Bool {
    for _ in 0..<attempts {
        if await condition() { return true }
        await Task.yield()
    }
    return false
}

private func makeAccessibilitySettings(value: String) -> DesktopAccessibilitySettings {
    DesktopAccessibilitySettings(
        sessionID: "settings-session",
        generation: 1,
        catalog: [
            DesktopAccessibilitySettingDescriptor(
                key: .boldText,
                kind: .toggle,
                acceptedValues: ["on", "off"]
            ),
        ],
        settings: [
            DesktopAccessibilitySettingState(
                key: .boldText,
                value: value,
                supported: true,
                reasonCode: nil
            ),
        ]
    )
}
