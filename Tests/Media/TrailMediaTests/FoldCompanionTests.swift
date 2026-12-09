import Testing
@testable import TrailMedia

@Suite("Fold companion panel")
struct FoldCompanionTests {
    @Test("An idle companion goes dark once it stopped drawing")
    func idleCompanionBlanks() {
        #expect(FoldPresentation.blanksIdleCompanion(
            .cover, shown: .inner, litByFold: .inner, idleSeconds: 2, idleLimit: 1.5
        ))
    }

    @Test("A companion still drawing keeps its picture")
    func drawingCompanionStays() {
        #expect(!FoldPresentation.blanksIdleCompanion(
            .cover, shown: .inner, litByFold: .inner, idleSeconds: 1, idleLimit: 1.5
        ))
    }

    @Test("The panel the fold lit keeps its picture until the stream switches to it")
    func panelLitByFoldStays() {
        // Opening: the fold already says inner, the stream still shows the cover, and the inner
        // panel's companion picture went quiet. Blanking it left the mirror black (0e).
        #expect(!FoldPresentation.blanksIdleCompanion(
            .inner, shown: .cover, litByFold: .inner, idleSeconds: 3, idleLimit: 1.5
        ))
    }

    @Test("The panel the stream shows is never blanked as a companion")
    func shownPanelStays() {
        #expect(!FoldPresentation.blanksIdleCompanion(
            .inner, shown: .inner, litByFold: .cover, idleSeconds: 3, idleLimit: 1.5
        ))
    }

    @Test("A companion implied by the open or closed hinge stays until the stream switches")
    func panelImpliedByHingeStays() {
        // CLI fold: fold?.panel still names the old panel while the hinge already moved.
        #expect(!FoldPresentation.blanksIdleCompanion(
            .inner, shown: .cover, litByFold: .cover, hingeAngle: 130, idleSeconds: 3, idleLimit: 1.5
        ))
        #expect(!FoldPresentation.blanksIdleCompanion(
            .cover, shown: .inner, litByFold: .inner, hingeAngle: 0, idleSeconds: 3, idleLimit: 1.5
        ))
        // Outgoing panel after the stream switched still blanks; mid-angle tent inner still blanks.
        #expect(FoldPresentation.blanksIdleCompanion(
            .cover, shown: .inner, litByFold: .inner, hingeAngle: 130, idleSeconds: 2, idleLimit: 1.5
        ))
        #expect(FoldPresentation.blanksIdleCompanion(
            .inner, shown: .cover, litByFold: .cover, hingeAngle: 50, idleSeconds: 2, idleLimit: 1.5
        ))
        // Held sideways the guest keeps the cover lit with the hinge open: past the hint's limit
        // the idle inner picture goes dark.
        #expect(FoldPresentation.blanksIdleCompanion(
            .inner, shown: .cover, litByFold: .cover, hingeAngle: 110, idleSeconds: 5, idleLimit: 1.5
        ))
    }
}
