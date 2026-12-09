import Testing
@testable import TrailDesktop

@Suite("Mirror Interaction Policy")
struct MirrorInteractionPolicyTests {
    @Test("Device mode owns pointer lifecycle and typing")
    func deviceModeOwnsDeviceInput() {
        let policy = MirrorInteractionPolicy(
            accessibilityInspecting: false,
            perceptionInspecting: false
        )

        for intent in deviceInputIntents {
            #expect(policy.route(intent) == .device)
        }
        #expect(policy.route(.hover) == .ignored)
        #expect(policy.route(.select) == .ignored)
    }

    @Test("Accessibility inspection owns hover and selection only")
    func accessibilityInspectionIsExclusive() {
        let policy = MirrorInteractionPolicy(
            accessibilityInspecting: true,
            perceptionInspecting: false
        )

        #expect(policy.route(.hover) == .accessibilityInspector)
        #expect(policy.route(.select) == .accessibilityInspector)
        for intent in deviceInputIntents {
            #expect(policy.route(intent) == .ignored)
        }
    }

    @Test("Perception inspection owns hover and selection only")
    func perceptionInspectionIsExclusive() {
        let policy = MirrorInteractionPolicy(
            accessibilityInspecting: false,
            perceptionInspecting: true
        )

        #expect(policy.route(.hover) == .perceptionInspector)
        #expect(policy.route(.select) == .perceptionInspector)
        for intent in deviceInputIntents {
            #expect(policy.route(intent) == .ignored)
        }
    }

    @Test("Accessibility wins a transient inspector lifecycle overlap")
    func accessibilityPrecedesPerception() {
        let policy = MirrorInteractionPolicy(
            accessibilityInspecting: true,
            perceptionInspecting: true
        )

        #expect(policy.route(.hover) == .accessibilityInspector)
        #expect(policy.route(.select) == .accessibilityInspector)
        #expect(policy.route(.pointerBegan) == .ignored)
        #expect(policy.route(.type) == .ignored)
    }

    private var deviceInputIntents: [MirrorInteractionIntent] {
        [.pointerBegan, .pointerMoved, .pointerEnded, .pointerCancelled, .type]
    }
}
