import Foundation
import Testing
import TrailIOSDevice
import TrailRuntime
import TrailTools
@testable import TrailIOSDeviceTools

@Suite("Physical iOS device accessibility tree tools (X-13)", .timeLimit(.minutes(1)))
struct IOSDeviceAccessibilityTreeToolTests {
    private static let bundleID = "com.example.app"

    private static func geometry() throws -> ScreenGeometry {
        try ScreenGeometry(viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 402, height: 874), scale: 3)
    }

    private static func rect(_ x: Double, _ y: Double, _ width: Double, _ height: Double) throws -> ScreenRect {
        try ScreenRect(x: x, y: y, width: width, height: height)
    }

    @Test("The payload carries the app on every node, the AX roles, the flags and the keyboard frame")
    func payload() throws {
        let nodes = [
            IOSDeviceAccessibilityTreeNode(index: 0, role: "AXApplication", label: "Example"),
            IOSDeviceAccessibilityTreeNode(
                index: 1, parentIndex: 0, depth: 1, role: "AXButton", label: "Pay", identifier: "pay",
                frameInScreenPoints: try Self.rect(20, 100, 120, 44), nativeRole: "automation:9"),
            IOSDeviceAccessibilityTreeNode(
                index: 2, parentIndex: 0, depth: 1, role: "AXTextField", subrole: "AXSecureTextField", secure: true),
            IOSDeviceAccessibilityTreeNode(
                index: 3, parentIndex: 0, depth: 1, role: "AXSwitch", value: "1", checkable: true, checked: true),
        ]
        let reading = IOSDeviceAccessibilityTreeReading(
            applicationID: Self.bundleID, geometry: try Self.geometry(), nodes: nodes,
            keyboardFrame: try Self.rect(0, 500, 402, 300))
        let payload = try IOSDeviceToolsProvider.treePayload(reading)

        #expect(payload.applicationID == Self.bundleID)
        #expect(payload.nodes.allSatisfy { $0.applicationID == Self.bundleID })
        #expect(payload.nodes.map(\.role) == ["AXApplication", "AXButton", "AXTextField", "AXSwitch"])
        #expect(payload.nodes[1].identifier == "pay" && payload.nodes[1].nativeRole == "automation:9")
        #expect(payload.nodes[2].secure && payload.nodes[2].value == nil)
        #expect(payload.nodes[3].checked == true)
        #expect(payload.keyboardFrame?.height == 300)
        #expect(payload.truncationReason == nil)
    }

    @Test("A walk longer than the payload's bound is cut at it, parents first, and says node_limit")
    func nodeBound() throws {
        let limit = AccessibilityLimits.maximumNodeCount
        let nodes = (0 ..< limit + 5).map {
            IOSDeviceAccessibilityTreeNode(index: $0, parentIndex: $0 == 0 ? nil : 0, depth: $0 == 0 ? 0 : 1, role: "AXGroup")
        }
        let reading = IOSDeviceAccessibilityTreeReading(
            applicationID: Self.bundleID, geometry: try Self.geometry(), nodes: nodes)
        let payload = try IOSDeviceToolsProvider.treePayload(reading)
        #expect(payload.nodes.count == limit)
        #expect(payload.truncationReason == "node_limit")
    }

    @Test("A walk the phone cut keeps its own reason")
    func walkTruncation() throws {
        let reading = IOSDeviceAccessibilityTreeReading(
            applicationID: Self.bundleID, geometry: try Self.geometry(),
            nodes: [IOSDeviceAccessibilityTreeNode(index: 0, role: "AXApplication")], truncationReason: "time_budget")
        #expect(try IOSDeviceToolsProvider.treePayload(reading).truncationReason == "time_budget")
    }

    @Test("A hit node maps like a tree node, with the owner the connection named (none for another process)")
    func hitNode() throws {
        let node = IOSDeviceAccessibilityTreeNode(index: 0, role: "AXButton", label: "Pay")
        #expect(try IOSDeviceToolsProvider.accessibilityNode(node, applicationID: Self.bundleID).applicationID == Self.bundleID)
        #expect(try IOSDeviceToolsProvider.accessibilityNode(node, applicationID: nil).applicationID == nil)
    }

    @Test("The accessibility capability offers the tree and the hit test, ready, next to the settings")
    func capability() throws {
        let report = IOSDeviceStateCapabilities.report(offeredServices: [IOSDeviceServiceName.configuration])
        let entry = try #require(report.first { $0.id == .accessibility })
        let ready = Set(entry.operations.filter { $0.status == .ready }.map(\.id))
        #expect(ready.isSuperset(of: ["tree", "hitTest", "settings.read", "settings.set", "settings.restore"]))
        let without = IOSDeviceStateCapabilities.report(offeredServices: [])
        let unavailable = try #require(without.first { $0.id == .accessibility })
        #expect(unavailable.operations.allSatisfy { $0.status == .unavailable && $0.diagnostic != nil })
    }
}
