import CoreGraphics
import Foundation
import Testing
@testable import TrailMirror
@testable import TrailDesktop

@Suite("Device mirror frame layout")
struct DeviceMirrorLayoutTests {
    @Test("Real frame and display geometry scale through one canonical transform")
    func realFrameGeometry() throws {
        let frame = fixtureFrame()
        let layout = try #require(DeviceMirrorLayout(
            frame: frame,
            availableSize: CGSize(width: 900, height: 620)
        ))

        #expect(layout.frameRect.height == 620)
        #expect(layout.frameRect.width < 900)
        #expect(abs(layout.displayRect.minX - (layout.frameRect.minX + 34 * layout.scale)) < 0.000_001)
        #expect(abs(layout.displayRect.minY - 34 * layout.scale) < 0.000_001)
        #expect(abs(layout.displayRect.width / layout.displayRect.height - 804.0 / 1_748.0) < 0.000_001)
    }

    @Test("The margin stays free on each axis, portrait or landscape alike")
    func marginStaysFree() throws {
        let available = CGSize(width: 900, height: 620)
        let margin = CGSize(width: 18, height: 30)
        for landscape in [false, true] {
            let layout = try #require(DeviceMirrorLayout(
                frame: fixtureFrame(landscape: landscape),
                availableSize: available,
                margin: margin
            ))

            #expect(layout.frameRect.minX >= margin.width - 0.000_001)
            #expect(layout.frameRect.minY >= margin.height - 0.000_001)
            #expect(layout.frameRect.maxX <= available.width - margin.width + 0.000_001)
            #expect(layout.frameRect.maxY <= available.height - margin.height + 0.000_001)
            #expect(abs(layout.frameRect.midX - available.width / 2) < 0.000_001)
        }
    }

    @Test("Only an axis with buttons keeps a margin")
    func marginFollowsButtons() {
        let edge = HardwareButtonControlMetrics.edgeMargin
        let room = CGSize(width: 900, height: 620)

        #expect(HardwareButtonControlMetrics.margin(for: [.left, .right], in: room) == CGSize(width: edge, height: 0))
        #expect(HardwareButtonControlMetrics.margin(for: [.bottom, .right], in: room) == CGSize(width: edge, height: edge))
        #expect(HardwareButtonControlMetrics.margin(for: [], in: room) == .zero)
        // A small canvas keeps the device: at most 6% of the axis.
        #expect(HardwareButtonControlMetrics.margin(for: [.left], in: CGSize(width: 100, height: 100)).width == 6)
    }

    @Test("Every artwork layer uses the same frame coordinate space")
    func layerMapping() throws {
        let frame = fixtureFrame()
        let layout = try #require(DeviceMirrorLayout(
            frame: frame,
            availableSize: CGSize(width: 436, height: 908)
        ))
        let layer = try #require(frame.layers.first)

        #expect(layout.scale == 0.5)
        #expect(layout.rect(for: layer) == layout.frameRect)
        #expect(layout.displayRect == CGRect(x: 17, y: 17, width: 402, height: 874))
        #expect(layout.displayLocalRect(forFrameRect: frame.displayRect) == CGRect(
            x: 0,
            y: 0,
            width: 402,
            height: 874
        ))
        #expect(layout.displayLocalRect(forFrameRect: layer.destinationRect) == CGRect(
            x: -17,
            y: -17,
            width: 436,
            height: 908
        ))
    }

    @Test("Landscape frame remains centered and input fills the physical display")
    func landscapeAspectFitAndInputAlignment() throws {
        let frame = fixtureFrame(landscape: true)
        let availableSize = CGSize(width: 1_000, height: 600)
        let layout = try #require(DeviceMirrorLayout(frame: frame, availableSize: availableSize))

        #expect(abs(layout.frameRect.midX - availableSize.width / 2) < 0.000_001)
        #expect(abs(layout.frameRect.midY - availableSize.height / 2) < 0.000_001)
        #expect(abs(layout.frameRect.width / layout.frameRect.height - 1_816.0 / 872.0) < 0.000_001)

        let transform = try #require(ScreenCoordinateTransform(
            sourceSize: frame.screenGeometry.pixelSize,
            viewportSize: layout.displayRect.size
        ))
        #expect(abs(transform.fittedRect.minX) < 0.000_001)
        #expect(abs(transform.fittedRect.minY) < 0.000_001)
        #expect(abs(transform.fittedRect.width - layout.displayRect.width) < 0.000_001)
        #expect(abs(transform.fittedRect.height - layout.displayRect.height) < 0.000_001)
        #expect(transform.normalizedDevicePoint(
            fromViewPoint: CGPoint(x: transform.fittedRect.midX, y: transform.fittedRect.midY)
        ) == CGPoint(x: 0.5, y: 0.5))
    }

    @Test("Invalid provider display geometry never creates a synthetic frame")
    func invalidDisplayGeometryFallsBack() {
        let frame = fixtureFrame(displayRect: CGRect(x: 34, y: 34, width: 900, height: 1_748))

        #expect(DeviceMirrorLayout(
            frame: frame,
            availableSize: CGSize(width: 900, height: 620)
        ) == nil)
    }

    private func fixtureFrame(
        landscape: Bool = false,
        displayRect explicitDisplayRect: CGRect? = nil
    ) -> MirrorDeviceFrame {
        let fullFrame = landscape
            ? CGRect(x: 0, y: 0, width: 1_816, height: 872)
            : CGRect(x: 0, y: 0, width: 872, height: 1_816)
        let displayRect = explicitDisplayRect ?? (landscape
            ? CGRect(x: 34, y: 34, width: 1_748, height: 804)
            : CGRect(x: 34, y: 34, width: 804, height: 1_748))
        return MirrorDeviceFrame(
            revision: "fixture",
            screenGeometry: MirrorScreenGeometry(
                viewportX: 0,
                viewportY: 0,
                viewportWidth: landscape ? 874 : 402,
                viewportHeight: landscape ? 402 : 874,
                pixelWidth: landscape ? 1_748 : 804,
                pixelHeight: landscape ? 804 : 1_748,
                scale: 2,
                orientation: landscape ? "landscape" : "portrait",
                physicalOrientation: landscape ? "landscapeLeft" : "portrait"
            ),
            frameSize: fullFrame.size,
            displayRect: displayRect,
            cornerRadii: MirrorDeviceFrameCornerRadii(
                topLeft: 92,
                topRight: 92,
                bottomRight: 92,
                bottomLeft: 92
            ),
            layers: [MirrorDeviceFrameLayer(
                role: .shellOverlay,
                maskPolarity: nil,
                pixelSize: fullFrame.size,
                sourceRect: fullFrame,
                destinationRect: fullFrame,
                contentType: "image/png",
                data: Data([1]),
                sha256: "fixture"
            )]
        )
    }
}
