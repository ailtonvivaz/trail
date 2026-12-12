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
        #expect(registry.stableID(forReference: "@e1", deviceID: device) == nil)

        let snapshot = try PerceptionSnapshot.referenceFixture()
        registry.record(snapshot, deviceID: device)
        let element = try #require(snapshot.elements.first { $0.elementID == "node-1" })
        #expect(registry.stableID(forReference: "@e1", deviceID: device) == element.stableID)
        #expect(registry.stableID(forReference: "e1", deviceID: other) == nil)
        #expect(registry.stableID(forReference: "e999", deviceID: device) == nil)
    }
}

private extension PerceptionSnapshot {
    static func referenceFixture() throws -> PerceptionSnapshot {
        let nodes = [
            PlatformPerceptionNode(
                index: 0, parentIndex: nil, role: .application, platformRole: "AXApplication",
                frameInScreenPoints: try ScreenRect(x: 0, y: 0, width: 400, height: 800), enabled: true
            ),
            PlatformPerceptionNode(
                index: 1, parentIndex: 0, role: .button, platformRole: "AXButton",
                accessibilityIdentifier: "pay",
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
