import TrailIOSAccessibility
import AppKit
import Darwin
import Foundation
import ObjectiveC
import os
import TrailIOSSimulator
import TrailRuntime
import TrailTools
import TrailLogging

/// One read of the accessibility tree with what a plain node list cannot say: which guest
/// process each node belongs to, and whether a limit cut the read.
public struct IOSSimulatorAccessibilityTreeReport: Sendable, Hashable {
    public let nodes: [AccessibilityNode]
    /// Parallel to `nodes`; `nil` when the translation did not say.
    public let processIDs: [Int32?]
    /// The frontmost application's process: the root's.
    public let rootProcessID: Int32?
    /// `node_limit`, `depth_limit` or `probe_limit` when a bound cut the tree; `nil` when complete.
    public let truncationReason: String?

    public init(
        nodes: [AccessibilityNode],
        processIDs: [Int32?],
        rootProcessID: Int32?,
        truncationReason: String?
    ) {
        self.nodes = nodes
        self.processIDs = processIDs
        self.rootProcessID = rootProcessID
        self.truncationReason = truncationReason
    }
}

public protocol IOSSimulatorAccessibilityInspecting: Sendable {
    func captureTree(
        deviceUDID: String,
        geometry: ScreenGeometry
    ) async throws -> [AccessibilityNode]

    func captureTreeReport(
        deviceUDID: String,
        geometry: ScreenGeometry
    ) async throws -> IOSSimulatorAccessibilityTreeReport

    /// The tree the Perception reads: the automation view (`IOSAccessibilityTreeView`), every
    /// element a person can touch, by plain traversal.
    func capturePerceptionTreeReport(
        deviceUDID: String,
        geometry: ScreenGeometry
    ) async throws -> IOSSimulatorAccessibilityTreeReport

    func hitTest(
        deviceUDID: String,
        pointInScreenPoints: CGPoint,
        geometry: ScreenGeometry
    ) async throws -> AccessibilityNode?

    func hitTest(
        deviceUDID: String,
        pointsInScreenPoints: [CGPoint],
        geometry: ScreenGeometry
    ) async throws -> [AccessibilityNode?]

    /// The element at a point as the Perception's tree has it (`capturePerceptionTreeReport`):
    /// what an element grounded in that tree is checked against before a tap.
    func perceptionHitTest(
        deviceUDID: String,
        pointInScreenPoints: CGPoint,
        geometry: ScreenGeometry
    ) async throws -> AccessibilityNode?
}

public extension IOSSimulatorAccessibilityInspecting {
    /// For an inspector that only lists nodes: no process and no truncation evidence.
    func captureTreeReport(
        deviceUDID: String,
        geometry: ScreenGeometry
    ) async throws -> IOSSimulatorAccessibilityTreeReport {
        let nodes = try await captureTree(deviceUDID: deviceUDID, geometry: geometry)
        return IOSSimulatorAccessibilityTreeReport(
            nodes: nodes,
            processIDs: nodes.map { _ in nil },
            rootProcessID: nil,
            truncationReason: nil
        )
    }

    /// For an inspector with one tree: that one.
    func capturePerceptionTreeReport(
        deviceUDID: String,
        geometry: ScreenGeometry
    ) async throws -> IOSSimulatorAccessibilityTreeReport {
        try await captureTreeReport(deviceUDID: deviceUDID, geometry: geometry)
    }

    /// For an inspector with one tree: that one.
    func perceptionHitTest(
        deviceUDID: String,
        pointInScreenPoints: CGPoint,
        geometry: ScreenGeometry
    ) async throws -> AccessibilityNode? {
        try await hitTest(deviceUDID: deviceUDID, pointInScreenPoints: pointInScreenPoints, geometry: geometry)
    }

    func hitTest(
        deviceUDID: String,
        pointInScreenPoints: CGPoint,
        geometry: ScreenGeometry
    ) async throws -> AccessibilityNode? {
        let results = try await hitTest(
            deviceUDID: deviceUDID,
            pointsInScreenPoints: [pointInScreenPoints],
            geometry: geometry
        )
        guard results.count == 1 else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The iOS Simulator accessibility hit-test batch changed result cardinality."
            )
        }
        return results[0]
    }
}

