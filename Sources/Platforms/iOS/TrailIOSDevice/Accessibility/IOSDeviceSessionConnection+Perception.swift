import Foundation
import TrailIOSAccessibility
import TrailLogging
import TrailRuntime

/// Perception of a physical iPhone from the remote accessibility service.
///
/// The capture reads the requested application's own tree by pid: the app root, then the walk. An app that is not
/// on screen answers an invisible root and is refused `application_not_foreground`; a locked device answers
/// `device_locked` before any read (nothing leaks from a lock screen). Reading never opens the mirror.
extension IOSDeviceSessionConnection: PerceptionOutputConnection, ScreenContentChangeObserving {
    public var perceptionScope: PerceptionScope { .application }

    public func capturePerception(_ request: PerceptionRequest) async throws -> PlatformPerceptionObservation {
        let walk = try await readApplicationTree(applicationID: request.applicationID)
        let geometry = try await treeGeometry(rootFrame: walk.nodes.first?.frame)
        if let overlay = try await readSystemOverlay(over: walk, viewport: geometry.viewportInScreenPoints) {
            return try IOSDeviceAccessibilityPerceptionMapper.observation(
                overlay.walk, applicationID: request.applicationID, geometry: geometry, systemOwner: overlay.owner)
        }
        return try IOSDeviceAccessibilityPerceptionMapper.observation(
            walk, applicationID: request.applicationID, geometry: geometry)
    }

    /// One centre hit detects a SpringBoard alert over the app. Additional hits look for WebKit content
    /// when there are gaps in the app tree. Only an explicitly identified SpringBoard gets a root walk.
    func readSystemOverlay(
        over walk: IOSDeviceAXWalk, viewport: ScreenRect
    ) async throws -> (walk: IOSDeviceAXWalk, owner: String?)? {
        guard let appRoot = walk.nodes.first else { return nil }
        let appPIDs = Set(walk.nodes.map(\.object.pid))
            .union(walk.nodes.filter { $0.isRemote && $0.remotePID > 0 }.map(\.remotePID))
        let area = appRoot.frame.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil }
            ?? CGRect(x: viewport.x, y: viewport.y, width: viewport.width, height: viewport.height)
        let (remoteAX, processLookup) = try await requireReadableAccessibility()
        let knownObjects = Set(walk.nodes.map(\.object))
        let webFrames = walk.nodes.compactMap { node -> CGRect? in
            guard IOSAutomationElementType(rawValue: node.automationType) == .webView,
                let frame = node.frame else { return nil }
            let visible = frame.intersection(area)
            return visible.isEmpty ? nil : visible
        }
        let nativeElementFrames = walk.nodes.dropFirst().compactMap { node in
            node.isVisible && node.isElement && node.childCount == 0 ? node.frame : nil
        }
        var probes = [CGPoint(x: area.midX, y: area.midY)]
        probes += webFrames.prefix(8).map { CGPoint(x: $0.midX, y: $0.midY) }
        for y in [0.25, 0.75] {
            for x in [0.2, 0.5, 0.8] {
                let point = CGPoint(x: area.minX + area.width * x, y: area.minY + area.height * y)
                if !nativeElementFrames.contains(where: { $0.contains(point) }) {
                    probes.append(point)
                }
            }
        }

