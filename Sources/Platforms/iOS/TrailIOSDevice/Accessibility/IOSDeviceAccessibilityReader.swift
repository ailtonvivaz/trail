import CoreGraphics
import Foundation
import TrailLogging

/// What the reader needs from the connection: one request, one answer. `RemoteAXClient` is it; tests use a fake.
protocol RemoteAXRequesting: Sendable {
    func request(_ request: AXPTranslatorRequest) async throws -> AXPTranslatorResponse
}

extension RemoteAXClient: RemoteAXRequesting {}

/// One element as the phone reports it, before any mapping to Trail's vocabulary.
struct IOSDeviceAXNode: Equatable, Sendable {
    /// This node moved to another place in a grafted walk: only its parent and depth change.
    func reparented(parentIndex: Int, depth: Int) -> IOSDeviceAXNode {
        IOSDeviceAXNode(
            object: object, parentIndex: parentIndex, depth: depth, label: label, value: value,
            placeholder: placeholder, valueDescription: valueDescription, identifier: identifier, frame: frame,
            automationType: automationType, role: role, traits: traits, isElement: isElement, isEnabled: isEnabled,
            isSelected: isSelected, isFocused: isFocused, isVisible: isVisible, isRemote: isRemote,
            remotePID: remotePID, childCount: childCount, help: help)
    }

    let object: AXPTranslationObject
    /// Index of the parent in the walk's node list; `nil` for a root.
    let parentIndex: Int?
    let depth: Int
    let label: String
    let value: String
    let placeholder: String
    let valueDescription: String
    let identifier: String
    /// In points, in the UI's orientation.
    let frame: CGRect?
    /// Raw `XCUIElementType`.
    let automationType: Int
    /// Raw AXP role: opaque, kept for `platformRole` only.
    let role: Int64
    let traits: UInt64
    let isElement: Bool
    let isEnabled: Bool
    let isSelected: Bool
    let isFocused: Bool
    let isVisible: Bool
    let isRemote: Bool
    let remotePID: Int64
    let childCount: Int
    var help: String = ""
}

struct IOSDeviceAXWalkLimits: Sendable, Equatable {
    var maxNodes = 10_000
    var maxDepth = 60
    var timeBudget: Duration = .seconds(5)
}

enum IOSDeviceAXTruncation: String, Sendable, Equatable {
    case hitTestOnly = "hit_test_only"
    case nodeLimit = "node_limit"
    case depthLimit = "depth_limit"
    case timeBudget = "time_budget"
}

struct IOSDeviceAXWalk: Equatable, Sendable {
    var nodes: [IOSDeviceAXNode]
    var truncation: IOSDeviceAXTruncation?
    var requests: Int
}

enum IOSDeviceAXReadError: Error, Equatable, Sendable {
    case noApplicationObject(pid: Int64)
}

/// Reads the accessibility tree of the apps on screen, one element per request.
///
/// It only ever asks about processes it was told about: the app on screen, the web content processes that app
/// points at (`remotePID`), and explicitly named roots such as the SpringBoard. Asking a background process
/// freezes the phone's `axauditd` for everybody, so any other process is skipped, never requested.
///
/// Logging carries counts, pids, types and times, never labels, values or identifiers.
struct IOSDeviceAccessibilityReader: Sendable {
    private static let logger = TrailLogger(.ios, "device-ax-reader")
    let requester: any RemoteAXRequesting

    /// Root element of the app with process id `pid` (type 1).
    func applicationRoot(pid: Int64) async throws -> AXPTranslationObject {
        let response = try await requester.request(.applicationObject(pid: pid))
        guard case .object(let object) = response.result else {
            throw IOSDeviceAXReadError.noApplicationObject(pid: pid)
        }
        return object
    }

    /// The attributes of one element (type 5), `nil` when the phone answers with an error or no dictionary.
    func node(
        _ object: AXPTranslationObject, parentIndex: Int?, depth: Int
    ) async throws -> (node: IOSDeviceAXNode, children: [AXPTranslationObject])? {
        let response = try await requester.request(.attributes(of: object))
        guard response.error == 0, response.object == nil || response.object == object,
              case .dictionary = response.result else { return nil }
        return Self.makeNode(object: object, attributes: response.result, parentIndex: parentIndex, depth: depth)
    }

