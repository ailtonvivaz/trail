import Foundation
import Testing
@testable import TrailRuntime

struct ScreenModelsTests {
    @Test("Screen geometry derives visual orientation from the viewport")
    func visualOrientation() throws {
        let portrait = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 393, height: 852),
            pixelSize: ScreenPixelSize(width: 1179, height: 2556),
            scale: 3,
            devicePhysicalOrientation: .landscapeLeft
        )
        let landscape = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 10, y: 20, width: 852, height: 393),
            scale: 3
        )
        let square = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 100),
            scale: 1
        )

        #expect(portrait.orientation == .portrait)
        #expect(portrait.devicePhysicalOrientation == .landscapeLeft)
        #expect(landscape.orientation == .landscape)
        #expect(square.orientation == .unknown)
    }

    @Test("Element rectangles may be empty but viewports may not")
    func rectangleInvariants() throws {
        let emptyElement = try ScreenRect(x: -4, y: 20, width: 0, height: 0)
        #expect(emptyElement.isEmpty)

        #expect(throws: TrailError.self) {
            try ScreenRect(x: .nan, y: 0, width: 10, height: 10)
        }
        #expect(throws: TrailError.self) {
            try ScreenGeometry(viewportInScreenPoints: emptyElement, scale: 1)
        }
    }

    @Test("PNG validation binds IHDR dimensions to declared geometry")
    func pngValidation() throws {
        let png = Self.pngHeader(width: 1179, height: 2556)
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 393, height: 852),
            pixelSize: ScreenPixelSize(width: 1179, height: 2556),
            scale: 3
        )
        let screenshot = try PlatformScreenshot(
            png: png,
            geometry: geometry,
            sha256: String(repeating: "a", count: 64)
        )
        #expect(screenshot.png == png)

        let wrongGeometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 390, height: 852),
            pixelSize: ScreenPixelSize(width: 1170, height: 2556),
            scale: 3
        )
        #expect(throws: TrailError.self) {
            try PlatformScreenshot(
                png: png,
                geometry: wrongGeometry,
                sha256: String(repeating: "a", count: 64)
            )
        }
    }

    @Test("Malformed and oversized PNG metadata fails closed")
    func pngFailures() throws {
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 1, height: 1),
            pixelSize: ScreenPixelSize(width: 1, height: 1),
            scale: 1
        )
        #expect(throws: TrailError.self) {
            try PlatformScreenshot(
                png: Data("not-png".utf8),
                geometry: geometry,
                sha256: String(repeating: "a", count: 64)
            )
        }
        #expect(throws: TrailError.self) {
            try PlatformScreenshot(
                png: Self.pngHeader(width: 1, height: 1),
                geometry: geometry,
                sha256: "ABC"
            )
        }
    }

    @Test("Decoded geometry revalidates all derived invariants")
    func decodedGeometryValidation() throws {
        let valid = Data(
            #"{"viewportInScreenPoints":{"x":0,"y":0,"width":393,"height":852},"pixelSize":{"width":1179,"height":2556},"scale":3,"orientation":"portrait"}"#.utf8
        )
        let geometry = try JSONDecoder().decode(ScreenGeometry.self, from: valid)
        #expect(geometry.orientation == .portrait)

        let wrongOrientation = Data(
            #"{"viewportInScreenPoints":{"x":0,"y":0,"width":393,"height":852},"pixelSize":{"width":1179,"height":2556},"scale":3,"orientation":"landscape"}"#.utf8
        )
        #expect(throws: TrailError.self) {
            try JSONDecoder().decode(ScreenGeometry.self, from: wrongOrientation)
        }

        let incoherentScale = Data(
            #"{"viewportInScreenPoints":{"x":0,"y":0,"width":393,"height":852},"pixelSize":{"width":1179,"height":2556},"scale":2,"orientation":"portrait"}"#.utf8
        )
        #expect(throws: TrailError.self) {
            try JSONDecoder().decode(ScreenGeometry.self, from: incoherentScale)
        }
    }

    private static func pngHeader(width: UInt32, height: UInt32) -> Data {
        var pngBytes: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
        pngBytes += [0, 0, 0, 13]
        pngBytes += Array("IHDR".utf8)
        pngBytes += Self.bytes(of: width)
        pngBytes += Self.bytes(of: height)
        return Data(pngBytes)
    }

    private static func bytes(of value: UInt32) -> [UInt8] {
        [
            UInt8((value >> 24) & 0xff),
            UInt8((value >> 16) & 0xff),
            UInt8((value >> 8) & 0xff),
            UInt8(value & 0xff),
        ]
    }

    @Test("A screen point refuses coordinates that are not finite")
    func screenPointRejectsNonFinite() throws {
        let point = try ScreenPoint(x: 336.5, y: 160.3)
        #expect(point.x == 336.5)
        #expect(point.y == 160.3)
        #expect(throws: TrailError.self) { try ScreenPoint(x: .nan, y: 0) }
        #expect(throws: TrailError.self) { try ScreenPoint(x: 0, y: .infinity) }
    }
}
