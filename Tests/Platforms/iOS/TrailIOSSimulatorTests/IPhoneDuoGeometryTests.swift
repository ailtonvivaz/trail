import Foundation
import IOSurface
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

@Suite("iPhone Duo geometry and input")
struct IPhoneDuoGeometryTests {
    @Test("The device type's integrated panels decide whether the host resolves a lit panel")
    func panelAuthorityFromDeviceType() throws {
        func capabilities(_ types: [String]) -> [String: Any] {
            ["capabilities": ["displays": types.map { ["displayType": $0] }]]
        }
        // Measured capabilities.plist display lists (iPhone 17 Pro, iPhone Duo).
        let single = try IOSSimulatorHostScreenGeometry.integratedPanelCount(
            capabilities: capabilities(["integrated", "tvOut", "carPlay", "scene"])
        )
        let duo = try IOSSimulatorHostScreenGeometry.integratedPanelCount(
            capabilities: capabilities(["integrated", "integrated", "tvOut", "carPlay", "scene"])
        )
        #expect(single == 1)
        #expect(duo == 2)
        #expect(throws: TrailError.self) {
            try IOSSimulatorHostScreenGeometry.integratedPanelCount(capabilities: ["iconState": [:]])
        }
        #expect(throws: TrailError.self) {
            try IOSSimulatorHostScreenGeometry.integratedPanelCount(
                capabilities: capabilities(["tvOut"])
            )
        }
    }

    /// Xcode 26's device type profiles have no `displays` key at all — it arrived with Xcode 27
    /// and the multi-panel devices it describes (measured: absent at profile version
    /// 381, present at 405, same iPhone 17 Pro). A profile that predates foldables declares one
    /// panel by having none to list, and reading it must not fail: before this, every iOS
    /// capability that needs geometry died on a Mac whose only Xcode is 26.
    @Test("A device type profile without a display list has one integrated panel")
    func panelCountWithoutADisplayList() throws {
        #expect(
            try IOSSimulatorHostScreenGeometry.integratedPanelCount(
                capabilities: ["capabilities": ["pearl-id": true, "idiom": "phone"]]
            ) == 1
        )
    }

    @Test("The device type's sensor decides Face ID or Touch ID")
    func biometricHardwareFromDeviceType() throws {
        func capabilities(pearl: Bool, touch: Bool) -> [String: Any] {
            ["capabilities": ["pearl-id": pearl, "touch-id": touch]]
        }
        // Measured capabilities.plist: iPhone 17 Pro, iPhone Duo, an iPad without a sensor.
        #expect(try IOSSimulatorHostScreenGeometry.biometricHardware(
            capabilities: capabilities(pearl: true, touch: false)
        ) == .faceID)
        #expect(try IOSSimulatorHostScreenGeometry.biometricHardware(
            capabilities: capabilities(pearl: false, touch: true)
        ) == .touchID)
        #expect(try IOSSimulatorHostScreenGeometry.biometricHardware(
            capabilities: capabilities(pearl: false, touch: false)
        ) == .none)
        #expect(throws: TrailError.self) {
            try IOSSimulatorHostScreenGeometry.biometricHardware(capabilities: nil)
        }
    }

    @Test("Touch points are panel-native: the landscape inner panel turns, the cover does not")
    func nativeDigitizerPoints() throws {
        let unfolded = try Self.unfoldedGeometry()
        // Measured live (SpringBoard hit location): upright (u, v) lands at native (v, 1 - u) on
        // the unfolded inner panel, which CoreDevice reports as contentRotation 1.
        let point = IOSSimulatorInputPlan.nativeDigitizerPoint(
            try NormalizedPoint(x: 0.3935, y: 0.904),
            geometry: unfolded
        )
        #expect(abs(point.x - 0.904) < 1e-9)
        #expect(abs(point.y - 0.6065) < 1e-9)

        let cover = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 466, height: 678),
            pixelSize: ScreenPixelSize(width: 1398, height: 2034),
            scale: 3,
            display: ScreenDisplay(
                identifier: 1, panelCount: 2, posture: .folded,
                nativePixelSize: ScreenPixelSize(width: 1398, height: 2034),
                contentRotation: 0
            )
        )
        let coverPoint = IOSSimulatorInputPlan.nativeDigitizerPoint(
            try NormalizedPoint(x: 0.25, y: 0.75),
            geometry: cover
        )
        #expect(coverPoint.x == 0.25)
        #expect(coverPoint.y == 0.75)
    }

    @Test("Only touches on a foldable take the host's lit panel")
    func litPanelRouting() throws {
        let point = try NormalizedPoint(x: 0.5, y: 0.5)
        #expect(IOSSimulatorSessionConnection.needsLitPanel(.tap(point: point)))
        #expect(IOSSimulatorSessionConnection.needsLitPanel(.swipe(
            from: point, to: point, duration: try InputDuration(milliseconds: 100)
        )))
        #expect(!IOSSimulatorSessionConnection.needsLitPanel(.typeFocused(text: "duo")))
        #expect(!IOSSimulatorSessionConnection.needsLitPanel(.pressKey(.return)))
        #expect(!IOSSimulatorSessionConnection.needsLitPanel(.home))
        #expect(!IOSSimulatorSessionConnection.needsLitPanel(.appSwitcher))
    }

    @Test("Stream geometry stays upright for upright and native-shaped frames")
    func streamGeometry() throws {
        let declared = try Self.unfoldedGeometry()
        let uprightFrame = try Self.frame(width: 2853, height: 2007)
        let fromUpright = try IOSSimulatorStreamHub.geometry(for: uprightFrame, declared: declared)
        #expect(fromUpright.pixelSize == (try ScreenPixelSize(width: 2853, height: 2007)))
        #expect(fromUpright.orientation == .landscape)
        #expect(fromUpright.display == declared.display)

        let nativeFrame = try Self.frame(width: 2006, height: 2852)
        let fromNative = try IOSSimulatorStreamHub.geometry(for: nativeFrame, declared: declared)
        #expect(fromNative.pixelSize == (try ScreenPixelSize(width: 2852, height: 2006)))
        #expect(fromNative.orientation == .landscape)
    }

    private static func unfoldedGeometry() throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 2852.0 / 3, height: 2006.0 / 3),
            pixelSize: ScreenPixelSize(width: 2852, height: 2006),
            scale: 3,
            display: ScreenDisplay(
                identifier: 3, panelCount: 2, posture: .unfolded,
                nativePixelSize: ScreenPixelSize(width: 2006, height: 2852),
                contentRotation: 1
            )
        )
    }

    private static func frame(width: Int, height: Int) throws -> IOSSimulatorFramebuffer {
        let properties: [CFString: Any] = [
            kIOSurfaceWidth: width,
            kIOSurfaceHeight: height,
            kIOSurfaceBytesPerElement: 4,
            kIOSurfaceBytesPerRow: width * 4,
            kIOSurfaceAllocSize: width * height * 4,
        ]
        let surface = try #require(IOSurfaceCreate(properties as CFDictionary))
        return IOSSimulatorFramebuffer(
            descriptor: IOSSimulatorFramebufferDescriptor(identifier: "panel"),
            surface: surface,
            width: width,
            height: height,
            seed: 1,
            capturedAtMonotonicNanoseconds: 1
        )
    }
}
