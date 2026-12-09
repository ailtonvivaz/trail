import Testing
import TrailMirror
@testable import TrailDesktop

@Suite("Device frame fit")
struct DeviceFrameFitTests {
    @Test("Host and Runner geometry of the same screen fit the same frame")
    func physicalOrientationDoesNotMatter() {
        let host = geometry(orientation: "portrait", physical: nil)
        let runner = geometry(orientation: "portrait", physical: "unknown")

        #expect(runner.fitsSameDeviceFrame(as: host))
        #expect(host.fitsSameDeviceFrame(as: runner))
    }

    @Test("A rotated or resized screen does not fit the frame")
    func shapeChangesDoNotFit() {
        let portrait = geometry(orientation: "portrait", physical: nil)

        #expect(!geometry(orientation: "landscapeLeft", physical: nil)
            .fitsSameDeviceFrame(as: portrait))
        #expect(!geometry(orientation: "portrait", physical: nil, pixelWidth: 1179)
            .fitsSameDeviceFrame(as: portrait))
    }

    private func geometry(
        orientation: String,
        physical: String?,
        pixelWidth: Int = 1206
    ) -> MirrorScreenGeometry {
        MirrorScreenGeometry(
            viewportX: 0,
            viewportY: 0,
            viewportWidth: 402,
            viewportHeight: 874,
            pixelWidth: pixelWidth,
            pixelHeight: 2622,
            scale: 3,
            orientation: orientation,
            physicalOrientation: physical
        )
    }
}