/// Process-wide serialized bridge to AccessibilityPlatformTranslation.
///
/// AXPTranslator owns one synchronous token delegate for the host process. Keeping resolution,
/// token registration and traversal inside one actor prevents two Simulator requests from
/// replacing or interleaving that delegate state.
public actor IOSSimulatorAccessibilityBridge: IOSSimulatorAccessibilityInspecting {
    public static let shared = IOSSimulatorAccessibilityBridge()

    private nonisolated let readiness = IOSVideoReadinessGate()
    private let delegate = AccessibilityTranslationDelegate()
    private var frameworks: IOSSimulatorPrivateFrameworks?
    private var accessibilityHandle: UnsafeMutableRawPointer?
    private var translator: NSObject?
    /// The device of the traversal in progress (see where it is set).
    private var readingDeviceUDID = ""
    private var readingView = IOSAccessibilityTreeView.assistive
    /// Round trips spent per step of capturing elements in the read in progress (debug log only).
    private var captureRequests = (captures: 0, bind: 0, batch: 0, value: 0)

    public init() {}

    public nonisolated func captureTree(
        deviceUDID: String,
        geometry: ScreenGeometry
    ) async throws -> [AccessibilityNode] {
        try await captureTreeReport(deviceUDID: deviceUDID, geometry: geometry).nodes
    }

    public nonisolated func captureTreeReport(
        deviceUDID: String,
        geometry: ScreenGeometry
    ) async throws -> IOSSimulatorAccessibilityTreeReport {
        try await readiness.interactive {
            try await readTree(deviceUDID: deviceUDID, geometry: geometry)
        }
    }

    public nonisolated func capturePerceptionTreeReport(
        deviceUDID: String,
        geometry: ScreenGeometry
    ) async throws -> IOSSimulatorAccessibilityTreeReport {
        try await readiness.interactive {
            try await readTree(deviceUDID: deviceUDID, geometry: geometry, view: Self.perceptionView)
        }
    }

    nonisolated func videoReadinessTree(
        deviceID: String, geometry: ScreenGeometry, rootOnly: Bool = false
    ) async throws -> IOSAccessibilityTree? {
        try await readiness.sample {
            await self.readVideoTree(deviceID: deviceID, geometry: geometry, rootOnly: rootOnly)
        }
    }

    private func readVideoTree(deviceID: String, geometry: ScreenGeometry, rootOnly: Bool) async -> IOSAccessibilityTree? {
        // The video traversal never waits for a stale root. Keep the root
        // attributes and the next interactive read independent of each other.
        let previous = (readingDeviceUDID, readingView, captureRequests)
        defer { (readingDeviceUDID, readingView, captureRequests) = previous }
        readingView = Self.perceptionView
        do {
            if rootOnly {
                try IOSVideoReadinessBudget.current?.check()
                let device = try resolveBootedDevice(udid: deviceID)
                let translator = try resolveTranslator()
                Self.clearTranslatorCache(translator)
                let token = UUID().uuidString.lowercased()
                guard let root = try resolveRoot(
                    translator: translator, device: device, token: token, clientType: readingView.clientType
                ) else { return nil }
                defer { delegate.unregister(token: token) }
                var cache: [ObjectIdentifier: CapturedElement] = [:]
                guard try !isStale(root, token: token, cache: &cache),
                      let pid = cache[ObjectIdentifier(root)]?.processID else { return nil }
                try IOSVideoReadinessBudget.current?.check()
                // Never expose a partial read as a Perception tree.
                return IOSAccessibilityTree(
                    geometry: geometry, nodes: [], rootProcessID: pid, truncationReason: "root_only"
                )
            }
            let report = try await readTree(deviceUDID: deviceID, geometry: geometry, view: Self.perceptionView)
            guard report.truncationReason == nil, report.nodes.count == report.processIDs.count else { return nil }
            try IOSVideoReadinessBudget.current?.check()
            return IOSAccessibilitySurfaceAdapter.tree(report, geometry: geometry)
        } catch {
            Self.log.debug("Video accessibility sample unavailable: \(error: error)")
            return nil
        }
    }

    /// The view the Perception reads. `TRAIL_AX_PERCEPTION_VIEW=assistive` in the daemon's
    /// environment reads the assistive tree with grid probes instead: the
    /// A side of a measurement. Never set in product use.
    static let perceptionView: IOSAccessibilityTreeView =
        ProcessInfo.processInfo.environment["TRAIL_AX_PERCEPTION_VIEW"] == "assistive"
            ? .assistive
            : .automation

    private func readTree(
        deviceUDID: String,
        geometry: ScreenGeometry,
        view: IOSAccessibilityTreeView = .assistive
    ) async throws -> IOSSimulatorAccessibilityTreeReport {
        try await withTree(deviceUDID: deviceUDID, geometry: geometry, view: view) { report, _, _ in report }
    }

    /// Keep the bridge token valid until the caller has finished using this tree's objects.
    private func withTree<Result>(
        deviceUDID: String, geometry: ScreenGeometry, view: IOSAccessibilityTreeView,
        _ use: (IOSSimulatorAccessibilityTreeReport, [ObjectIdentifier: CapturedElement].Values, String) throws -> Result
    ) async throws -> Result {
        try Task.checkCancellation()
        let budget = IOSVideoReadinessBudget.current
        try budget?.check()
        let device = try resolveBootedDevice(udid: deviceUDID)
        try budget?.check()
        let translator = try resolveTranslator()
        try budget?.check()
        Self.clearTranslatorCache(translator)
        var cache: [ObjectIdentifier: CapturedElement] = [:]

        var token = UUID().uuidString.lowercased()
        guard var root = try resolveRoot(
            translator: translator,
            device: device,
            token: token,
            clientType: view.clientType
        ) else {
            throw unavailable(
                "The iOS Simulator has no frontmost accessibility application.",
                code: "ios_accessibility_app_unavailable"
            )
        }

        defer { delegate.unregister(token: token) }

        // Right after a launch the root comes without a frame for a while (measured,
        // a production app relaunched: two reads 0.6 s apart both stale, the third fine), so a stale root is
        // read again until `staleRootGrace` runs out. A stuck service never recovers: only it
        // pays the whole grace before the error below.
        let clock = ContinuousClock()
        let staleDeadline = clock.now + Self.staleRootGrace
        var attempt = 0
        while try isStale(root, token: token, cache: &cache) {
            if budget != nil {
                throw unavailable("The iOS Simulator accessibility root is not ready.", code: "ios_accessibility_root_stale")
            }
            guard clock.now < staleDeadline else { break }
            if attempt > 0 {
                try await Task.sleep(for: Self.staleRootRetryInterval)
            }
            attempt += 1
            try Task.checkCancellation()
            Self.clearTranslatorCache(translator)
            let nextToken = UUID().uuidString.lowercased()
            if let retry = try resolveRoot(
                translator: translator,
                device: device,
                token: nextToken,
                clientType: view.clientType
            ) {
                delegate.unregister(token: token)
                token = nextToken
                root = retry
                cache.removeAll(keepingCapacity: true)
            }
        }
        if attempt > 0 {
            Self.log.debug(
                "Accessibility root was stale; read it again \(attempt, privacy: .public) time(s)."
            )
        }

        // A root with its frame but no children is an empty screen, not a stuck service: a
        // launch splash, React Native's "Loading from Metro…", or a sheet another process draws
        // over the app (PassKit's "Add pass", while the hit-test answered its
        // buttons). The read returns that root alone, so a wait keeps waiting; only a root without
        // a frame is the stuck service.
        let rootIsEmpty = try isEmptyScreen(root, token: token, cache: &cache)
        if rootIsEmpty {
            Self.log.debug(
                "Accessibility root has a frame and no children; reading an empty screen."
            )
        }
        guard try rootIsEmpty || !isStale(root, token: token, cache: &cache) else {
            throw unavailable(
                // Seen on a Simulator up for hours: every read stale, a fresh daemon
                // too, until the Simulator restarted. The guest's accessibility server is stuck.
                """
                The iOS Simulator's accessibility tree stays stale, so the screen cannot be read. \
                If it keeps failing, the Simulator's accessibility service is stuck: restart the \
                device (trail devices restart) and read again.
                """,
                code: "ios_accessibility_root_stale"
            )
        }

        // Set here, after the last suspension of this read: the stale-root retry above sleeps,
        // and another device's read may run on the actor meanwhile. The traversal never suspends.
        readingDeviceUDID = deviceUDID
        readingView = view
        captureRequests = (0, 0, 0, 0)
        // Before the validation below: its hit-tests and its frame comparison are this read's cost.
        let traversalStarted = DispatchTime.now().uptimeNanoseconds
        let requestsBefore = delegate.requestStatistics()
        var nodes: [AccessibilityNode] = []
        var processIDs: [Int32?] = []
        var path: Set<ObjectIdentifier> = []
        var emitted: Set<ObjectIdentifier> = []
        var remainingProbeCount = Self.probeBudget
        var truncation: String?
        var recovery = RecoveryLedger()
        var foreign: [NSObject] = []
        try serialize(
            root,
            translator: translator,
            token: token,
            geometry: geometry,
            depth: 0,
            parentIndex: nil,
            cache: &cache,
            path: &path,
            emitted: &emitted,
            remainingProbeCount: &remainingProbeCount,
            truncation: &truncation,
            recovery: &recovery,
            output: &nodes,
            processIDs: &processIDs,
            foreign: &foreign
        )
        // Other processes' elements found by probing (the status bar) hang from the root, last
        // in pre-order: drawn over the app, never inside the group that was probed.
        var pending = foreign
        while !nodes.isEmpty, !pending.isEmpty {
            let batch = pending
            pending = []
            for element in batch where !emitted.contains(ObjectIdentifier(element)) {
                try serialize(
                    element,
                    translator: translator,
                    token: token,
                    geometry: geometry,
                    depth: 1,
                    parentIndex: 0,
                    cache: &cache,
                    path: &path,
                    emitted: &emitted,
                    remainingProbeCount: &remainingProbeCount,
                    truncation: &truncation,
                    recovery: &recovery,
                    output: &nodes,
                    processIDs: &processIDs,
                    foreign: &pending
                )
            }
        }
        guard !nodes.isEmpty else {
            throw unavailable(
                "The iOS Simulator returned an empty accessibility tree.",
                code: "ios_accessibility_tree_empty"
            )
        }
        // What a read cost and where: the recovery probes are the expensive part. Every
        // request is one round trip to the guest's accessibility server; the traversal's time is
        // those round trips.
        let requests = delegate.requestStatistics().since(requestsBefore)
        let steps = captureRequests
        Self.log.debug(
            "AX tree read: nodes=\(nodes.count, privacy: .public) probes=\(Self.probeBudget - remainingProbeCount, privacy: .public) ms=\((DispatchTime.now().uptimeNanoseconds - traversalStarted) / 1_000_000, privacy: .public) requests=\(requests.count, privacy: .public) requestMs=\(requests.nanoseconds / 1_000_000, privacy: .public) truncation=\(truncation ?? "none", privacy: .private) recovered=\(recovery.recovered, privacy: .public) captures=\(steps.captures, privacy: .public) bindRequests=\(steps.bind, privacy: .public) batchRequests=\(steps.batch, privacy: .public) valueRequests=\(steps.value, privacy: .public) byRole=\(recovery.summary, privacy: .private)"
        )
        let report = IOSSimulatorAccessibilityTreeReport(
            nodes: nodes,
            processIDs: processIDs,
            rootProcessID: processIDs.first ?? nil,
            truncationReason: truncation
        )
        return try use(report, cache.values, token)
    }

    private static let log = TrailLogger(.ios, "accessibility.tree")

    /// Hit-test probes one read may spend recovering children vended by index.
    ///
    /// `TRAIL_AX_PROBE_BUDGET` overrides it in the daemon's environment, for measuring what the
    /// probes cost (`0` reads only what the tree vends). Never set in product use.
    static let probeBudget = ProcessInfo.processInfo.environment["TRAIL_AX_PROBE_BUDGET"]
        .flatMap(Int.init).map { max(0, $0) } ?? 900
    /// How long a stale root is read again before the read gives up (launch settles within it).
    static let staleRootGrace: Duration = .seconds(3)
    static let staleRootRetryInterval: Duration = .milliseconds(250)

    public nonisolated func perceptionHitTest(
        deviceUDID: String,
        pointInScreenPoints: CGPoint,
        geometry: ScreenGeometry
    ) async throws -> AccessibilityNode? {
        try await readiness.interactive {
            try await hitTest(
                deviceUDID: deviceUDID,
                pointsInScreenPoints: [pointInScreenPoints],
                geometry: geometry,
                view: Self.perceptionView
            ).first ?? nil
        }
    }

    public nonisolated func hitTest(
        deviceUDID: String,
        pointsInScreenPoints: [CGPoint],
        geometry: ScreenGeometry
    ) async throws -> [AccessibilityNode?] {
        try await readiness.interactive {
            try await hitTest(
                deviceUDID: deviceUDID,
                pointsInScreenPoints: pointsInScreenPoints,
                geometry: geometry,
                view: .assistive
            )
        }
    }

    private func hitTest(
        deviceUDID: String,
        pointsInScreenPoints: [CGPoint],
        geometry: ScreenGeometry,
        view: IOSAccessibilityTreeView,
        inspect: ((CapturedElement) throws -> Void)? = nil
    ) throws -> [AccessibilityNode?] {
        let displayID = Self.hitTestDisplayID(for: geometry)
        var cache: [ObjectIdentifier: CapturedElement] = [:]
        return try IOSSimulatorAccessibilityHitTestBatch.perform(
            points: pointsInScreenPoints,
            prepare: {
                let device = try resolveBootedDevice(udid: deviceUDID)
                let translator = try resolveTranslator()
                Self.clearTranslatorCache(translator)
                let token = UUID().uuidString.lowercased()
                delegate.register(token: token, device: device, clientType: view.clientType)
                return AccessibilityHitTestContext(translator: translator, token: token)
            },
            cleanup: { context in
                delegate.unregister(token: context.token)
            },
            hitTest: { context, point in
                guard let translation = try translatedObject(
                    translator: context.translator,
                    point: Self.hitTestPoint(point, geometry: geometry),
                    displayID: displayID,
                    token: context.token
                ) else {
                    return nil
                }
                try setBridgeToken(context.token, on: translation)
                guard let element = try platformElement(
                    translator: context.translator,
                    translation: translation,
                    token: context.token
                ) else {
                    return nil
                }
                let captured = try capture(
                    element,
                    token: context.token,
                    depth: 0,
                    cache: &cache
                )
                try inspect?(captured)
                return try captured.node(index: 0, parentIndex: nil, depth: 0)
            }
        )
    }

    private func serialize(
        _ element: NSObject,
        translator: NSObject,
        token: String,
        geometry: ScreenGeometry,
        depth: Int,
        parentIndex: Int?,
        parentRole: String? = nil,
        parentFrame: ScreenRect? = nil,
        parentContentFrame: ScreenRect? = nil,
        insideWhole: Bool = false,
        wholeLabel: String? = nil,
        wholeIdentified: Bool = false,
        cache: inout [ObjectIdentifier: CapturedElement],
        path: inout Set<ObjectIdentifier>,
        emitted: inout Set<ObjectIdentifier>,
        remainingProbeCount: inout Int,
        truncation: inout String?,
        recovery: inout RecoveryLedger,
        output: inout [AccessibilityNode],
        processIDs: inout [Int32?],
        foreign: inout [NSObject]
    ) throws {
        try Task.checkCancellation()
        try IOSVideoReadinessBudget.current?.check()
        guard depth <= AccessibilityLimits.maximumDepth else {
            truncation = truncation ?? "depth_limit"
            return
        }
        guard output.count < AccessibilityLimits.maximumNodeCount else {
            truncation = truncation ?? "node_limit"
            return
        }

        let identity = ObjectIdentifier(element)
        guard !emitted.contains(identity), path.insert(identity).inserted else { return }
        defer { path.remove(identity) }

        let captured = try capture(element, token: token, depth: depth, cache: &cache)
        emitted.insert(identity)
        if readingView.isScrollIndicator(
            role: captured.role,
            identifier: captured.identifier,
            frame: captured.frame,
            parentRole: parentRole,
            parentFrame: parentFrame,
            contentFrame: parentContentFrame
        ) {
            return
        }
        // A part of a whole element (its label text, its icon) is walked for the controls it may
        // hold but not kept: they hang from the nearest kept ancestor.
        guard readingView.keeps(
            role: captured.role,
            label: captured.label,
            identifier: captured.identifier,
            insideWhole: insideWhole,
            wholeLabel: wholeLabel,
            wholeIdentified: wholeIdentified
        ) else {
            let content = try contentFrame(of: captured.children, token: token, depth: depth, cache: &cache)
            for child in captured.children {
                try serialize(
                    child,
                    translator: translator,
                    token: token,
                    geometry: geometry,
                    depth: depth,
                    parentIndex: parentIndex,
                    parentRole: captured.role,
                    parentFrame: captured.frame,
                    parentContentFrame: content,
                    insideWhole: true,
                    wholeLabel: wholeLabel,
                    wholeIdentified: wholeIdentified,
                    cache: &cache,
                    path: &path,
                    emitted: &emitted,
                    remainingProbeCount: &remainingProbeCount,
                    truncation: &truncation,
                    recovery: &recovery,
                    output: &output,
                    processIDs: &processIDs,
                    foreign: &foreign
                )
            }
            return
        }
        let index = output.count
        output.append(try captured.node(index: index, parentIndex: parentIndex, depth: depth))
        processIDs.append(captured.processID)
        let makesWhole = readingView.makesWhole(role: captured.role, label: captured.label)
        let childrenInsideWhole = insideWhole || makesWhole
        let childrenWholeLabel = makesWhole ? captured.label : wholeLabel
        let childrenWholeIdentified = makesWhole ? !(captured.identifier ?? "").isEmpty : wholeIdentified
        let content = try contentFrame(of: captured.children, token: token, depth: depth + 1, cache: &cache)
        for child in captured.children {
            try serialize(
                child,
                translator: translator,
                token: token,
                geometry: geometry,
                depth: depth + 1,
                parentIndex: index,
                parentRole: captured.role,
                parentFrame: captured.frame,
                parentContentFrame: content,
                insideWhole: childrenInsideWhole,
                wholeLabel: childrenWholeLabel,
                wholeIdentified: childrenWholeIdentified,
                cache: &cache,
                path: &path,
                emitted: &emitted,
                remainingProbeCount: &remainingProbeCount,
                truncation: &truncation,
                recovery: &recovery,
                output: &output,
                processIDs: &processIDs,
                foreign: &foreign
            )
        }
        // The children just serialized are in the cache: their frames are where nothing is
        // missing, so the recovery grid skips them.
        let knownChildFrames = captured.children.compactMap { cache[ObjectIdentifier($0)]?.frame }
        for recovered in try recoveredChildren(
            for: captured,
            knownChildFrames: knownChildFrames,
            translator: translator,
            token: token,
            geometry: geometry,
            emitted: emitted,
            depth: depth + 1,
            cache: &cache,
            remainingProbeCount: &remainingProbeCount,
            truncation: &truncation,
            recovery: &recovery
        ) {
            // A hit that belongs to another process is not this container's child: probing a
            // full-screen group lands on SpringBoard's status bar, drawn over the app (measured in Settings). It joins the root after the
            // traversal. Web content is the exception: a web area's children live in the WebContent process.
            let hitProcessID = cache[ObjectIdentifier(recovered)]?.processID
            // So is the automation view's empty container that only another process fills (a
            // web view): the gate let it be probed for exactly that content.
            let fillsOtherProcess = captured.frame.map {
                readingView.probesEmptyContainer(
                    role: captured.role,
                    childCount: captured.children.count,
                    frame: $0,
                    viewport: geometry.viewportInScreenPoints
                )
            } ?? false
            if let hitProcessID, let ownProcessID = captured.processID, hitProcessID != ownProcessID,
               captured.role != "AXWebArea", !fillsOtherProcess
            {
                if !foreign.contains(where: { $0 === recovered }) { foreign.append(recovered) }
                continue
            }
            try serialize(
                recovered,
                translator: translator,
                token: token,
                geometry: geometry,
                depth: depth + 1,
                parentIndex: index,
                cache: &cache,
                path: &path,
                emitted: &emitted,
                remainingProbeCount: &remainingProbeCount,
                truncation: &truncation,
                recovery: &recovery,
                output: &output,
                processIDs: &processIDs,
                foreign: &foreign
            )
        }
    }

    private func recoveredChildren(
        for element: CapturedElement,
        knownChildFrames: [ScreenRect],
        translator: NSObject,
        token: String,
        geometry: ScreenGeometry,
        emitted: Set<ObjectIdentifier>,
        depth: Int,
        cache: inout [ObjectIdentifier: CapturedElement],
        remainingProbeCount: inout Int,
        truncation: inout String?,
        recovery: inout RecoveryLedger
    ) throws -> [NSObject] {
        guard let frame = element.frame else { return [] }
        let viewport = geometry.viewportInScreenPoints
        if readingView.recoversChildrenByProbing {
            guard shouldProbe(element) else { return [] }
        } else {
            guard readingView.probesEmptyContainer(
                role: element.role,
                childCount: element.children.count,
                frame: frame,
                viewport: viewport
            ) else { return [] }
            // React Native and Maps draw plenty of big empty groups (backdrops, blur, the map):
            // one probe at the centre of its visible part says whether another process (WebKit's
            // WebContent) draws there; only then is the grid worth its cost (a production app: 243 ms → 1.5 s
            // with a grid on every empty group). The probe is optional: a
            // failure skips it, never the read.
            guard remainingProbeCount > 0 else { return [] }
            let visibleMinX = max(frame.x, viewport.x), visibleMaxX = min(frame.x + frame.width, viewport.x + viewport.width)
            let visibleMinY = max(frame.y, viewport.y), visibleMaxY = min(frame.y + frame.height, viewport.y + viewport.height)
            let centre = CGPoint(x: (visibleMinX + visibleMaxX) / 2, y: (visibleMinY + visibleMaxY) / 2)
            remainingProbeCount -= 1
            do {
                guard let translation = try translatedObject(
                    translator: translator,
                    point: Self.hitTestPoint(centre, geometry: geometry),
                    displayID: Self.hitTestDisplayID(for: geometry),
                    token: token
                ) else { return [] }
                try setBridgeToken(token, on: translation)
                guard let candidate = try platformElement(translator: translator, translation: translation, token: token)
                else { return [] }
                let hit = try capture(candidate, token: token, depth: depth, cache: &cache)
                guard let hitProcess = hit.processID, let ownProcess = element.processID, hitProcess != ownProcess,
                      let hitFrame = hit.frame, hitFrame.width * hitFrame.height < frame.width * frame.height
                else { return [] }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if IOSVideoReadinessBudget.current != nil { throw error }
                Self.log.debug(
                    "Probe at the centre of an empty \(element.role ?? "?", privacy: .private) failed; reading on without it: \(error: error)"
                )
                return []
            }
        }

        let minimumX = max(frame.x, viewport.x)
        let minimumY = max(frame.y, viewport.y)
        let maximumX = min(frame.x + frame.width, viewport.x + viewport.width)
        let maximumY = min(frame.y + frame.height, viewport.y + viewport.height)
        guard maximumX > minimumX, maximumY > minimumY else { return [] }
        guard remainingProbeCount > 0 else {
            truncation = truncation ?? "probe_limit"
            return []
        }

        let step = 44.0
        // The automation view's gate above already probed the centre.
        var points: [CGPoint] = readingView.recoversChildrenByProbing
            ? [CGPoint(x: (minimumX + maximumX) / 2, y: (minimumY + maximumY) / 2)]
            : []
        var y = minimumY + min(step / 2, (maximumY - minimumY) / 2)
        while y < maximumY {
            var x = minimumX + min(step / 2, (maximumX - minimumX) / 2)
            while x < maximumX {
                points.append(CGPoint(x: x, y: y))
                x += step
            }
            y += step
        }

        // A point inside a child the tree already gave can only answer that child (or its own
        // content, recovered when that child is serialized): probing it is pure cost. Measured
        // ~600 ms per read on a SwiftUI list whose rows were all vended, against
        // ~25 ms for the plain traversal. Gaps between children keep being probed, which is where
        // children vended by index (Apple Maps) hide.
        // The grid keeps every point, so a point has the same index on every read of this frame
        // whatever its children's frames are; the ones inside a known child are passed over.
        let insideKnownChild = points.map { point in
            knownChildFrames.contains { Self.contains($0, point) }
        }
        guard insideKnownChild.contains(false) else { return [] }
        var recovered: [NSObject] = []
        var recoveredIdentities: Set<ObjectIdentifier> = []
        // Frames of the children recovered so far: like the known children above, a point inside
        // one can only answer that child, and a list row spans the whole width (9 grid columns
        // at 44 pt). Skipping them cut the probes per read.
        var recoveredFrames: [ScreenRect] = []
        let budgetBefore = remainingProbeCount
        let displayID = Self.hitTestDisplayID(for: geometry)
        probing: for (index, point) in points.enumerated() {
            try IOSVideoReadinessBudget.current?.check()
            if insideKnownChild[index] || recoveredFrames.contains(where: { Self.contains($0, point) }) {
                continue
            }
            guard remainingProbeCount > 0 else {
                // Points left to probe and no budget: children here may be missing.
                truncation = truncation ?? "probe_limit"
                break probing
            }
            remainingProbeCount -= 1
            guard let translation = try translatedObject(
                translator: translator,
                point: Self.hitTestPoint(point, geometry: geometry),
                displayID: displayID,
                token: token
            ) else { continue }
            try setBridgeToken(token, on: translation)
            guard let candidate = try platformElement(
                translator: translator,
                translation: translation,
                token: token
            ) else { continue }
            let identity = ObjectIdentifier(candidate)
            let hit = try capture(candidate, token: token, depth: depth, cache: &cache)
            let hitFrame = hit.frame
            // A hit smaller than this container owns every point inside it, whether it is new
            // here or already in the tree (a descendant of another branch): probing there
            // again can only answer the same element. A hit as big as the container is the
            // container (or an ancestor) answering an empty spot, which says nothing about
            // its neighbours.
            if let hitFrame, hitFrame.width * hitFrame.height < frame.width * frame.height {
                recoveredFrames.append(hitFrame)
            }
            guard !emitted.contains(identity), recoveredIdentities.insert(identity).inserted
            else { continue }
            recovered.append(candidate)
        }
        recovery.record(
            role: element.role ?? "?",
            probes: budgetBefore - remainingProbeCount,
            recovered: recovered.count
        )
        return recovered
    }

    /// Where one read spent its recovery probes and what they found, per container role. Debug
    /// diagnostics for the cost of a read; never part of the tree.
    struct RecoveryLedger {
        private(set) var recovered = 0
        private var byRole: [String: (containers: Int, probes: Int, recovered: Int)] = [:]

        mutating func record(role: String, probes: Int, recovered count: Int) {
            recovered += count
            var entry = byRole[role] ?? (0, 0, 0)
            entry.containers += 1
            entry.probes += probes
            entry.recovered += count
            byRole[role] = entry
        }

        var summary: String {
            byRole.sorted { $0.key < $1.key }.map { role, entry in
                "\(role):\(entry.containers)c/\(entry.probes)p/\(entry.recovered)r"
            }.joined(separator: ",")
        }
    }

    private static func contains(_ frame: ScreenRect, _ point: CGPoint) -> Bool {
        point.x >= frame.x && point.x < frame.x + frame.width
            && point.y >= frame.y && point.y < frame.y + frame.height
    }

    private func shouldProbe(_ element: CapturedElement) -> Bool {
        // The application root too: it vended neither half of a SwiftUI or UIKit stepper
        // ("Count 1, Increment" answers only a hit-test).
        let indexContainers: Set<String> = [
            "AXApplication", "AXGroup", "AXToolbar", "AXTabGroup", "AXList", "AXScrollArea", "AXTable",
        ]
        if element.role.map(indexContainers.contains) == true { return true }
        return element.children.isEmpty && ["AXImage", "AXUnknown"].contains(element.role ?? "")
    }

    /// The box an element's children other than sliders fill, for the scroll-indicator rule: a
    /// scroll area may report a frame reaching past its content (the sample's carousel with the
    /// keyboard up reads 372 pt high for 72 pt of cards). The children are
    /// captured anyway right after; the cache makes this free. Only the automation view asks.
    private func contentFrame(
        of children: [NSObject],
        token: String,
        depth: Int,
        cache: inout [ObjectIdentifier: CapturedElement]
    ) throws -> ScreenRect? {
        guard readingView == .automation, children.count > 1 else { return nil }
        var minX = Double.infinity, minY = Double.infinity
        var maxX = -Double.infinity, maxY = -Double.infinity
        for child in children {
            let captured = try capture(child, token: token, depth: depth + 1, cache: &cache)
            guard captured.role != "AXSlider", let frame = captured.frame else { continue }
            minX = min(minX, frame.x)
            minY = min(minY, frame.y)
            maxX = max(maxX, frame.x + frame.width)
            maxY = max(maxY, frame.y + frame.height)
        }
        guard minX < maxX, minY < maxY else { return nil }
        do {
            return try ScreenRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        } catch {
            // The children's frames gave no valid box: the indicator rule uses the parent's edge.
            if IOSVideoReadinessBudget.current != nil { throw error }
            Self.log.debug(
                "Content frame of \(children.count, privacy: .public) children rejected: \(error: error)"
            )
            return nil
        }
    }

    private func capture(
        _ element: NSObject,
        token: String,
        depth: Int,
        cache: inout [ObjectIdentifier: CapturedElement]
    ) throws -> CapturedElement {
        try IOSVideoReadinessBudget.current?.check()
        let identity = ObjectIdentifier(element)
        if let existing = cache[identity] { return existing }
        let requestsAtStart = delegate.requestStatistics().count
        try bindTranslation(of: element, token: token)
        let requestsAfterBind = delegate.requestStatistics().count

        // `AXActivationPoint` is asked for by name on purpose: it is NOT in the element's
        // `accessibilityAttributeNames` (22 names listed, it is not among them), yet
        // `accessibilityMultipleAttributes:` returns it. Trusting the list would have dropped it
        // silently. `AXRoleDescription` triggers an extra guest round trip per node and is only
        // surfaced by the assistive accessibility tree, never by Perception.
        var mainAttributes = [
            "AXRole", "AXSubrole", "AXDescription", "AXIdentifier", "AXFrame",
            "AXActivationPoint",
            "AXEnabled", "AXFocused", "AXSelected", "AXHelp", "AXPlaceholderValue",
            "AXTraits", "AXChildren",
        ]
        if readingView == .assistive {
            mainAttributes.append("AXRoleDescription")
        }
        let attributes = try accessibilityAttributes(mainAttributes, of: element)
        try IOSVideoReadinessBudget.current?.check()
        let requestsAfterBatch = delegate.requestStatistics().count
        let role = attributes["AXRole"] as? String
        let subrole = attributes["AXSubrole"] as? String
        let label = attributes["AXDescription"] as? String
        let identifier = attributes["AXIdentifier"] as? String
        let traits = (attributes["AXTraits"] as? NSNumber)?.uint64Value
        let secure = role == "AXSecureTextField"
            || subrole == "AXSecureTextField"
            || traits.map { ($0 & AccessibilityLimits.secureTextFieldTraitBit) != 0 } == true

        let shouldReadValue = Self.shouldReadValue(
            role: role,
            label: label,
            identifier: identifier,
            traitsRaw: traits,
            secure: secure
        )
        let rawValue: Any? = if shouldReadValue {
            try accessibilityAttributes(["AXValue"], of: element)["AXValue"]
        } else {
            nil
        }
        let value = Self.stringValue(rawValue)
        let requestsAfterValue = delegate.requestStatistics().count
        captureRequests.bind += requestsAfterBind - requestsAtStart
        captureRequests.batch += requestsAfterBatch - requestsAfterBind
        captureRequests.value += requestsAfterValue - requestsAfterBatch
        captureRequests.captures += 1
        let flags = IOSAccessibilitySemanticFlags(
            role: role,
            subrole: subrole,
            traitsRaw: traits,
            rawValue: rawValue
        )

        let children = (attributes["AXChildren"] as? [AnyObject] ?? [])
            .compactMap { $0 as? NSObject }
        if Self.navigationOrderProbe, children.count > 1 {
            try probeNavigationOrder(of: element, role: role, children: children)
        }
        let captured = CapturedElement(
            element: element,
            processID: Self.processID(of: element),
            role: role,
            subrole: subrole,
            label: label,
            identifier: identifier,
            value: value,
            help: attributes["AXHelp"] as? String,
            placeholder: attributes["AXPlaceholderValue"] as? String,
            roleDescription: IOSSimulatorHostRoleDescriptions.appOwn(
                attributes["AXRoleDescription"] as? String,
                role: role,
                subrole: subrole
            ),
            frame: Self.frame(attributes["AXFrame"]),
            activationPoint: Self.point(attributes["AXActivationPoint"]),
            enabled: (attributes["AXEnabled"] as? NSNumber)?.boolValue,
            focused: (attributes["AXFocused"] as? NSNumber)?.boolValue,
            selected: (attributes["AXSelected"] as? NSNumber)?.boolValue,
            traitsRaw: traits,
            secure: secure,
            flags: flags,
            children: children
        )
        cache[identity] = captured
        return captured
    }

    /// Probe (`TRAIL_AX_NAVIGATION_PROBE=1` in the daemon's environment): does the translator
    /// expose a navigation order of its own, apart from `AXChildren`? Logs, per container with two
    /// or more children, the names it lists and how the candidate order attributes compare.
    private static let navigationOrderProbe =
        ProcessInfo.processInfo.environment["TRAIL_AX_NAVIGATION_PROBE"] == "1"

    private func probeNavigationOrder(of element: NSObject, role: String?, children: [NSObject]) throws {
        let namesSelector = NSSelectorFromString("accessibilityAttributeNames")
        let names = element.responds(to: namesSelector)
            ? (element.perform(namesSelector)?.takeUnretainedValue() as? [String]) ?? []
            : []
        let candidates = [
            "AXChildrenInNavigationOrder", "AXVisibleChildren", "AXElementsInNavigationOrder",
            "AXLinkedUIElements", "AXContents",
        ]
        let values = try accessibilityAttributes(candidates, of: element)
        var report: [String] = []
        for name in candidates {
            guard let list = values[name] as? [AnyObject] else {
                report.append("\(name)=absent")
                continue
            }
            let ordered = list.compactMap { $0 as? NSObject }
            let same = ordered.count == children.count
                && zip(ordered, children).allSatisfy { $0.isEqual($1) }
            let sameSet = Set(ordered.map { $0.hash }) == Set(children.map { $0.hash })
            report.append("\(name)=\(ordered.count) same=\(same) sameSet=\(sameSet)")
        }
        Self.log.debug(
            "AX nav probe role=\(role ?? "?", privacy: .private) children=\(children.count, privacy: .public) \(report.joined(separator: " "), privacy: .private) names=\(names.joined(separator: ","), privacy: .private)"
        )
    }

    private func isStale(
        _ root: NSObject,
        token: String,
        cache: inout [ObjectIdentifier: CapturedElement]
    ) throws -> Bool {
        let captured = try capture(root, token: token, depth: 0, cache: &cache)
        guard let frame = captured.frame,
              frame.width > 0,
              frame.height > 0,
              !captured.children.isEmpty
        else { return true }
        return false
    }

    /// The root answers with its frame and has no children: nothing on screen to read yet.
    private func isEmptyScreen(
        _ root: NSObject,
        token: String,
        cache: inout [ObjectIdentifier: CapturedElement]
    ) throws -> Bool {
        let captured = try capture(root, token: token, depth: 0, cache: &cache)
        guard let frame = captured.frame else { return false }
        return frame.width > 0 && frame.height > 0 && captured.children.isEmpty
    }

    private func resolveRoot(
        translator: NSObject,
        device: NSObject,
        token: String,
        clientType: Int? = nil
    ) throws -> NSObject? {
        delegate.register(token: token, device: device, clientType: clientType)
        var resolved = false
        defer { if !resolved { delegate.unregister(token: token) } }
        guard let translation = try frontmostTranslation(translator: translator, token: token)
        else { return nil }
        try IOSVideoReadinessBudget.current?.check()
        try setBridgeToken(token, on: translation)
        guard let element = try platformElement(
            translator: translator,
            translation: translation,
            token: token
        ) else { return nil }
        resolved = true
        return element
    }

    private func resolveTranslator() throws -> NSObject {
        if let translator { return translator }
        try loadFrameworks()
        guard let translatorClass = NSClassFromString("AXPTranslator") else {
            throw unavailable(
                "AccessibilityPlatformTranslation did not expose AXPTranslator.",
                code: "ios_accessibility_translator_unavailable"
            )
        }
        let sharedSelector = NSSelectorFromString("sharedInstance")
        guard let metaclass = object_getClass(translatorClass),
              let implementation = class_getMethodImplementation(metaclass, sharedSelector)
        else {
            throw selectorUnavailable(sharedSelector)
        }
        typealias SharedFn = @convention(c) (AnyClass, Selector) -> AnyObject?
        let shared = unsafeBitCast(implementation, to: SharedFn.self)
        guard let result = shared(translatorClass, sharedSelector) as? NSObject else {
            throw unavailable(
                "AXPTranslator shared instance is unavailable.",
                code: "ios_accessibility_translator_unavailable"
            )
        }
        let delegateSelector = NSSelectorFromString("setBridgeTokenDelegate:")
        guard result.responds(to: delegateSelector) else {
            throw selectorUnavailable(delegateSelector)
        }
        result.perform(delegateSelector, with: delegate)
        translator = result
        return result
    }

    private static func clearTranslatorCache(_ translator: NSObject) {
        if IOSSimulatorAccessibilityTranslatorCache.clear(on: translator) == nil {
            Self.log.debug("AXPTranslator fakeElementCache was absent or immutable; continuing without clearing.")
        }
    }

    private func loadFrameworks() throws {
        if frameworks != nil, accessibilityHandle != nil { return }
        let loaded: IOSSimulatorPrivateFrameworks
        do {
            loaded = try IOSSimulatorPrivateFrameworks.loadActive(includingSimulatorKit: false)
        } catch {
            let diagnostic = if case .frameworkLoadFailed = error {
                "ios_accessibility_framework_unavailable"
            } else {
                "ios_accessibility_xcode_unavailable"
            }
            throw unavailable(error.message, code: diagnostic, fields: error.details)
        }
        let accessibilityPath = "/System/Library/PrivateFrameworks/AccessibilityPlatformTranslation.framework/AccessibilityPlatformTranslation"
        guard let accessibility = dlopen(accessibilityPath, RTLD_NOW | RTLD_GLOBAL) else {
            loaded.close()
            throw frameworkUnavailable("AccessibilityPlatformTranslation", path: accessibilityPath)
        }
        frameworks = loaded
        accessibilityHandle = accessibility
    }

    private func resolveBootedDevice(udid: String) throws -> NSObject {
        try loadFrameworks()
        guard let contextClass = NSClassFromString("SimServiceContext") else {
            throw unavailable(
                "CoreSimulator did not expose SimServiceContext.",
                code: "ios_accessibility_core_simulator_unavailable"
            )
        }
        let sharedSelector = NSSelectorFromString("sharedServiceContextForDeveloperDir:error:")
        guard let metaclass = object_getClass(contextClass),
              let sharedImplementation = class_getMethodImplementation(metaclass, sharedSelector)
        else {
            throw selectorUnavailable(sharedSelector)
        }
        typealias SharedFn = @convention(c) (
            AnyClass,
            Selector,
            AnyObject,
            AutoreleasingUnsafeMutablePointer<NSError?>
        ) -> AnyObject?
        let shared = unsafeBitCast(sharedImplementation, to: SharedFn.self)
        var error: NSError?
        guard let context = shared(
            contextClass,
            sharedSelector,
            try developerDirectory() as NSString,
            &error
        ) as? NSObject else {
            throw nativeFailure(error, operation: "resolve CoreSimulator context")
        }

        let setSelector = NSSelectorFromString("defaultDeviceSetWithError:")
        guard let setImplementation = class_getMethodImplementation(
            Swift.type(of: context),
            setSelector
        ) else {
            throw selectorUnavailable(setSelector)
        }
        typealias SetFn = @convention(c) (
            AnyObject,
            Selector,
            AutoreleasingUnsafeMutablePointer<NSError?>
        ) -> AnyObject?
        let makeSet = unsafeBitCast(setImplementation, to: SetFn.self)
        guard let deviceSet = makeSet(context, setSelector, &error) as? NSObject else {
            throw nativeFailure(error, operation: "resolve CoreSimulator device set")
        }
        let devices = (deviceSet.value(forKey: "devices") as? [NSObject])
            ?? (deviceSet.value(forKey: "availableDevices") as? [NSObject])
            ?? []
        guard let device = devices.first(where: {
            let identifier = ($0.value(forKey: "UDID") as? NSUUID)?.uuidString
                ?? ($0.value(forKey: "UDID") as? UUID)?.uuidString
            return identifier?.caseInsensitiveCompare(udid) == .orderedSame
        }) else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The iOS Simulator accessibility device was not found."
            )
        }
        let state = (device.value(forKey: "state") as? NSNumber)?.uintValue
        guard state == 3 else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The iOS Simulator must already be booted for accessibility inspection.",
                retryable: true
            )
        }
        return device
    }

    private func frontmostTranslation(
        translator: NSObject,
        token: String
    ) throws -> NSObject? {
        let selector = NSSelectorFromString(
            "frontmostApplicationWithDisplayId:bridgeDelegateToken:"
        )
        guard let implementation = class_getMethodImplementation(
            Swift.type(of: translator),
            selector
        ) else { throw selectorUnavailable(selector) }
        typealias Function = @convention(c) (
            AnyObject,
            Selector,
            UInt32,
            AnyObject
        ) -> AnyObject?
        return unsafeBitCast(implementation, to: Function.self)(
            translator,
            selector,
            0,
            token as NSString
        ) as? NSObject
    }

    /// AXPTranslator's hit-test addresses the lit panel's native buffer in points: a foldable's
    /// inner panel is portrait-native while its interface is landscape. Upright viewport points
    /// (what callers and node frames use) are rotated back here.
    static func hitTestPoint(_ upright: CGPoint, geometry: ScreenGeometry) -> CGPoint {
        let viewport = geometry.viewportInScreenPoints
        guard let display = geometry.display, display.contentRotation != 0,
              viewport.width > 0, viewport.height > 0, geometry.scale > 0
        else { return upright }
        let native = display.nativeNormalized(
            x: (upright.x - viewport.x) / viewport.width,
            y: (upright.y - viewport.y) / viewport.height
        )
        return CGPoint(
            x: native.x * Double(display.nativePixelSize.width) / geometry.scale,
            y: native.y * Double(display.nativePixelSize.height) / geometry.scale
        )
    }

    /// AXPTranslator's `0` names the main display, which on a foldable is the cover even while the
    /// inner panel is lit; a multi-panel geometry names its lit panel's screen ID instead.
    static func hitTestDisplayID(for geometry: ScreenGeometry) -> UInt32 {
        guard let display = geometry.display, display.isFoldable,
              let identifier = UInt32(exactly: display.identifier)
        else { return 0 }
        return identifier
    }

    private func translatedObject(
        translator: NSObject,
        point: CGPoint,
        displayID: UInt32,
        token: String
    ) throws -> NSObject? {
        let selector = NSSelectorFromString("objectAtPoint:displayId:bridgeDelegateToken:")
        guard let implementation = class_getMethodImplementation(
            Swift.type(of: translator),
            selector
        ) else { throw selectorUnavailable(selector) }
        typealias Function = @convention(c) (
            AnyObject,
            Selector,
            CGPoint,
            UInt32,
            AnyObject
        ) -> AnyObject?
        return unsafeBitCast(implementation, to: Function.self)(
            translator,
            selector,
            point,
            displayID,
            token as NSString
        ) as? NSObject
    }

    private func platformElement(
        translator: NSObject,
        translation: NSObject,
        token: String
    ) throws -> NSObject? {
        let selector = NSSelectorFromString("macPlatformElementFromTranslation:")
        guard translator.responds(to: selector) else { throw selectorUnavailable(selector) }
        guard let element = translator.perform(selector, with: translation)?
            .takeUnretainedValue() as? NSObject
        else { return nil }
        try bindTranslation(of: element, token: token)
        return element
    }

    private func bindTranslation(of element: NSObject, token: String) throws {
        let selector = NSSelectorFromString("translation")
        guard element.responds(to: selector),
              let translation = element.perform(selector)?.takeUnretainedValue() as? NSObject
        else { return }
        try setBridgeToken(token, on: translation)
    }

    private func setBridgeToken(_ token: String, on translation: NSObject) throws {
        let selector = NSSelectorFromString("setBridgeDelegateToken:")
        guard translation.responds(to: selector) else { throw selectorUnavailable(selector) }
        translation.perform(selector, with: token as NSString)
    }

    private func accessibilityAttributes(
        _ names: [String],
        of element: NSObject
    ) throws -> [String: Any] {
        let batchSelector = NSSelectorFromString("accessibilityMultipleAttributes:")
        guard element.responds(to: batchSelector),
              let dictionary = element.perform(batchSelector, with: names as NSArray)?
                .takeUnretainedValue() as? NSDictionary
        else {
            throw unavailable(
                "AXPTranslator does not expose bounded batch attribute reads.",
                code: "ios_accessibility_attribute_batch_unavailable"
            )
        }
        var result: [String: Any] = [:]
        for name in names {
            if let value = dictionary[name], !(value is NSNull) {
                result[name] = value
            }
        }
        return result
    }

    static func shouldReadValue(
        role: String?,
        label: String?,
        identifier: String?,
        traitsRaw: UInt64?,
        secure: Bool
    ) -> Bool {
        guard !secure, provenSafeToReadValue(role: role), let role else { return false }
        let adjustableTraitBit: UInt64 = 1 << 12
        let hasValueTrait = traitsRaw.map {
            ($0 & (adjustableTraitBit
                | AccessibilityLimits.toggleButtonTraitBit
                | IOSAccessibilityRoles.updatesFrequentlyTraitBit)) != 0
        } ?? false
        if hasValueTrait { return true }
        switch role {
        case "AXApplication", "AXWindow", "AXScrollArea", "AXToolbar", "AXTabGroup",
             "AXList", "AXTable", "AXOutline", "AXCollection", "AXWebArea",
             "AXKeyboard", "AXKey", "AXImage", "AXHeading":
            return false
        case "AXGroup":
            return !(label?.isEmpty ?? true) || !(identifier?.isEmpty ?? true)
        case "AXStaticText":
            return label?.isEmpty ?? true
        default:
            return true
        }
    }

    private static func provenSafeToReadValue(role: String?) -> Bool {
        guard let role, !role.isEmpty, role != "AXUnknown" else { return false }
        if ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"].contains(role) {
            return true
        }
        let unsafeMarkers = [
            "TextField", "TextArea", "TextInput", "SearchField", "ComboBox",
            "Password", "Secure",
        ]
        return !unsafeMarkers.contains(where: { role.localizedCaseInsensitiveContains($0) })
    }

    /// The process behind an element's translation (`AXPTranslationObject.pid`), or `nil` when
    /// the active Xcode does not expose it.
    private static func processID(of element: NSObject) -> Int32? {
        let translationSelector = NSSelectorFromString("translation")
        guard element.responds(to: translationSelector),
              let translation = element.perform(translationSelector)?.takeUnretainedValue() as? NSObject
        else { return nil }
        let selector = NSSelectorFromString("pid")
        guard translation.responds(to: selector),
              let implementation = class_getMethodImplementation(Swift.type(of: translation), selector)
        else { return nil }
        typealias Function = @convention(c) (AnyObject, Selector) -> Int32
        return unsafeBitCast(implementation, to: Function.self)(translation, selector)
    }

    private static func stringValue(_ value: Any?) -> String? {
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private static func frame(_ value: Any?) -> ScreenRect? {
        guard let value = value as? NSValue else { return nil }
        let rect = value.rectValue
        return try? ScreenRect(
            x: rect.origin.x,
            y: rect.origin.y,
            width: rect.size.width,
            height: rect.size.height
        )
    }

    private static func point(_ value: Any?) -> ScreenPoint? {
        guard let value = value as? NSValue else { return nil }
        let point = value.pointValue
        return try? ScreenPoint(x: point.x, y: point.y)
    }

    private func developerDirectory() throws -> String {
        try loadFrameworks()
        guard let frameworks else {
            throw unavailable(
                "The active Xcode developer directory could not be resolved.",
                code: "ios_accessibility_xcode_unavailable"
            )
        }
        return frameworks.toolchain.developerDirectory
    }

    private func frameworkUnavailable(_ name: String, path: String) -> TrailError {
        unavailable(
            "The private \(name) framework could not be loaded.",
            code: "ios_accessibility_framework_unavailable",
            fields: [.init(key: "path", value: path)]
        )
    }

    private func selectorUnavailable(_ selector: Selector) -> TrailError {
        unavailable(
            "The active Xcode changed a required accessibility selector.",
            code: "ios_accessibility_selector_unavailable",
            fields: [.init(key: "selector", value: NSStringFromSelector(selector))]
        )
    }

    private func nativeFailure(_ error: NSError?, operation: String) -> TrailError {
        unavailable(
            "The iOS Simulator could not \(operation).",
            code: "ios_accessibility_native_failure",
            fields: error.map { [.init(key: "nativeError", value: $0.localizedDescription)] } ?? []
        )
    }

    private func unavailable(
        _ message: String,
        code: String,
        fields: [TrailErrorDetail] = []
    ) -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: message,
            retryable: true,
            details: [.init(key: "diagnostic", value: code)] + fields
        )
    }
}

