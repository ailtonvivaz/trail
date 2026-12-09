import CoreGraphics
import CoreVideo
import CryptoKit
import Foundation
import ImageIO
import IOSurface
import Synchronization
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

@Suite("iOS Simulator presented screenshot provider")
struct IOSSimulatorScreenshotProviderTests {
    @Test("Copies padded BGRA IOSurface rows into a lossless full-resolution PNG")
    func losslessPNG() throws {
        let frame = try Self.frame(
            width: 2,
            height: 1,
            bytesPerRow: 16,
            pixels: [
                (blue: 0, green: 0, red: 255, alpha: 255),
                (blue: 0, green: 0, red: 0, alpha: 255),
            ]
        )
        let geometry = try Self.geometry(width: 2, height: 1, scale: 1)

        let screenshot = try IOSSimulatorScreenshotPNGEncoder().encode(
            frame: frame,
            geometrySeed: geometry
        )
        let decoded = try Self.decodedRGBA(screenshot.png)
        let expectedPixelSize = try ScreenPixelSize(width: 2, height: 1)

        #expect(screenshot.geometry == geometry)
        #expect(screenshot.geometry.pixelSize == expectedPixelSize)
        #expect(decoded.width == 2)
        #expect(decoded.height == 1)
        #expect(Array(decoded.bytes[0 ..< 4]) == [255, 0, 0, 255])
        #expect(Array(decoded.bytes[4 ..< 8]) == [0, 0, 0, 255])
        #expect(screenshot.sha256 == SHA256.hash(data: screenshot.png)
            .map { String(format: "%02x", $0) }
            .joined())

