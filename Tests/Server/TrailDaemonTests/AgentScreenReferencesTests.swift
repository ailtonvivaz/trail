import Foundation
import Testing
@testable import TrailRuntime

@testable import TrailDaemon

@Suite("Agent screen references")
struct AgentScreenReferencesTests {
    @Test("e23 and @e23 name the element node-23; anything else is not a reference", arguments: [
        ("e23", "node-23"), ("@e23", "node-23"), ("e0", "node-0"),
    ])
    func referencesNameANode(reference: String, node: String) {
        #expect(AgentScreenReferences.elementIdentifier(forReference: reference) == node)
    }

    @Test("Text that only looks like a reference is refused", arguments: ["", "e", "@", "23", "ex1", "node-23", "@@e1", "e-1"])
    func notAReference(text: String) {
        #expect(AgentScreenReferences.elementIdentifier(forReference: text) == nil)
    }

    @Test("A recorded screen answers with the identity of the element, per device")
    func recordsPerDevice() throws {
        let registry = AgentScreenReferences()
        let device = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "A")
        let other = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "B")
        let first = AgentScreenReferences.Reader(deviceID: device, kind: .cli, instanceID: "first")
        let second = AgentScreenReferences.Reader(deviceID: device, kind: .cli, instanceID: "second")
        let mcp = AgentScreenReferences.Reader(deviceID: device, kind: .mcp, instanceID: "first")
        let another = AgentScreenReferences.Reader(deviceID: other, kind: .cli, instanceID: "first")
        #expect(registry.resolve("@e1", for: first) == nil)

        let snapshot = try PerceptionSnapshot.referenceFixture()
        registry.record(snapshot, for: first)
        let element = try #require(snapshot.elements.first { $0.elementID == "node-1" })
        #expect(registry.resolve("@e1", for: first)?.stableID == element.stableID)
        #expect(registry.resolve("e1", for: another) == nil)
        #expect(registry.resolve("e1", for: second) == nil)
        #expect(registry.resolve("e1", for: mcp) == nil)
        registry.record(try .referenceFixture(identifier: "cancel"), for: second)
        let secondElement = try #require(registry.resolve("e1", for: second))
        #expect(secondElement.stableID != element.stableID)
        #expect(registry.resolve("e1", for: first)?.stableID == element.stableID)
        #expect(registry.resolve("e1", for: first)?.screen == snapshot.reference)
        #expect(registry.resolve("e999", for: first) == nil)
    }
}

private extension PerceptionSnapshot {
    static func referenceFixture(identifier: String = "pay") throws -> PerceptionSnapshot {
        let nodes = [
            PlatformPerceptionNode(
                index: 0, parentIndex: nil, role: .application, platformRole: "AXApplication",
                frameInScreenPoints: try ScreenRect(x: 0, y: 0, width: 400, height: 800), enabled: true
            ),
            PlatformPerceptionNode(
                index: 1, parentIndex: 0, role: .button, platformRole: "AXButton",
                accessibilityIdentifier: identifier,
                frameInScreenPoints: try ScreenRect(x: 20, y: 100, width: 300, height: 40), enabled: true
            ),
        ]
        return try PerceptionSnapshotBuilder.build(
            observation: PlatformPerceptionObservation(
                applicationID: "app.trail.fixture",
                geometry: try ScreenGeometry(
                    viewportInScreenPoints: try ScreenRect(x: 0, y: 0, width: 400, height: 800),
                    scale: 3
                ),
                nodes: nodes
            ),
            request: PerceptionRequest(applicationID: "app.trail.fixture"),
            snapshotID: "snapshot",
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "device"),
            sessionID: "session",
            generation: 1,
            mutationSequence: 0,
            capturedAtMonotonicNanoseconds: 1
        )
    }
}