private struct AccessibilityHitTestContext {
    let translator: NSObject
    let token: String
}

enum IOSSimulatorAccessibilityHitTestBatch {
    static let maximumPointCount = 64

    static func perform<Context, Output>(
        points: [CGPoint],
        prepare: () throws -> Context,
        cleanup: (Context) -> Void,
        hitTest: (Context, CGPoint) throws -> Output?
    ) throws -> [Output?] {
        guard !points.isEmpty else { return [] }
        guard points.count <= maximumPointCount else {
            throw TrailError(
                code: .invalidArgument,
                message: "An iOS Simulator accessibility hit-test batch is too large.",
                details: [
                    .init(key: "actualPointCount", value: String(points.count)),
                    .init(key: "maximumPointCount", value: String(maximumPointCount)),
                ]
            )
        }

        try Task.checkCancellation()
        let context = try prepare()
        defer { cleanup(context) }

        var results: [Output?] = []
        results.reserveCapacity(points.count)
        for point in points {
            try Task.checkCancellation()
            results.append(try hitTest(context, point))
        }
        return results
    }
}

extension IOSSimulatorAccessibilityBridge: IOSSimulatorHostAccessibilitySettingsControlling {
    public nonisolated func readHostSetting(
        _ key: AccessibilitySettingKey,
        deviceUDID: String
    ) async throws -> String {
        try await readiness.interactive {
            try await readSetting(key, deviceUDID: deviceUDID)
        }
    }

