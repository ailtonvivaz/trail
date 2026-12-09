import CoreGraphics
import Foundation
import Synchronization
import Testing

@testable import TrailIOSDevice

/// Serves attribute answers for a synthetic tree and counts which pids were asked about.
final class FakeAXTree: RemoteAXRequesting, @unchecked Sendable {
    private let state = Mutex(State())
    private struct State {
        var attributes: [AXPTranslationObject: KeyedArchiveValue] = [:]
        var asked: [Int64] = []
        var hit: AXPTranslationObject?
        var appRoots: [Int64: AXPTranslationObject] = [:]
    }

    var askedPIDs: [Int64] { state.withLock { $0.asked } }

    static func object(_ id: UInt64, pid: Int64 = 10) -> AXPTranslationObject {
        AXPTranslationObject(pid: pid, objectID: id, isApplicationElement: false)
    }

    func add(
        _ object: AXPTranslationObject, label: String = "", frame: (Double, Double, Double, Double)? = nil,
        children: [AXPTranslationObject] = [], automationType: Int64 = 1, traits: UInt64 = 0,
        remotePID: Int64? = nil
    ) {
        var entries: [KeyedArchiveEntry] = [
            .init(key: .integer(AXPAttribute.label.rawValue), value: .string(label)),
            .init(key: .integer(AXPAttribute.automationType.rawValue), value: .integer(automationType)),
            .init(key: .integer(AXPAttribute.traits.rawValue), value: .integer(Int64(bitPattern: traits))),
            .init(key: .integer(AXPAttribute.isElement.rawValue), value: .bool(true)),
            .init(
                key: .integer(AXPAttribute.navigationOrder.rawValue), value: .array(children.map { .object($0) })),
        ]
        if let frame {
            entries.append(
                .init(
                    key: .integer(AXPAttribute.frame.rawValue),
                    value: .rect(x: frame.0, y: frame.1, width: frame.2, height: frame.3)))
        }
        if let remotePID {
            entries.append(.init(key: .integer(AXPAttribute.isRemote.rawValue), value: .bool(true)))
            entries.append(.init(key: .integer(AXPAttribute.remotePID.rawValue), value: .integer(remotePID)))
        }
        state.withLock { $0.attributes[object] = .dictionary(entries) }
    }

    func setHit(_ object: AXPTranslationObject?) { state.withLock { $0.hit = object } }
    func setAppRoot(pid: Int64, _ object: AXPTranslationObject) { state.withLock { $0.appRoots[pid] = object } }

    func request(_ request: AXPTranslatorRequest) async throws -> AXPTranslatorResponse {
        state.withLock { state in
            switch request.type {
            case .attributes:
                guard let object = request.object else { return Self.empty(request) }
                state.asked.append(object.pid)
                return AXPTranslatorResponse(
                    requestType: 5, attribute: 0, notification: 0,
                    error: state.attributes[object] == nil ? 1 : 0, object: object,
                    result: state.attributes[object] ?? .null)
            case .hitTest:
                return AXPTranslatorResponse(
                    requestType: 6, attribute: 0, notification: 0, error: 0, object: nil,
                    result: state.hit.map { .object($0) } ?? .null)
            case .applicationObject:
                var pid: Int64 = 0
                if case .integer(let value)? = request.parameters?.value(forStringKey: "pid") { pid = value }
                return AXPTranslatorResponse(
                    requestType: 1, attribute: 0, notification: 0, error: 0, object: nil,
                    result: state.appRoots[pid].map { .object($0) } ?? .null)
            default:
                return Self.empty(request)
            }
        }
    }

    private static func empty(_ request: AXPTranslatorRequest) -> AXPTranslatorResponse {
        AXPTranslatorResponse(
            requestType: request.type.rawValue, attribute: 0, notification: 0, error: 1, object: nil, result: .null)
    }
}

@Suite("IOSDeviceAccessibilityReader", .timeLimit(.minutes(1)))
struct IOSDeviceAccessibilityReaderTests {
    private typealias Tree = FakeAXTree

    @Test("Walk is pre-order by navigation order with frames and flags")
    func preOrder() async throws {
        let tree = Tree()
        let root = Tree.object(1), a = Tree.object(2), b = Tree.object(3), c = Tree.object(4)
        tree.add(root, label: "root", children: [a, b])
        tree.add(a, label: "a", frame: (0, 10, 100, 20), children: [c], automationType: 9)
        tree.add(c, label: "c")
        tree.add(b, label: "b")
        let walk = try await IOSDeviceAccessibilityReader(requester: tree).walk(root: root, allowedPIDs: [])
        #expect(walk.nodes.map(\.label) == ["root", "a", "c", "b"])
        #expect(walk.nodes.map(\.depth) == [0, 1, 2, 1])
        #expect(walk.nodes[2].parentIndex == 1)
        #expect(walk.nodes[1].frame == CGRect(x: 0, y: 10, width: 100, height: 20))
        #expect(walk.nodes[1].automationType == 9)
        #expect(walk.truncation == nil)
    }

