import Foundation
import Testing
@testable import TrailClient
import struct TrailRuntime.AgentPerceptionProjector
import TrailAPITypes

/// Daemon-served perception JSON decoded by the real TrailClient mapping: neither side is faked,
/// so a projection shape one side emits and the other rejects cannot stay green.
@Suite("Perception wire contract: daemon mapper to TrailClient decode")
struct PerceptionWireContractTests {
    @Test("The agent projection crosses the wire as a flat, stable-ID-grounded list")
    func agentProjectionDecodes() async throws {
        let snapshot = try await decode(DaemonPerceptionWire.responseJSON(projection: .agent))

        #expect(snapshot.projection == .agent)
        #expect(snapshot.elements.map(\.label) == ["Continue", "Cancel", "Welcome"])
        #expect(snapshot.elements.map(\.elementID) == ["node-0", "node-1", "node-2"])
        #expect(snapshot.elements.allSatisfy { $0.parentElementID == nil && $0.depth == 0 })
        #expect(snapshot.elements.allSatisfy { $0.stableID.hasPrefix("stable-") })
        // Scaffolding filtered on purpose is not truncation (B6).
        #expect(snapshot.omittedElementCount == 0)
        #expect(!snapshot.truncated)
        #expect(snapshot.quality == .complete)
        #expect(snapshot.offscreen == nil)
        #expect(snapshot.metadata.correlationID == DaemonPerceptionWire.correlationID)
    }

    @Test("Clipped text and off-screen hints cross the wire (B3/B4)")
    func clippingAndOffscreenDecode() async throws {
        let snapshot = try await decode(DaemonPerceptionWire.responseJSON(
            projection: .agent,
            withClippingAndOffscreen: true
        ))

        let clipped = try #require(snapshot.elements.first { $0.clippedFields != nil })
        #expect(clipped.clippedFields == [.label])
        #expect(clipped.label?.count == 80)
        #expect(clipped.label?.hasSuffix("…") == true)
        #expect(!snapshot.elements.contains { $0.label == "Footer" })
        let hint = try #require(snapshot.offscreen?.first)
        #expect(hint.side == .below)
        #expect(hint.count == 1)
        #expect(hint.labels == ["Footer"])
        #expect(!snapshot.truncated)
        #expect(snapshot.keyboardVisible == true)
        #expect(snapshot.readiness == .ready)
        #expect(!snapshot.elements.contains { $0.role == .key || $0.role == .keyboard })
    }

    @Test(
        "The canonical projection crosses the wire as the full pre-order tree",
        arguments: [DaemonPerceptionWire.Projection.omitted, .canonical]
    )
    func canonicalProjectionDecodes(projection: DaemonPerceptionWire.Projection) async throws {
        let snapshot = try await decode(DaemonPerceptionWire.responseJSON(projection: projection))

        #expect(snapshot.projection == .canonical)
        #expect(snapshot.elements.map(\.parentElementID) == [nil, "node-0", "node-1", "node-1", "node-3", "node-1"])
        #expect(snapshot.elements.map(\.depth) == [0, 1, 2, 2, 3, 2])
        #expect(snapshot.omittedElementCount == 0)
        #expect(!snapshot.truncated)
    }

    @Test("An agent stable ID is the canonical one's prefix, so agent references ground on the canonical tree")
    func agentStableIDsGroundOnCanonicalTree() async throws {
        let agent = try await decode(DaemonPerceptionWire.responseJSON(projection: .agent))
        let canonical = try await decode(DaemonPerceptionWire.responseJSON(projection: .canonical))
        let canonicalByStableID = Dictionary(
            uniqueKeysWithValues: canonical.elements.map {
                (AgentPerceptionProjector.agentStableID($0.stableID), $0)
            }
        )

        for element in agent.elements {
            let grounded = try #require(canonicalByStableID[element.stableID])
            #expect(grounded.label == element.label)
            #expect(grounded.frameInScreenPoints == element.frameInScreenPoints)
        }
        #expect(agent.semanticFingerprint == canonical.semanticFingerprint)
    }

    @Test("A flat element list labelled canonical is still rejected as a broken tree")
    func flatListLabelledCanonicalIsRejected() async throws {
        let json = try await DaemonPerceptionWire.responseJSON(projection: .agent)
        var object = try #require(try JSONSerialization.jsonObject(with: json) as? [String: Any])
        object["projection"] = "canonical"
        let relabelled = try JSONSerialization.data(withJSONObject: object)

        #expect(throws: TrailClientError.self) {
            try GeneratedModelMapper.perceptionSnapshot(
                JSONDecoder().decode(Components.Schemas.PerceptionSnapshotResponse.self, from: relabelled)
            )
        }
    }

    private func decode(_ json: Data) throws -> PerceptionSnapshot {
        try GeneratedModelMapper.perceptionSnapshot(
            JSONDecoder().decode(Components.Schemas.PerceptionSnapshotResponse.self, from: json)
        )
    }
}