        // A second lock proves the encoder balanced its read-only lock/unlock pair.
        var seed: UInt32 = 0
        #expect(IOSurfaceLock(frame.surface, .readOnly, &seed) == kIOReturnSuccess)
        #expect(IOSurfaceUnlock(frame.surface, .readOnly, &seed) == kIOReturnSuccess)
    }

    @Test("Surface dimensions drive visual orientation without inventing physical orientation")
    func geometryFollowsSurfaceOrientation() throws {
        let frame = try Self.frame(
            width: 3,
            height: 2,
            pixels: Array(
                repeating: (blue: 0, green: 255, red: 0, alpha: 255),
                count: 6
            )
        )
        let portraitSeed = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 2, height: 3),
            pixelSize: ScreenPixelSize(width: 2, height: 3),
            scale: 1,
            devicePhysicalOrientation: .portrait
        )

        let screenshot = try IOSSimulatorScreenshotPNGEncoder().encode(
            frame: frame,
            geometrySeed: portraitSeed
        )
        let expectedPixelSize = try ScreenPixelSize(width: 3, height: 2)
        let expectedViewport = try ScreenRect(x: 0, y: 0, width: 3, height: 2)

        #expect(screenshot.geometry.pixelSize == expectedPixelSize)
        #expect(screenshot.geometry.viewportInScreenPoints == expectedViewport)
        #expect(screenshot.geometry.orientation == .landscape)
        #expect(screenshot.geometry.devicePhysicalOrientation == nil)
    }

    @Test("Retains one native source until deterministic Session teardown")
    func sourceOwnershipAndReuse() async throws {
        let frame = try Self.frame(
            width: 2,
            height: 2,
            pixels: Array(
                repeating: (blue: 255, green: 0, red: 0, alpha: 255),
                count: 4
            )
        )
        let source = FakeScreenshotFramebufferSource(frame: frame)
        let provider = IOSSimulatorScreenshotProvider(
            workQueue: DispatchQueue(label: "screenshot-provider-test"),
            source: source
        )
        let geometry = try Self.geometry(width: 2, height: 2, scale: 1)

        try await provider.prepare()
        let first = try await provider.capture(geometrySeed: geometry)
        let second = try await provider.capture(geometrySeed: geometry)

        #expect(source.startCount == 1)
        #expect(source.stopCount == 0)
        #expect(first.geometry == second.geometry)
        #expect(first.sha256 == second.sha256)

        await provider.shutdown()
        #expect(source.stopCount == 1)

        await #expect(throws: TrailError.self) {
            _ = try await provider.capture(geometrySeed: geometry)
        }
    }

    @Test("Cancellation finishes the caller while a private-framework setup is still blocked")
    func setupCancellation() async throws {
        let frame = try Self.frame(
            width: 1,
            height: 1,
            pixels: [(blue: 0, green: 0, red: 0, alpha: 255)]
        )
        let source = BlockingScreenshotFramebufferSource(frame: frame)
        let provider = IOSSimulatorScreenshotProvider(
            workQueue: DispatchQueue(label: "screenshot-provider-cancellation-test"),
            source: source
        )
        let task = Task { try await provider.prepare() }

        var entered = source.enteredStart.makeAsyncIterator()
        await entered.next()
        #expect(source.didEnterStart)
        task.cancel()
        let result = await task.result
        switch result {
        case .success:
            Issue.record("Cancelled screenshot setup unexpectedly succeeded.")
        case let .failure(error as TrailError):
            #expect(error.code == .cancelled)
        case let .failure(error):
            Issue.record("Unexpected cancellation error: \(error)")
        }

        source.releaseStart()
        await provider.shutdown()
        #expect(source.stopCount == 1)
    }

    private static func geometry(
        width: Double,
        height: Double,
        scale: Double
    ) throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: width, height: height),
            pixelSize: ScreenPixelSize(
                width: Int((width * scale).rounded()),
                height: Int((height * scale).rounded())
            ),
            scale: scale,
            devicePhysicalOrientation: width > height ? .landscapeLeft : .portrait
        )
    }

    private static func frame(
        width: Int,
        height: Int,
        bytesPerRow explicitBytesPerRow: Int? = nil,
        pixels: [(blue: UInt8, green: UInt8, red: UInt8, alpha: UInt8)]
    ) throws -> IOSSimulatorFramebuffer {
        #expect(pixels.count == width * height)
        let bytesPerRow = explicitBytesPerRow ?? width * 4
        let properties: [CFString: Any] = [
            kIOSurfaceWidth: width,
            kIOSurfaceHeight: height,
            kIOSurfaceBytesPerElement: 4,
            kIOSurfaceBytesPerRow: bytesPerRow,
            kIOSurfaceAllocSize: bytesPerRow * height,
            kIOSurfacePixelFormat: kCVPixelFormatType_32BGRA,
        ]
        let surface = try #require(IOSurfaceCreate(properties as CFDictionary))
        var seed: UInt32 = 0
        #expect(IOSurfaceLock(surface, [], &seed) == kIOReturnSuccess)
        let base = IOSurfaceGetBaseAddress(surface).assumingMemoryBound(to: UInt8.self)
        let actualBytesPerRow = IOSurfaceGetBytesPerRow(surface)
        for row in 0 ..< height {
            for column in 0 ..< width {
                let pixel = pixels[row * width + column]
                let offset = row * actualBytesPerRow + column * 4
                base[offset] = pixel.blue
                base[offset + 1] = pixel.green
                base[offset + 2] = pixel.red
                base[offset + 3] = pixel.alpha
            }
        }
        #expect(IOSurfaceUnlock(surface, [], &seed) == kIOReturnSuccess)
        return IOSSimulatorFramebuffer(
            descriptor: IOSSimulatorFramebufferDescriptor(identifier: "screenshot-test"),
            surface: surface,
            width: width,
            height: height,
            seed: IOSurfaceGetSeed(surface),
            capturedAtMonotonicNanoseconds: 123_456_789
        )
    }

    private static func decodedRGBA(
        _ png: Data
    ) throws -> (width: Int, height: Int, bytes: [UInt8]) {
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try #require(CGContext(
            data: &bytes,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: image.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                | CGBitmapInfo.byteOrder32Big.rawValue
        ))
        context.draw(
            image,
            in: CGRect(x: 0, y: 0, width: image.width, height: image.height)
        )
        return (image.width, image.height, bytes)
    }
}

private final class FakeScreenshotFramebufferSource: IOSSimulatorFramebufferSourcing, Sendable {
    private struct State {
        var running = false
        var startCount = 0
        var stopCount = 0
    }

    private let frame: IOSSimulatorFramebuffer
    private let state = Mutex(State())

    init(frame: IOSSimulatorFramebuffer) {
        self.frame = frame
    }

    var startCount: Int { state.withLock(\.startCount) }
    var stopCount: Int { state.withLock(\.stopCount) }

    func start(
        onFrame: @escaping @Sendable (IOSSimulatorFramebuffer) -> Void,
        onTerminal _: @escaping @Sendable (TrailError) -> Void
    ) throws {
        state.withLock { state in
            state.running = true
            state.startCount += 1
        }
        onFrame(frame)
    }