    @Test("A foreign process is never asked about")
    func foreignPIDSkipped() async throws {
        let tree = Tree()
        let root = Tree.object(1), own = Tree.object(2), foreign = Tree.object(3, pid: 99)
        tree.add(root, children: [own, foreign])
        tree.add(own)
        tree.add(foreign, label: "secret")
        let walk = try await IOSDeviceAccessibilityReader(requester: tree).walk(root: root, allowedPIDs: [])
        #expect(walk.nodes.count == 2)
        #expect(!tree.askedPIDs.contains(99))
    }

    @Test("A remote pid named by an allowed node becomes allowed")
    func remotePIDFollowed() async throws {
        let tree = Tree()
        let root = Tree.object(1), web = Tree.object(2), inner = Tree.object(3, pid: 55)
        tree.add(root, children: [web])
        tree.add(web, children: [inner], remotePID: 55)
        tree.add(inner, label: "inner")
        let walk = try await IOSDeviceAccessibilityReader(requester: tree).walk(root: root, allowedPIDs: [])
        #expect(walk.nodes.map(\.label) == ["", "", "inner"])
        #expect(tree.askedPIDs.contains(55))
    }

    @Test("Limits truncate with a reason")
    func limits() async throws {
        let tree = Tree()
        let root = Tree.object(1)
        let kids = (2...20).map { Tree.object(UInt64($0)) }
        tree.add(root, children: kids)
        for kid in kids { tree.add(kid) }
        let reader = IOSDeviceAccessibilityReader(requester: tree)
        let capped = try await reader.walk(root: root, allowedPIDs: [], limits: .init(maxNodes: 5))
        #expect(capped.nodes.count == 5)
        #expect(capped.truncation == .nodeLimit)
        let shallow = try await reader.walk(root: root, allowedPIDs: [], limits: .init(maxDepth: 0))
        #expect(shallow.nodes.count == 1)
        #expect(shallow.truncation == .depthLimit)
    }

    @Test("A cycle in the tree is walked once")
    func cycle() async throws {
        let tree = Tree()
        let root = Tree.object(1), a = Tree.object(2)
        tree.add(root, children: [a])
        tree.add(a, children: [root])
        let walk = try await IOSDeviceAccessibilityReader(requester: tree).walk(root: root, allowedPIDs: [])
        #expect(walk.nodes.count == 2)
    }

    @Test("An element the phone refuses is skipped")
    func refusedElement() async throws {
        let tree = Tree()
        let root = Tree.object(1), gone = Tree.object(2)
        tree.add(root, children: [gone])
        let walk = try await IOSDeviceAccessibilityReader(requester: tree).walk(root: root, allowedPIDs: [])
        #expect(walk.nodes.count == 1)
    }

    @Test("Application root and hit test")
    func rootAndHit() async throws {
        let tree = Tree()
        let root = Tree.object(1), target = Tree.object(7)
        tree.setAppRoot(pid: 10, root)
        tree.add(target, label: "target", frame: (1, 2, 3, 4))
        tree.setHit(target)
        let reader = IOSDeviceAccessibilityReader(requester: tree)
        #expect(try await reader.applicationRoot(pid: 10) == root)
        await #expect(throws: IOSDeviceAXReadError.noApplicationObject(pid: 11)) {
            try await reader.applicationRoot(pid: 11)
        }
        #expect(try await reader.hitTest(at: CGPoint(x: 5, y: 5))?.label == "target")
        tree.setHit(nil)
        #expect(try await reader.hitTest(at: CGPoint(x: 5, y: 5)) == nil)
    }

    @Test("A recorded Settings tree walks into real nodes")
    func recordedTree() async throws {
        let fixture = try RemoteAXFixture("settings-accessibility")
        var decoder = DTXStreamDecoder()
        var attributes: [AXPTranslationObject: KeyedArchiveValue] = [:]
        var app: AXPTranslationObject?
        for entry in fixture.entries(direction: "rx") {
            for message in try decoder.feed(fixture.bytes(entry)) where message.selector == "processDataFromRemoteDevice:" {
                guard let argument = message.arguments.first, let response = AXPCodec.decodeRemotePayload(argument),
                    case .array(let list)? = response.result.value(forStringKey: "treeDump")
                else { continue }
                for item in list {
                    guard case .response(let inner) = item else { continue }
                    if inner.requestType == AXPRequestType.frontmostApplication.rawValue, case .object(let o) = inner.result {
                        app = o
                    }
                    if inner.requestType == AXPRequestType.attributes.rawValue, let object = inner.object {
                        attributes[object] = inner.result
                    }
                }
            }
        }
        let tree = Tree()
        for (object, result) in attributes {
            let parsed = IOSDeviceAccessibilityReader.makeNode(object: object, attributes: result, parentIndex: nil, depth: 0)
            tree.add(
                object, label: parsed.node.label,
                frame: parsed.node.frame.map { (Double($0.minX), Double($0.minY), Double($0.width), Double($0.height)) },
                children: parsed.children, automationType: Int64(parsed.node.automationType), traits: parsed.node.traits)
        }
        let root = try #require(app)
        let walk = try await IOSDeviceAccessibilityReader(requester: tree).walk(root: root, allowedPIDs: [])
        #expect(walk.nodes.count > 3)
        #expect(walk.nodes.contains { !$0.label.isEmpty && $0.frame != nil })
    }
}
