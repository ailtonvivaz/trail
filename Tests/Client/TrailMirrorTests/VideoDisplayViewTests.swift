#if os(macOS)
import AVFoundation
import CoreImage
import Testing
import TrailClient
@testable import TrailMirror

@MainActor
@Suite("Visual accessibility layer renderer")
struct VisualAccessibilityLayerRendererTests {
    @Test("Renderer builds the minimum Core Image chain for each effect")
    func filterChains() throws {
        #expect(VisualAccessibilityLayerFilterRenderer.filters(for: .none).isEmpty)

        let blur = VisualAccessibilityLayerFilterRenderer.filters(
            for: .gaussianBlur(standardDeviation: 2.5)
        )
        #expect(blur.map(\.name) == ["CIGaussianBlur"])
        let radius = try #require(blur.first?.value(forKey: kCIInputRadiusKey) as? Double)
        #expect(radius == 2.5)

        let color = VisualAccessibilityLayerFilterRenderer.filters(
            for: .colorMatrix(.grayscale)
        )
        #expect(color.map(\.name) == [
            "CISRGBToneCurveToLinear",
            "CIColorMatrix",
            "CILinearToSRGBToneCurve",
        ])
    }

    @Test("Only the video content layer receives the effect")
    func contentLayerOnly() {
        let host = SampleBufferHostView()
        let displayLayer = AVSampleBufferDisplayLayer()
        host.adopt(displayLayer)
        host.updateVisualAccessibilityEffect(.colorMatrix(.grayscale))

        #expect(displayLayer.filters?.isEmpty == false)
        #expect(host.layer?.filters?.isEmpty != false)
    }

    @Test("A layer taken by another view carries that view's effect")
    func effectFollowsTheHost() {
        let tinted = SampleBufferHostView()
        tinted.updateVisualAccessibilityEffect(.colorMatrix(.grayscale))
        let plain = SampleBufferHostView()
        let displayLayer = AVSampleBufferDisplayLayer()

        tinted.adopt(displayLayer)
        #expect(displayLayer.filters?.isEmpty == false)
        plain.adopt(displayLayer)
        #expect(displayLayer.filters?.isEmpty != false)
        #expect(!tinted.hostsLayer)
        #expect(plain.hostsLayer)
    }
}
#endif
