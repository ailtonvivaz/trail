import CoreImage
import Testing
@testable import TrailDesktop
import TrailClient

@MainActor
@Suite("Visual accessibility filter state")
struct VisualAccessibilityFilterStateTests {
    @Test("Mode changes expose the right level while preserving independent values")
    func levelControls() {
        let state = VisualAccessibilityFilterState()
        #expect(state.levelControl == nil)
        #expect(state.effect == .none)

        state.setMode(.blurred)
        #expect(state.levelControl == .intensity(.five))
        state.setBlurIntensity(.ten)
        #expect(state.effect == .gaussianBlur(standardDeviation: 5))

        state.setMode(.deutan)
        #expect(state.levelControl == .severity(.ten))
        state.setColorSeverity(.five)
        #expect(state.levelControl == .severity(.five))

        state.setMode(.blurred)
        #expect(state.levelControl == .intensity(.ten))
        state.reset()
        #expect(state.mode == .normal)
        #expect(state.colorSeverity == .ten)
        #expect(state.blurIntensity == .five)
    }
}
