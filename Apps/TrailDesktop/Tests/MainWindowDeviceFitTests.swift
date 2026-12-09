import Foundation
import Testing
@testable import TrailDesktop

@MainActor
@Suite("Main window device fit")
struct MainWindowDeviceFitTests {
    private func shape(aspect: CGFloat) -> DrawnDeviceShape {
        DrawnDeviceShape(deviceID: "d", aspect: aspect, buttonRoom: 4)
    }

    @Test("A landscape device asks for the width its portrait long side gets, not height times aspect")
    func landscapeKeepsPortraitScale() {
        let height: CGFloat = 900
        let portrait = MainWindowDeviceFit.idealDetailWidth(forHeight: height, shape: shape(aspect: 0.46))
        let landscape = MainWindowDeviceFit.idealDetailWidth(forHeight: height, shape: shape(aspect: 2.17))
        let margins = DeviceCanvasView.margin * 2
        let deviceHeight = height - margins - MainWindowDeviceFit.canvasVerticalChrome
        #expect(abs(landscape - (deviceHeight + margins + 8)) < 0.5)
        #expect(landscape > portrait)
        // The old rule asked for height × 2.17: far wider than the long side.
        #expect(landscape < deviceHeight * 2.17)
    }

    @Test("A squarer shape keeps its own aspect; the long side never exceeds the height")
    func squareShape() {
        let height: CGFloat = 900
        let ideal = MainWindowDeviceFit.idealDetailWidth(forHeight: height, shape: shape(aspect: 0.9))
        let margins = DeviceCanvasView.margin * 2
        let deviceHeight = height - margins - MainWindowDeviceFit.canvasVerticalChrome
        #expect(abs(ideal - (deviceHeight * 0.9 + margins + 8)) < 0.5)
    }
}