    private func readSetting(_ key: AccessibilitySettingKey, deviceUDID: String) throws -> String {
        guard key.isFastHostSetting else {
            throw TrailError(
                code: .invalidArgument,
                message: "The requested accessibility setting is not host-backed."
            )
        }
        let device = try resolveBootedDevice(udid: deviceUDID)
        let raw: Int64
        switch key {
        case .appearance:
            raw = try integerSetting("currentUIInterfaceStyle", device: device)
            guard let value = [1: "light", 2: "dark"][raw] else {
                throw unreadableSetting(key, raw: raw)
            }
            return value
        case .textSize:
            raw = try integerSetting("currentContentSizeCategory", device: device)
            guard (1 ... AccessibilitySettingsCatalog.iOSContentSizes.count).contains(Int(raw))
            else { throw unreadableSetting(key, raw: raw) }
            return AccessibilitySettingsCatalog.iOSContentSizes[Int(raw) - 1]
        case .increaseContrast:
            raw = try integerSetting("currentIncreaseContrastMode", device: device)
            guard raw >= 1 else { throw unreadableSetting(key, raw: raw) }
            return raw > 1 ? "on" : "off"
        default:
            preconditionFailure("Host setting guard and switch are inconsistent")
        }
    }

    public nonisolated func setHostSetting(
        _ key: AccessibilitySettingKey,
        value: String,
        deviceUDID: String
    ) async throws {
        try await readiness.interactive {
            try await setSetting(key, value: value, deviceUDID: deviceUDID)
        }
    }

