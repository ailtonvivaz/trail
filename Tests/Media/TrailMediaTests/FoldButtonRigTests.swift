import Foundation
import RealityKit
import simd
import Testing
@testable import TrailMedia

/// The iPhone Duo's buttons, found in Apple's model by their press clips. Skipped when the active
/// Xcode does not carry the model.
@MainActor
@Suite("Fold button rigs")
struct FoldButtonRigTests {
    /// Apple's model is a mutable entity tree (renderer reparents it, buttons get pushed), so every
    /// test loads its own: the load is the Duo tests' cost (about 1 s each) and cannot be shared.
    private static func asset() async throws -> FoldModelAsset? {
        guard let url = await FoldModelLocator.modelURL() else { return nil }
        return try await FoldModelAsset.load(from: url, shell: .dark)
    }

    @Test("Every Duo button has its own joint, vertices and a way out")
    func duoButtons() async throws {
        guard let asset = try await Self.asset() else { return }
        let rigs = Dictionary(uniqueKeysWithValues: asset.buttons.map { ($0.button, $0) })
        #expect(Set(rigs.keys) == Set(FoldButton.allCases))
        #expect(Set(asset.buttons.map(\.joint)).count == asset.buttons.count)
        for rig in asset.buttons {
            #expect(!rig.vertices.isEmpty)
            #expect(abs(simd_length(rig.outward) - 1) < 1e-3)
        }
        // The volume rocker comes out together; power does not ride with it.
        if let up = rigs[.volumeUp], let down = rigs[.volumeDown], let power = rigs[.power] {
            #expect(up.cluster == down.cluster)
            #expect(power.cluster != up.cluster)
        }
    }

    @Test("A press moves the button's vertices into the body, a slide moves them out")
    func pressMovesTheButton() async throws {
        guard let asset = try await Self.asset() else { return }
        let renderer = try await FoldSceneRenderer(asset: asset)
        let pose = FoldPose(hingeAngle: 180, scene: simd_quatf(ix: 0, iy: 0, iz: 0, r: 1), foldTurnShare: 0)
        func center(_ push: Float) -> FoldButtonPlacement? {
            renderer.setButtonPush([.power: push * 0.1])
            renderer.apply(pose)
            return renderer.buttonPlacements().first { $0.button == .power }
        }
        let rest = try #require(center(0))
        let pressed = try #require(center(1))
        let out = try #require(center(-1))
        #expect(simd_dot(pressed.center - rest.center, rest.outward) < 0)
        #expect(simd_dot(out.center - rest.center, rest.outward) > 0)
    }
}