    func requestCurrentFrame() {}

    func stop() {
        state.withLock { state in
            guard state.running else { return }
            state.running = false
            state.stopCount += 1
        }
    }
}

private final class BlockingScreenshotFramebufferSource: IOSSimulatorFramebufferSourcing, Sendable {
    private struct State {
        var running = false
        var didEnterStart = false
        var stopCount = 0
    }

    private let frame: IOSSimulatorFramebuffer
    private let gate = DispatchSemaphore(value: 0)
    private let state = Mutex(State())
    private let entry = AsyncStream<Void>.makeStream()

    init(frame: IOSSimulatorFramebuffer) {
        self.frame = frame
    }

    /// Yields once when `start` is entered (the setup is then blocked on the gate).
    var enteredStart: AsyncStream<Void> { entry.stream }
    var didEnterStart: Bool { state.withLock(\.didEnterStart) }
    var stopCount: Int { state.withLock(\.stopCount) }

    func start(
        onFrame: @escaping @Sendable (IOSSimulatorFramebuffer) -> Void,
        onTerminal _: @escaping @Sendable (TrailError) -> Void
    ) throws {
        state.withLock { state in
            state.running = true
            state.didEnterStart = true
        }
        entry.continuation.yield()
        gate.wait()
        onFrame(frame)
    }

    func requestCurrentFrame() {}

    func stop() {
        state.withLock { state in
            guard state.running else { return }
            state.running = false
            state.stopCount += 1
        }
    }

    func releaseStart() {
        gate.signal()
    }
}

@Suite("iOS Simulator lit-panel screenshot orientation")
struct IOSSimulatorScreenshotOrientationTests {
    @Test("A quarter turn moves the top-left pixel to the top-right")
    func clockwiseQuarterTurn() throws {
        // 2×1: red then blue. One clockwise turn → 1×2: red on top, blue below.
        let image = try #require(Self.image(width: 2, height: 1, pixels: [
            0, 0, 255, 255, // BGRA red
            255, 0, 0, 255, // BGRA blue
        ]))
        let turned = try #require(IOSSimulatorScreenshotPNGEncoder.rotated(image, clockwiseQuarterTurns: 1))
        #expect(turned.width == 1)
        #expect(turned.height == 2)
        let pixels = try Self.pixels(turned)
        #expect(pixels[0 ..< 4] == [0, 0, 255, 255])
        #expect(pixels[4 ..< 8] == [255, 0, 0, 255])
        #expect(IOSSimulatorScreenshotPNGEncoder.rotated(image, clockwiseQuarterTurns: 0) === image)
    }

    @Test("Only a native-shaped frame of a quarter-turned panel is turned upright")
    func turnsOnlyNativeFrames() throws {
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 2853.0 / 3, height: 2007.0 / 3),
            pixelSize: ScreenPixelSize(width: 2853, height: 2007),
            scale: 3,
            display: ScreenDisplay(
                identifier: 3, panelCount: 2, posture: .unfolded,
                nativePixelSize: ScreenPixelSize(width: 2007, height: 2853),
                contentRotation: 1
            )
        )
        #expect(IOSSimulatorScreenshotPNGEncoder.uprightQuarterTurns(
            for: try Self.frame(width: 2853, height: 2007), seed: geometry
        ) == 0)
        #expect(IOSSimulatorScreenshotPNGEncoder.uprightQuarterTurns(
            for: try Self.frame(width: 2007, height: 2853), seed: geometry
        ) == 1)
    }

    private static func image(width: Int, height: Int, pixels: [UInt8]) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.union(
                CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)
            ),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }

    private static func pixels(_ image: CGImage) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try #require(CGContext(
            data: &buffer, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return buffer
    }

    private static func frame(width: Int, height: Int) throws -> IOSSimulatorFramebuffer {
        let properties: [CFString: Any] = [
            kIOSurfaceWidth: width,
            kIOSurfaceHeight: height,
            kIOSurfaceBytesPerElement: 4,
            kIOSurfaceBytesPerRow: width * 4,
            kIOSurfaceAllocSize: width * height * 4,
        ]
        return IOSSimulatorFramebuffer(
            descriptor: IOSSimulatorFramebufferDescriptor(identifier: "panel"),
            surface: try #require(IOSurfaceCreate(properties as CFDictionary)),
            width: width,
            height: height,
            seed: 1,
            capturedAtMonotonicNanoseconds: 1
        )
    }
}