    private func setSetting(_ key: AccessibilitySettingKey, value: String, deviceUDID: String) throws {
        try AccessibilitySettingsCatalog.validate(
            key: key,
            value: value,
            in: AccessibilitySettingsCatalog.iOS
        )
        guard key.isFastHostSetting else {
            throw TrailError(
                code: .invalidArgument,
                message: "The requested accessibility setting is not host-backed."
            )
        }
        let device = try resolveBootedDevice(udid: deviceUDID)
        switch key {
        case .appearance:
            try setIntegerSetting(
                "setUIInterfaceStyle:error:",
                value: value == "light" ? 1 : 2,
                device: device,
                key: key
            )
        case .textSize:
            guard let index = AccessibilitySettingsCatalog.iOSContentSizes.firstIndex(of: value)
            else { throw unreadableSetting(key, raw: -1) }
            try setIntegerSetting(
                "setContentSizeCategory:error:",
                value: Int64(index + 1),
                device: device,
                key: key
            )
        case .increaseContrast:
            try setBooleanSetting(
                "setIncreaseContrastEnabled:error:",
                value: value == "on",
                device: device,
                key: key
            )
        default:
            preconditionFailure("Host setting guard and switch are inconsistent")
        }
    }

    private func integerSetting(_ selectorName: String, device: NSObject) throws -> Int64 {
        let selector = NSSelectorFromString(selectorName)
        guard device.responds(to: selector),
              let implementation = class_getMethodImplementation(Swift.type(of: device), selector)
        else { throw selectorUnavailable(selector) }
        typealias Function = @convention(c) (AnyObject, Selector) -> Int64
        return unsafeBitCast(implementation, to: Function.self)(device, selector)
    }