    /// Pre-order walk of `root`, children in navigation order. `allowedPIDs` is the starting set of processes
    /// the walk may ask about; it grows with the `remotePID` of visited nodes of an allowed process.
    func walk(
        root: AXPTranslationObject, allowedPIDs: Set<Int64>, limits: IOSDeviceAXWalkLimits = .init(),
        rootRead: (node: IOSDeviceAXNode, children: [AXPTranslationObject])? = nil
    ) async throws -> IOSDeviceAXWalk {
        var allowed = allowedPIDs.union([root.pid])
        let deadline = ContinuousClock.now.advanced(by: limits.timeBudget)
        var stack: [(object: AXPTranslationObject, parent: Int?, depth: Int)] = [(root, nil, 0)]
        var seen: Set<AXPTranslationObject> = []
        var nodes: [IOSDeviceAXNode] = []
        var truncation: IOSDeviceAXTruncation?
        var requests = 0
        var skippedErrors = 0
        var skippedForeign = 0
        while let item = stack.popLast() {
            guard allowed.contains(item.object.pid) else {
                skippedForeign += 1
                continue
            }
            guard seen.insert(item.object).inserted else { continue }
            if item.depth > limits.maxDepth {
                truncation = truncation ?? .depthLimit
                continue
            }
            if nodes.count >= limits.maxNodes {
                truncation = .nodeLimit
                break
            }
            if ContinuousClock.now >= deadline {
                truncation = .timeBudget
                break
            }
            let read: (node: IOSDeviceAXNode, children: [AXPTranslationObject])?
            if item.depth == 0, let rootRead {
                read = rootRead
            } else {
                requests += 1
                read = try await node(item.object, parentIndex: item.parent, depth: item.depth)
            }
            guard let read else {
                skippedErrors += 1
                continue
            }
            nodes.append(read.node)
            if read.node.isRemote, read.node.remotePID > 0 { allowed.insert(read.node.remotePID) }
            let index = nodes.count - 1
            for child in read.children.reversed() { stack.append((child, index, item.depth + 1)) }
        }
        Self.logger.debug(
            "remote AX walk finished",
            [
                "nodes": .public(nodes.count), "requests": .public(requests),
                "skippedErrors": .public(skippedErrors), "skippedForeign": .public(skippedForeign),
            ])
        return IOSDeviceAXWalk(nodes: nodes, truncation: truncation, requests: requests)
    }

    /// The element at `point` (type 6), in the UI's coordinate space, with its attributes. The hit element may
    /// belong to any process drawing at that point; the caller decides whether it counts.
    func hitTest(at point: CGPoint) async throws -> IOSDeviceAXNode? {
        guard let object = try await hitObject(at: point) else { return nil }
        return try await node(object, parentIndex: nil, depth: 0)?.node
    }

    func hitObject(at point: CGPoint) async throws -> AXPTranslationObject? {
        let response = try await requester.request(.hitTest(at: point))
        guard response.error == 0, case .object(let object) = response.result else { return nil }
        return object
    }

    // MARK: Mapping the answer

    static func makeNode(
        object: AXPTranslationObject, attributes: KeyedArchiveValue, parentIndex: Int?, depth: Int
    ) -> (node: IOSDeviceAXNode, children: [AXPTranslationObject]) {
        func text(_ attribute: AXPAttribute) -> String { attributes.value(for: attribute)?.text ?? "" }
        func flag(_ attribute: AXPAttribute, default fallback: Bool) -> Bool {
            attributes.value(for: attribute)?.boolValue ?? fallback
        }
        var childList: [KeyedArchiveValue] = []
        if case .array(let order)? = attributes.value(for: .navigationOrder) {
            childList = order
        } else if case .array(let plain)? = attributes.value(for: .children) {
            childList = plain
        }
        let children: [AXPTranslationObject] = childList.compactMap {
            if case .object(let child) = $0 { child } else { nil }
        }
        var frame: CGRect?
        if case .rect(let x, let y, let width, let height)? = attributes.value(for: .frame) {
            frame = CGRect(x: x, y: y, width: width, height: height)
        }
        let node = IOSDeviceAXNode(
            object: object, parentIndex: parentIndex, depth: depth,
            label: text(.label), value: text(.value), placeholder: text(.placeholder),
            valueDescription: text(.valueDescription), identifier: text(.identifier), frame: frame,
            automationType: Int(attributes.value(for: .automationType)?.integerValue ?? 0),
            role: attributes.value(for: .role)?.integerValue ?? 0,
            traits: attributes.value(for: .traits)?.unsignedValue ?? 0,
            isElement: flag(.isElement, default: false), isEnabled: flag(.isEnabled, default: true),
            isSelected: flag(.isSelected, default: false), isFocused: flag(.isFocused, default: false),
            isVisible: flag(.isVisible, default: true), isRemote: flag(.isRemote, default: false),
            remotePID: attributes.value(for: .remotePID)?.integerValue ?? 0, childCount: children.count,
            help: text(.help))
        return (node, children)
    }
}

extension IOSDeviceAXWalk {
    func includingVisibleHit(_ hit: IOSDeviceAXNode) -> IOSDeviceAXWalk {
        guard !nodes.isEmpty, !nodes.contains(where: { $0.object == hit.object }) else { return self }
        return IOSDeviceAXWalk(
            nodes: nodes + [hit.reparented(parentIndex: 0, depth: 1)],
            truncation: truncation ?? .hitTestOnly, requests: requests)
    }
}