        var result = walk
        var seen = knownObjects
        var surfaces: [Int64: IOSDeviceApplicationProcessLookup.ForeignAccessibilitySurface]?
        var testedPoints: [CGPoint] = []
        for (index, point) in probes.enumerated() {
            guard !testedPoints.contains(point) else { continue }
            testedPoints.append(point)
            guard let object = try await remoteAX.withReader({ try await $0.hitObject(at: point) }),
                object.pid != appRoot.object.pid, seen.insert(object).inserted else { continue }
            if appPIDs.contains(object.pid) {
                if let hit = try await remoteAX.withReader({ try await $0.node(object, parentIndex: nil, depth: 0)?.node }) {
                    result = result.includingVisibleHit(hit)
                }
                continue
            }
            if surfaces == nil {
                do {
                    surfaces = try await processLookup.foreignAccessibilitySurfaces()
                } catch let failure as IOSDeviceServiceFailure {
                    throw IOSDeviceFailureContainment.trailError(
                        failure, kind: .read, deviceID: deviceID, generationAlive: generation.isAlive)
                }
            }
            switch surfaces?[object.pid] {
            case .webContent:
                let region = webFrames.first(where: { $0.contains(point) }) ?? area
                let initial = result
                let sampled = try await remoteAX.withReader { reader in
                    try await Self.sampleWebContent(reader: reader, initial: initial, initialHit: object,
                                                    point: point, region: region)
                }
                return (sampled, nil)
            case .springBoard where index == 0:
                let surface = try await remoteAX.withReader { reader in
                    let root = try await reader.applicationRoot(pid: object.pid)
                    return try await reader.walk(root: root, allowedPIDs: [object.pid])
                }
                guard surface.nodes.count > 1 else { return nil }
                Self.logger.debug("SpringBoard surface over the application", ["nodes": .public(surface.nodes.count)])
                return (surface, IOSDeviceApplicationProcessLookup.springBoard)
            default:
                continue
            }
        }
        return (result, nil)
    }

    /// Hit tests can recover individual visible web elements when AXP omits the WebView subtree after scrolling.
    /// Probe the usual grid positions, but request attributes only for distinct hits of that visible process.
    private static func sampleWebContent(
        reader: IOSDeviceAccessibilityReader, initial: IOSDeviceAXWalk, initialHit: AXPTranslationObject,
        point: CGPoint, region: CGRect
    ) async throws -> IOSDeviceAXWalk {
        var result = initial
        var seen = Set(initial.nodes.map(\.object))
        if seen.insert(initialHit).inserted,
            let hit = try await reader.node(initialHit, parentIndex: nil, depth: 0)?.node {
            result = result.includingVisibleHit(hit)
        }
        let rowCount = 24
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        for row in 0..<rowCount {
            guard ContinuousClock.now < deadline else { break }
            let position = CGPoint(x: point.x, y: region.minY + region.height * (CGFloat(row) + 0.5) / CGFloat(rowCount))
            if let object = try await reader.hitObject(at: position), object.pid == initialHit.pid,
                seen.insert(object).inserted,
                let hit = try await reader.node(object, parentIndex: nil, depth: 0)?.node {
                result = result.includingVisibleHit(hit)
            }
        }
        return result
    }

    /// Signals when the tree of the application under test changed, read on a timer while somebody observes it
    /// (the phone's pushes do not tell). A last-resort poll declared in `ObservationPollExceptions`
    /// (`ios_device_screen_tree`), never running without a subscriber.
    public func screenContentChanges() async throws -> AsyncStream<Void> {
        guard remoteAX != nil, processLookup != nil else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This physical device offers no accessibility tree.",
                retryable: false,
                details: [.init(key: "deviceId", value: deviceID.rawValue)])
        }
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task { [weak self] in
                var last: Int?
                // The loop runs about once a second: a failure is logged when it changes, not on every tick.
                var lastFailure: String?
                while !Task.isCancelled {
                    guard let self else { break }
                    if let applicationID = await self.sessionBinding.selectedApplicationID() {
                        do {
                            let walk = try await self.readApplicationTree(applicationID: applicationID)
                            let signature = Self.signature(of: walk)
                            if let last, last != signature { continuation.yield() }
                            last = signature
                            lastFailure = nil
                        } catch {
                            // The read can fail while the app restarts or the phone is busy; the next tick retries.
                            let failure = String(describing: error)
                            if failure != lastFailure, !Task.isCancelled {
                                lastFailure = failure
                                Self.logger.debug(
                                    "screen tree poll could not read the application tree",
                                    ["error.type": .type(of: error), "error": .error(error)]
                                )
                            }
                        }
                    }
                    do { try await self.clock.sleep(for: Self.screenTreePollInterval) } catch { break }
                }
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    static let screenTreePollInterval: Duration = .seconds(1)

    /// A hash of what the user would perceive: role, text, frame and state of each node. Not a value anyone sees.
    static func signature(of walk: IOSDeviceAXWalk) -> Int {
        var hasher = Hasher()
        for node in walk.nodes {
            hasher.combine(node.automationType)
            hasher.combine(node.label)
            hasher.combine(node.value)
            hasher.combine(node.identifier)
            hasher.combine(node.isEnabled)
            hasher.combine(node.isSelected)
            hasher.combine(node.frame?.minX)
            hasher.combine(node.frame?.minY)
            hasher.combine(node.frame?.width)
            hasher.combine(node.frame?.height)
        }
        return hasher.finalize()
    }

    /// What every read of the phone's accessibility tree needs first: the Session is open, the service and the
    /// process lookup exist, and the device is unlocked (nothing leaks from a lock screen).
    func requireReadableAccessibility() async throws -> (remoteAX: IOSDeviceRemoteAXSession, lookup: IOSDeviceApplicationProcessLookup) {
        guard teardown.withLock({ $0 == nil }) else {
            throw notReady("The physical device session is closed.", reason: "session_closed")
        }
        guard let remoteAX, let processLookup else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This physical device offers no accessibility tree.",
                retryable: false,
                details: [.init(key: "deviceId", value: deviceID.rawValue)])
        }
        switch await deviceLockState() {
        case .locked: throw TrailError.deviceLocked(capability: "perception")
        case .unlocked: break
        default:
            throw notReady("The device is still preparing; retry shortly.", reason: "device_preparing")
        }
        return (remoteAX, processLookup)
    }

    /// One walk of the app's tree: lock check, pid, root (visible or refused), then the walk.
    func readApplicationTree(applicationID: String) async throws -> IOSDeviceAXWalk {
        let (remoteAX, processLookup) = try await requireReadableAccessibility()
        let pid = try await resolvePID(of: applicationID, lookup: processLookup)
        do {
            return try await remoteAX.withReader { reader in
                try await Self.walkApplication(reader: reader, pid: Int64(pid), applicationID: applicationID)
            }
        } catch let error as TrailError where error.code == .applicationNotRunning {
            // The process the kept pid named is gone: read the list again next time.
            await processLookup.forget(applicationID)
            throw error
        }
    }

    func resolvePID(of applicationID: String, lookup: IOSDeviceApplicationProcessLookup) async throws -> UInt32 {
        do {
            if let pid = try await lookup.processID(of: applicationID) { return pid }
        } catch let failure as IOSDeviceServiceFailure {
            throw IOSDeviceFailureContainment.trailError(
                failure, kind: .read, deviceID: deviceID, generationAlive: generation.isAlive)
        }
        throw TrailError(
            code: .applicationNotRunning,
            message: "The application is not running on the device. Launch it first.",
            retryable: true,
            details: [.init(key: "applicationId", value: applicationID)])
    }

    private static func walkApplication(
        reader: IOSDeviceAccessibilityReader, pid: Int64, applicationID: String
    ) async throws -> IOSDeviceAXWalk {
        let root: AXPTranslationObject
        do { root = try await reader.applicationRoot(pid: pid) } catch IOSDeviceAXReadError.noApplicationObject {
            throw applicationNotRunning(applicationID)
        }
        // A background app answers its root with no `isVisible` and no children: that is "not in front".
        guard let rootNode = try await reader.node(root, parentIndex: nil, depth: 0), rootNode.node.isVisible,
            rootNode.node.childCount > 0
        else {
            throw TrailError(
                code: .applicationNotForeground,
                message: "The application is not in front of the device.",
                retryable: true,
                details: [.init(key: "applicationId", value: applicationID)])
        }
        return try await reader.walk(root: root, allowedPIDs: [pid], rootRead: rootNode)
    }

    private static func applicationNotRunning(_ applicationID: String) -> TrailError {
        TrailError(
            code: .applicationNotRunning,
            message: "The application is not running on the device. Launch it first.",
            retryable: true,
            details: [.init(key: "applicationId", value: applicationID)])
    }
}