    private func setIntegerSetting(
        _ selectorName: String,
        value: Int64,
        device: NSObject,
        key: AccessibilitySettingKey
    ) throws {
        let selector = NSSelectorFromString(selectorName)
        guard device.responds(to: selector),
              let implementation = class_getMethodImplementation(Swift.type(of: device), selector)
        else { throw selectorUnavailable(selector) }
        typealias Function = @convention(c) (
            AnyObject,
            Selector,
            Int64,
            AutoreleasingUnsafeMutablePointer<NSError?>
        ) -> Bool
        var error: NSError?
        guard unsafeBitCast(implementation, to: Function.self)(device, selector, value, &error)
        else { throw settingMutationFailure(key, error: error) }
    }

    private func setBooleanSetting(
        _ selectorName: String,
        value: Bool,
        device: NSObject,
        key: AccessibilitySettingKey
    ) throws {
        let selector = NSSelectorFromString(selectorName)
        guard device.responds(to: selector),
              let implementation = class_getMethodImplementation(Swift.type(of: device), selector)
        else { throw selectorUnavailable(selector) }
        typealias Function = @convention(c) (
            AnyObject,
            Selector,
            Bool,
            AutoreleasingUnsafeMutablePointer<NSError?>
        ) -> Bool
        var error: NSError?
        guard unsafeBitCast(implementation, to: Function.self)(device, selector, value, &error)
        else { throw settingMutationFailure(key, error: error) }
    }

