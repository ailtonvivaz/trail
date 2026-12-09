import CoreGraphics
import Foundation
import Testing
@testable import TrailIOSDevice
import TrailRuntime

@Suite("Physical iPad interface grid (Display Zoom) for the VoiceOver receipt")
struct IOSDeviceUIGridTests {
    // swiftlint:disable:next force_try
    private static let lockdown = try! ScreenGeometry(
        viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 1194, height: 834),
        pixelSize: ScreenPixelSize(width: 2388, height: 1668),
        scale: 2,
        devicePhysicalOrientation: .landscapeLeft
    )

    @Test("a Display Zoom tree root gives the interface's grid, kept while the device is held the same way")
    func zoomedGridHoldsUntilTurn() throws {
        let reconciled = IOSDeviceSessionConnection.reconciledTreeGeometry(
            Self.lockdown, rootFrame: CGRect(x: 0, y: 0, width: 1389, height: 970))
        #expect(reconciled.viewportInScreenPoints == (try ScreenRect(x: 0, y: 0, width: 1389, height: 970)))

        let grid = IOSDeviceUIGrid(
            lockdownViewport: Self.lockdown.viewportInScreenPoints,
            held: Self.lockdown.devicePhysicalOrientation,
            viewport: reconciled.viewportInScreenPoints)
        #expect(grid.viewport(for: Self.lockdown) == reconciled.viewportInScreenPoints)

        let turned = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 834, height: 1194),
            pixelSize: ScreenPixelSize(width: 1668, height: 2388),
            scale: 2,
            devicePhysicalOrientation: .portrait
        )
        #expect(grid.viewport(for: turned) == nil)
    }

    @Test("a root the size of lockdown's viewport keeps lockdown's geometry")
    func unzoomedRootKeepsLockdown() {
        let reconciled = IOSDeviceSessionConnection.reconciledTreeGeometry(
            Self.lockdown, rootFrame: CGRect(x: 0, y: 0, width: 1194, height: 834))
        #expect(reconciled == Self.lockdown)
    }
}