    private func unreadableSetting(_ key: AccessibilitySettingKey, raw: Int64) -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "The iOS Simulator accessibility setting is unreadable.",
            retryable: true,
            details: [
                .init(key: "setting", value: key.rawValue),
                .init(key: "rawValue", value: String(raw)),
            ]
        )
    }

    private func settingMutationFailure(
        _ key: AccessibilitySettingKey,
        error: NSError?
    ) -> TrailError {
        TrailError(
            code: .hostTransportUnavailable,
            message: "The iOS Simulator accessibility setting could not be applied.",
            retryable: true,
            details: [
                .init(key: "setting", value: key.rawValue),
                .init(key: "cause", value: error?.localizedDescription ?? "unknown"),
            ]
        )
    }
}

private struct CapturedElement {
    let element: NSObject

    var identity: IOSSimulatorFieldIdentity? {
        let selector = NSSelectorFromString("translation")
        guard let processID, element.responds(to: selector),
              let translation = element.perform(selector)?.takeUnretainedValue() as? NSObject,
              translation.responds(to: NSSelectorFromString("objectID")),
              let number = translation.value(forKey: "objectID") as? NSNumber, number.uint64Value != 0
        else { return nil }
        return IOSSimulatorFieldIdentity(processID: processID, objectID: number.uint64Value)
    }

    /// The guest process the element belongs to. The keyboard reports the app's own process;
    /// the status bar, found by hit-test over the app's area, reports SpringBoard's.
    let processID: Int32?
    let role: String?
    let subrole: String?
    let label: String?
    let identifier: String?
    let value: String?
    let help: String?
    let placeholder: String?
    let roleDescription: String?
    let frame: ScreenRect?
    let activationPoint: ScreenPoint?
    let enabled: Bool?
    let focused: Bool?
    let selected: Bool?
    let traitsRaw: UInt64?
    let secure: Bool
    let flags: IOSAccessibilitySemanticFlags
    let children: [NSObject]

    func node(index: Int, parentIndex: Int?, depth: Int) throws -> AccessibilityNode {
        try AccessibilityNode(
            index: index,
            parentIndex: parentIndex,
            depth: depth,
            role: role,
            subrole: subrole,
            label: label,
            identifier: identifier,
            value: value,
            help: help,
            placeholder: placeholder,
            roleDescription: roleDescription,
            frameInScreenPoints: frame,
            activationPointInScreenPoints: activationPoint,
            enabled: enabled,
            focused: focused,
            selected: selected,
            traitsRaw: traitsRaw,
            secure: secure,
            heading: flags.heading,
            checkable: flags.checkable,
            checked: flags.checked
        )
    }
}

private final class AccessibilityTranslationDelegate: NSObject, @unchecked Sendable {
    typealias ResponseBlock = @convention(block) (AnyObject) -> AnyObject
    typealias CompletionBlock = @convention(block) (AnyObject?) -> Void

    /// Round trips to the guest so far, and the time spent waiting for their answers.
    struct RequestStatistics {
        var count = 0
        var nanoseconds: UInt64 = 0

        func since(_ earlier: RequestStatistics) -> RequestStatistics {
            RequestStatistics(count: count - earlier.count, nanoseconds: nanoseconds - earlier.nanoseconds)
        }
    }

    private let lock = NSLock()
    private var devicesByToken: [String: (device: NSObject, clientType: Int?, budget: IOSVideoReadinessBudget?)] = [:]
    private let statistics = OSAllocatedUnfairLock(initialState: RequestStatistics())

    func requestStatistics() -> RequestStatistics {
        statistics.withLock { $0 }
    }
    private let callbackQueue = DispatchQueue(label: "app.vivaz.trail.accessibility.callback")

    /// `clientType`: what every request of this token but a hit-test is sent as (`nil`: the
    /// translator's own). See `IOSAccessibilityTreeView`.
    func register(token: String, device: NSObject, clientType: Int? = nil) {
        lock.withLock { devicesByToken[token] = (device, clientType, IOSVideoReadinessBudget.current) }
    }

    func unregister(token: String) {
        _ = lock.withLock { devicesByToken.removeValue(forKey: token) }
    }

    @objc(accessibilityTranslationDelegateBridgeCallbackWithToken:)
    func bridgeCallback(token: String) -> AnyObject {
        let registration = lock.withLock { devicesByToken[token] }
        let device = registration?.device
        let clientType = registration?.clientType
        let budget = registration?.budget
        let queue = callbackQueue
        let statistics = statistics
        let block: ResponseBlock = { request in
            guard let device else { return Self.emptyResponse() }
            let selector = NSSelectorFromString(
                "sendAccessibilityRequestAsync:completionQueue:completionHandler:"
            )
            guard let implementation = class_getMethodImplementation(
                Swift.type(of: device),
                selector
            ) else {
                budget?.finish()
                return Self.emptyResponse()
            }
            typealias SendFn = @convention(c) (
                AnyObject,
                Selector,
                AnyObject,
                DispatchQueue,
                CompletionBlock
            ) -> Void
            let send = unsafeBitCast(implementation, to: SendFn.self)
            let group = DispatchGroup()
            group.enter()
            let responseLock = NSLock()
            var response: AnyObject?
            let completion: CompletionBlock = { value in
                responseLock.withLock { response = value }
                group.leave()
            }
            if let clientType { Self.apply(clientType: clientType, to: request) }
            let started = DispatchTime.now()
            let deadline = budget?.requestDeadline(at: started)
            if budget != nil, deadline == nil {
                group.leave()
                return Self.emptyResponse()
            }
            send(device, selector, request, queue, completion)
            let result = group.wait(timeout: deadline ?? (.now() + 10))
            let finished = DispatchTime.now()
            let waited = finished.uptimeNanoseconds - started.uptimeNanoseconds
            statistics.withLock {
                $0.count += 1
                $0.nanoseconds += waited
            }
            let answer = responseLock.withLock { response }
            if let budget, let deadline {
                guard budget.requestDeadline(at: finished) != nil else { return Self.emptyResponse() }
                guard result == .success, finished < deadline else {
                    Self.log.debug("Video accessibility round trip exceeded its budget after \(waited / 1_000, privacy: .public) µs")
                    budget.finish()
                    return Self.emptyResponse()
                }
                // The translator handles missing optional attributes and empty
                // hit tests. The finished tree still has to pass Perception's
                // completeness and readiness checks.
                guard let answer, !(answer is NSError) else {
                    Self.log.debug("Video accessibility request returned no response")
                    budget.finish()
                    return Self.emptyResponse()
                }
            }
            return answer ?? Self.emptyResponse()
        }
        return block as AnyObject
    }

    /// A hit-test request (`requestType` 6) keeps the translator's client type: another one
    /// changes how the guest answers a point.
    static let hitTestRequestType = 6

    private static let seenRequestTypes = OSAllocatedUnfairLock(initialState: Set<Int>())
    private static let log = TrailLogger(.ios, "accessibility.tree")

    private static func apply(clientType: Int, to request: AnyObject) {
        guard let object = request as? NSObject,
              object.responds(to: NSSelectorFromString("setClientType:")),
              object.responds(to: NSSelectorFromString("requestType"))
        else { return }
        let requestType = (object.value(forKey: "requestType") as? NSNumber)?.intValue
        if let requestType, seenRequestTypes.withLock({ $0.insert(requestType).inserted }) {
            // The hit-test rule rests on its request type being 6 (AXe v2.0.4 found it so); a
            // runtime that numbers it otherwise shows here first.
            Self.log.debug(
                "AX request type seen: \(requestType, privacy: .public) (hit-test is \(hitTestRequestType, privacy: .public))"
            )
        }
        guard requestType != hitTestRequestType else { return }
        object.setValue(NSNumber(value: clientType), forKey: "clientType")
    }

    @objc(accessibilityTranslationConvertPlatformFrameToSystem:withToken:)
    func convertPlatformFrame(_ rect: CGRect, withToken _: String) -> CGRect {
        rect
    }

    @objc(accessibilityTranslationRootParentWithToken:)
    func rootParent(withToken _: String) -> AnyObject? {
        nil
    }

    private static func emptyResponse() -> AnyObject {
        guard let responseClass = NSClassFromString("AXPTranslatorResponse") else {
            return NSObject()
        }
        let selector = NSSelectorFromString("emptyResponse")
        guard let metaclass = object_getClass(responseClass),
              let implementation = class_getMethodImplementation(metaclass, selector)
        else { return NSObject() }
        typealias EmptyFn = @convention(c) (AnyClass, Selector) -> AnyObject?
        return unsafeBitCast(implementation, to: EmptyFn.self)(responseClass, selector)
            ?? NSObject()
    }
}

/// The host's translator (`AXPTranslator`) fills `AXRoleDescription` with AppKit's default text for the
/// element's role, in the Mac's language ("botão" on a pt-BR Mac for an en_US simulator), not in
/// the simulator's. Those defaults say nothing the role and traits do not, so they are dropped; a
/// description the app set (`accessibilityRoleDescription`) is not an AppKit default and stays.
enum IOSSimulatorHostRoleDescriptions {
    /// The description, unless it is the one AppKit gives this element's own role (with its subrole
    /// or none) in this process's language: the host's translator fills that in, the app did not.
    /// Only the element's role counts, so an app that describes a button as "link" keeps it.
    static func appOwn(_ value: String?, role: String?, subrole: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        guard let role, !role.isEmpty else { return value }
        let appKitRole = NSAccessibility.Role(rawValue: role)
        let defaults = [
            subrole.flatMap { appKitRole.description(with: NSAccessibility.Subrole(rawValue: $0)) },
            appKitRole.description(with: nil),
        ]
        return defaults.contains(value) ? nil : value
    }
}

/// Clears `AXPTranslator`'s process-wide `fakeElementCache` (`NSMutableDictionary` mapping
/// `AXPTranslationObject` to `AXPMacPlatformElement`). The framework never evicts entries, so when
/// a guest recycles view addresses across screen transitions (React Native tabs, modals, lists),
/// reused `AXPMacPlatformElement` instances return stale `_cachedRole` and selective-cache values.
enum IOSSimulatorAccessibilityTranslatorCache {
    @discardableResult
    static func clear(on translator: NSObject) -> Int? {
        let getter = NSSelectorFromString("fakeElementCache")
        guard translator.responds(to: getter),
              let cache = translator.perform(getter)?.takeUnretainedValue() as? NSMutableDictionary
        else { return nil }
        let evicted = cache.count
        if evicted > 0 {
            cache.removeAllObjects()
        }
        return evicted
    }
}

extension IOSSimulatorAccessibilityBridge: IOSAccessibilityFieldWriting {
    package nonisolated func fieldIdentity(
        deviceID: String, geometry: ScreenGeometry, point: NormalizedPoint, editor: IOSFieldEditor
    ) async throws -> IOSSimulatorFieldIdentity {
        try await readiness.interactive {
            try await readFieldIdentity(deviceID: deviceID, geometry: geometry, point: point, editor: editor)
        }
    }

    private func readFieldIdentity(
        deviceID: String, geometry: ScreenGeometry, point: NormalizedPoint, editor: IOSFieldEditor
    ) throws -> IOSSimulatorFieldIdentity {
        let viewport = geometry.viewportInScreenPoints
        let location = CGPoint(x: viewport.x + point.x * viewport.width, y: viewport.y + point.y * viewport.height)
        var identity: IOSSimulatorFieldIdentity?
        _ = try hitTest(deviceUDID: deviceID, pointsInScreenPoints: [location], geometry: geometry,
                        view: Self.perceptionView) { captured in
            let candidate = IOSAccessibilitySurfaceAdapter.candidate(try captured.node(index: 0, parentIndex: nil, depth: 0))
            guard editor.matches(candidate, traits: captured.traitsRaw) else {
                throw IOSFieldEditor.unidentified(.pointOnAnotherElement)
            }
            identity = captured.identity
        }
        guard let identity else { throw IOSFieldEditor.unidentified(.pointOnAnotherElement) }
        return identity
    }

    package nonisolated func focusedFieldIdentity(
        deviceID: String, geometry: ScreenGeometry, applicationID: String, editor: IOSFieldEditor
    ) async throws -> Result<IOSSimulatorFieldIdentity, IOSFocusMiss> {
        try await readiness.interactive {
            try await readFocusedFieldIdentity(
                deviceID: deviceID, geometry: geometry, applicationID: applicationID, editor: editor
            )
        }
    }

    private func readFocusedFieldIdentity(
        deviceID: String, geometry: ScreenGeometry, applicationID: String, editor: IOSFieldEditor
    ) async throws -> Result<IOSSimulatorFieldIdentity, IOSFocusMiss> {
        try await withTree(deviceUDID: deviceID, geometry: geometry, view: Self.perceptionView) { report, objects, _ in
            let tree = IOSAccessibilitySurfaceAdapter.tree(report, geometry: geometry).attributed()
            let receiver: IOSAccessibilityTreeNode
            switch IOSAccessibilityFocus.focusReceiver(in: tree, editor: editor, applicationID: applicationID) {
            case let .success(node): receiver = node
            case let .failure(miss): return .failure(miss)
            }
            let matches = objects.filter { $0.identifier == editor.identifier }
            guard matches.count == 1, let field = matches.first else { return .failure(.identifierNotUnique) }
            guard field.processID == receiver.processID else { return .failure(.otherProcess) }
            guard let identity = field.identity else { return .failure(.objectChanged) }
            return .success(identity)
        }
    }
}
