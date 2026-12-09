import CoreGraphics
import Foundation
import ImageIO
import TrailLogging
import TrailRuntime
import UniformTypeIdentifiers

/// Resolves one physical iOS Simulator shell from the DeviceKit installation that belongs to
/// the active Xcode. The resulting PNG is a transient, local rendering of Apple's on-disk
/// artwork; Trail never ships or persists the artwork as a product asset.
///
/// This is deliberately separate from `IOSSimulatorStreamHub`: frame discovery and PDF
/// rasterization can block on the filesystem and must never consume the media queue that owns
/// video capture and H.264 encoding.
package protocol IOSDeviceFrameResolving: Sendable {
    func resolve(screenGeometry: ScreenGeometry) async throws -> PlatformDeviceFrame?
    /// The device's pressable hardware buttons and their HID usages, from its DeviceKit chrome, by
    /// the job each does held as `screenGeometry` says (nil: upright).
    func hardwareButtons(screenGeometry: ScreenGeometry?) async throws -> [HardwareButton: IOSHardwareButtonUsage]
}

enum IOSDeviceFrameLog {
    static let runtime = TrailLogger(.ios, "device-frame")
}

/// Where a device's DeviceKit device type lives on disk: the `.simdevicetype` bundle that carries its
/// `profile.plist` (chrome identifier) and `capabilities.plist` (displays), and the product family
/// ("iPhone", "iPad") when the source knows it. The Simulator asks `simctl`; a physical iPhone matches
/// the bundle's `modelIdentifier` against its ProductType.
package struct IOSDeviceTypeBundle: Sendable, Hashable {
    package let bundleURL: URL
    package let productFamily: String?

    package init(bundleURL: URL, productFamily: String?) {
        self.bundleURL = bundleURL
        self.productFamily = productFamily
    }
}

/// Answers the device type bundle of one device; nil when there is none (yet). The resolver calls it
/// again after a nil answer, so a device whose type appears later gets its frame.
package protocol IOSDeviceTypeSource: Sendable {
    func deviceType() async throws -> IOSDeviceTypeBundle?
}

/// Reads one DeviceKit plist as JSON; nil when it cannot be read. The default reads with Foundation;
/// the Simulator keeps its `plutil` command path.
package protocol IOSDeviceKitPlistReading: Sendable {
    func json(ofPlistAt url: URL, label: String) async throws -> Data?
}

package struct FoundationIOSDeviceKitPlistReader: IOSDeviceKitPlistReading {
    package init() {}

    package func json(ofPlistAt url: URL, label: String) async throws -> Data? {
        do {
            let data = try Data(contentsOf: url, options: [.mappedIfSafe])
            let object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
            guard JSONSerialization.isValidJSONObject(object) else {
                IOSDeviceFrameLog.runtime.debug(
                    "iOS DeviceKit \(label, privacy: .private) plist is not representable as JSON"
                )
                return nil
            }
            return try JSONSerialization.data(withJSONObject: object)
        } catch {
            IOSDeviceFrameLog.runtime.debug(
                "iOS DeviceKit \(label, privacy: .private) plist could not be read; error=\(error: error)"
            )
            return nil
        }
    }
}

package let deviceKitChromeRoot = URL(
    fileURLWithPath: "/Library/Developer/DeviceKit/Chrome",
    isDirectory: true
)

private let deviceFrameRenderQueue = DispatchQueue(
    label: "app.vivaz.trail.ios-simulator.device-frame",
    qos: .utility
)

private let deviceFrameRenderScale = 2
/// Chrome points a button's well reaches past the cap's travel, for the rim drawn around it.
private let buttonWellMarginPoints = 4
private let deviceKitChromeIdentifierPrefix = "com.apple.dt.devicekit.chrome."

/// A PNG raster that is safe to transfer between the resolver actor and its dedicated render
/// queue. CoreGraphics objects intentionally do not leave that queue.
package struct IOSDeviceFrameRaster: Sendable, Hashable {
    package let png: Data
    package let pixelSize: ScreenPixelSize

    package init(png: Data, pixelSize: ScreenPixelSize) {
        self.png = png
        self.pixelSize = pixelSize
    }
}

package struct IOSDeviceFrameNineSlicePiece: Sendable, Hashable {
    package let raster: IOSDeviceFrameRaster
    package let destinationRect: ScreenRect

    package init(raster: IOSDeviceFrameRaster, destinationRect: ScreenRect) {
        self.raster = raster
        self.destinationRect = destinationRect
    }
}

package struct IOSDeviceFrameNineSliceComposition: Sendable, Hashable {
    package let frameSize: ScreenPixelSize
    package let pieces: [IOSDeviceFrameNineSlicePiece]

    package init(frameSize: ScreenPixelSize, pieces: [IOSDeviceFrameNineSlicePiece]) {
        self.frameSize = frameSize
        self.pieces = pieces
    }
}

package protocol IOSDeviceFrameRendering: Sendable {
    func renderPDF(at url: URL, scale: Double) throws -> IOSDeviceFrameRaster
    func composeNineSlice(_ composition: IOSDeviceFrameNineSliceComposition) throws
        -> IOSDeviceFrameRaster
    func rotate(
        _ raster: IOSDeviceFrameRaster,
        by rotation: IOSDeviceFrameRotation
    ) throws -> IOSDeviceFrameRaster
    /// The case with buttons around it: `behind` shows only where `caseRaster` is fully
    /// transparent, so the case's translucent edge stays a light outline over the window instead
    /// of darkening the button under it (Device Hub's rule); `over` goes on top.
    func composeHeldBack(
        frameSize: ScreenPixelSize,
        behind: [IOSDeviceFrameNineSlicePiece],
        caseRaster: IOSDeviceFrameRaster,
        over: [IOSDeviceFrameNineSlicePiece]
    ) throws -> IOSDeviceFrameRaster
    /// Opaque where `caseRaster` is fully transparent, clear elsewhere, over `rect` (frame
    /// pixels, widened to whole pixels). Nil when the renderer cannot read pixels.
    func transparentWell(of caseRaster: IOSDeviceFrameRaster, in rect: ScreenRect) throws -> IOSDeviceFrameRaster?
}

package extension IOSDeviceFrameRendering {
    func composeHeldBack(
        frameSize: ScreenPixelSize,
        behind: [IOSDeviceFrameNineSlicePiece],
        caseRaster: IOSDeviceFrameRaster,
        over: [IOSDeviceFrameNineSlicePiece]
    ) throws -> IOSDeviceFrameRaster {
        let body = IOSDeviceFrameNineSlicePiece(
            raster: caseRaster,
            destinationRect: try ScreenRect(
                x: 0, y: 0, width: Double(frameSize.width), height: Double(frameSize.height)
            )
        )
        return try composeNineSlice(
            IOSDeviceFrameNineSliceComposition(frameSize: frameSize, pieces: behind + [body] + over)
        )
    }

    func transparentWell(of _: IOSDeviceFrameRaster, in _: ScreenRect) throws -> IOSDeviceFrameRaster? {
        nil
    }
}

package enum IOSDeviceFrameRotation: String, Sendable, Hashable {
    case none
    case clockwise
    case counterclockwise
    case upsideDown

    package var swapsDimensions: Bool {
        switch self {
        case .clockwise, .counterclockwise:
            true
        case .none, .upsideDown:
            false
        }
    }
}

/// Native CoreGraphics/ImageIO implementation. All methods are invoked on
/// `deviceFrameRenderQueue`, so the non-Sendable CoreGraphics image graph remains confined to
/// the rendering thread.
package struct CoreGraphicsIOSDeviceFrameRenderer: IOSDeviceFrameRendering {
    package init() {}

    package func renderPDF(at url: URL, scale: Double) throws -> IOSDeviceFrameRaster {
        guard scale > 0,
              let document = CGPDFDocument(url as CFURL),
              let page = document.page(at: 1)
        else {
            throw IOSDeviceFrameResolutionError.invalidPDF(url.lastPathComponent)
        }

        let mediaBox = page.getBoxRect(.mediaBox).standardized
        guard mediaBox.width.isFinite, mediaBox.height.isFinite,
              mediaBox.width > 0, mediaBox.height > 0
        else {
            throw IOSDeviceFrameResolutionError.invalidPDF(url.lastPathComponent)
        }

        let size = try pixelSize(
            width: mediaBox.width * scale,
            height: mediaBox.height * scale
        )
        let context = try bitmapContext(size: size)
        context.saveGState()
        // A PDF page and a bitmap context share CoreGraphics' y-up space, so the page lands
        // upright in the PNG (whose first row is the top). Every raster here is upright; only the
        // rects are top-left (`ScreenRect`), and `drawingRect(_:height:)` converts them.
        context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        context.translateBy(x: -mediaBox.minX, y: -mediaBox.minY)
        context.drawPDFPage(page)
        context.restoreGState()
        return try raster(from: context, size: size)
    }

    package func composeNineSlice(
        _ composition: IOSDeviceFrameNineSliceComposition
    ) throws -> IOSDeviceFrameRaster {
        let context = try bitmapContext(size: composition.frameSize)
        try draw(composition.pieces, in: context, height: composition.frameSize.height)
        return try raster(from: context, size: composition.frameSize)
    }

    package func rotate(
        _ raster: IOSDeviceFrameRaster,
        by rotation: IOSDeviceFrameRotation
    ) throws -> IOSDeviceFrameRaster {
        guard rotation != .none else { return raster }
        let source = try decodePNG(raster)
        let outputSize: ScreenPixelSize
        if rotation.swapsDimensions {
            outputSize = try ScreenPixelSize(width: raster.pixelSize.height, height: raster.pixelSize.width)
        } else {
            outputSize = raster.pixelSize
        }
        let context = try bitmapContext(size: outputSize)
        context.saveGState()
        // CoreGraphics' own space, y up. Drawing an image under a flipped CTM mirrors it, so a
        // flip here would turn every rotation into a reflection: the case's padding and a button's
        // well would land on the opposite side from the rects `rotated(_:within:by:)` turns.
        // Clockwise as seen on screen is a negative angle in a y-up space.
        switch rotation {
        case .none:
            break
        case .clockwise:
            context.translateBy(x: 0, y: CGFloat(outputSize.height))
            context.rotate(by: -.pi / 2)
        case .counterclockwise:
            context.translateBy(x: CGFloat(outputSize.width), y: 0)
            context.rotate(by: .pi / 2)
        case .upsideDown:
            context.translateBy(x: CGFloat(outputSize.width), y: CGFloat(outputSize.height))
            context.rotate(by: .pi)
        }

        context.draw(
            source,
            in: CGRect(
                x: 0,
                y: 0,
                width: raster.pixelSize.width,
                height: raster.pixelSize.height
            )
        )
        context.restoreGState()
        return try self.raster(from: context, size: outputSize)
    }

    package func composeHeldBack(
        frameSize: ScreenPixelSize,
        behind: [IOSDeviceFrameNineSlicePiece],
        caseRaster: IOSDeviceFrameRaster,
        over: [IOSDeviceFrameNineSlicePiece]
    ) throws -> IOSDeviceFrameRaster {
        let context = try bitmapContext(size: frameSize)
        let fullFrame = CGRect(x: 0, y: 0, width: frameSize.width, height: frameSize.height)
        try draw(behind, in: context, height: frameSize.height)
        if !behind.isEmpty, let well = try transparentWell(
            of: caseRaster,
            in: ScreenRect(x: 0, y: 0, width: Double(frameSize.width), height: Double(frameSize.height))
        ) {
            context.setBlendMode(.destinationIn)
            context.draw(try decodePNG(well), in: fullFrame)
            context.setBlendMode(.normal)
        }
        context.draw(try decodePNG(caseRaster), in: fullFrame)
        try draw(over, in: context, height: frameSize.height)
        return try raster(from: context, size: frameSize)
    }

    package func transparentWell(of caseRaster: IOSDeviceFrameRaster, in rect: ScreenRect) throws -> IOSDeviceFrameRaster? {
        let caseImage = try decodePNG(caseRaster)
        let caseWidth = caseRaster.pixelSize.width
        let caseHeight = caseRaster.pixelSize.height
        var casePixels = [UInt8](repeating: 0, count: caseWidth * caseHeight * 4)
        try casePixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: caseWidth,
                height: caseHeight,
                bitsPerComponent: 8,
                bytesPerRow: caseWidth * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ) else {
                throw IOSDeviceFrameResolutionError.rasterizationFailed
            }
            context.draw(caseImage, in: CGRect(x: 0, y: 0, width: caseWidth, height: caseHeight))
        }
        let originX = Int(rect.x.rounded(.down))
        let originY = Int(rect.y.rounded(.down))
        let size = try pixelSize(
            width: (rect.x + rect.width).rounded(.up) - Double(originX),
            height: (rect.y + rect.height).rounded(.up) - Double(originY)
        )
        var wellPixels = [UInt8](repeating: 0, count: size.width * size.height * 4)
        for row in 0 ..< size.height {
            let caseRow = originY + row
            guard caseRow >= 0, caseRow < caseHeight else { continue }
            for column in 0 ..< size.width {
                let caseColumn = originX + column
                guard caseColumn >= 0, caseColumn < caseWidth else { continue }
                // Rows are top-down in both buffers: CoreGraphics fills a bitmap's memory from
                // the image's top row.
                guard casePixels[(caseRow * caseWidth + caseColumn) * 4 + 3] == 0 else { continue }
                let index = (row * size.width + column) * 4
                wellPixels[index] = 255
                wellPixels[index + 1] = 255
                wellPixels[index + 2] = 255
                wellPixels[index + 3] = 255
            }
        }
        let image: CGImage? = wellPixels.withUnsafeMutableBytes { buffer in
            CGContext(
                data: buffer.baseAddress,
                width: size.width,
                height: size.height,
                bitsPerComponent: 8,
                bytesPerRow: size.width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            )?.makeImage()
        }
        guard let image else { throw IOSDeviceFrameResolutionError.rasterizationFailed }
        let context = try bitmapContext(size: size)
        context.draw(image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
        return try raster(from: context, size: size)
    }

    /// Draws upright rasters at their top-left rects into a y-up context. Never by flipping the
    /// context: an image drawn under a flipped CTM comes out mirrored.
    private func draw(
        _ pieces: [IOSDeviceFrameNineSlicePiece],
        in context: CGContext,
        height: Int
    ) throws {
        for piece in pieces {
            guard piece.destinationRect.width > 0, piece.destinationRect.height > 0 else {
                throw IOSDeviceFrameResolutionError.invalidComposition
            }
            context.draw(try decodePNG(piece.raster), in: drawingRect(piece.destinationRect, height: height))
        }
    }

    /// A top-left `ScreenRect` in a y-up context `height` pixels tall.
    private func drawingRect(_ rect: ScreenRect, height: Int) -> CGRect {
        CGRect(x: rect.x, y: Double(height) - rect.y - rect.height, width: rect.width, height: rect.height)
    }

    private func bitmapContext(size: ScreenPixelSize) throws -> CGContext {
        guard let context = CGContext(
            data: nil,
            width: size.width,
            height: size.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                | CGBitmapInfo.byteOrder32Big.rawValue
        ) else {
            throw IOSDeviceFrameResolutionError.rasterizationFailed
        }
        context.clear(CGRect(x: 0, y: 0, width: size.width, height: size.height))
        return context
    }

    private func decodePNG(_ raster: IOSDeviceFrameRaster) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(raster.png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width == raster.pixelSize.width,
              image.height == raster.pixelSize.height
        else {
            throw IOSDeviceFrameResolutionError.invalidRaster
        }
        return image
    }

    private func raster(from context: CGContext, size: ScreenPixelSize) throws -> IOSDeviceFrameRaster {
        guard let image = context.makeImage() else {
            throw IOSDeviceFrameResolutionError.rasterizationFailed
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw IOSDeviceFrameResolutionError.rasterizationFailed
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw IOSDeviceFrameResolutionError.rasterizationFailed
        }
        return IOSDeviceFrameRaster(png: data as Data, pixelSize: size)
    }
}

package actor IOSDeviceFrameResolver: IOSDeviceFrameResolving {
    /// Names the device in debug logs.
    private let deviceUDID: String
    private let deviceTypeSource: any IOSDeviceTypeSource
    private let plistReader: any IOSDeviceKitPlistReading
    /// Whether the chrome's buttons stay pressable artwork (the Simulator presses them). Without it
    /// every button is drawn into the shell like Home and the ringer, and the frame lists none.
    private let pressableButtons: Bool
    private let chromeRoot: URL
    private let renderer: any IOSDeviceFrameRendering

    /// The device type bundle and its profile chrome are static for the life of a live Simulator
    /// session. A task provides one single-flight lookup even when the UI asks for a frame
    /// concurrently.
    private var deviceTypeTask: Task<DeviceTypeResolution?, any Error>?
    /// `capabilities.plist` is only read for a multi-panel device, where the lit panel (not the
    /// profile) decides the chrome and the screen corner radii.
    private var displaysTask: Task<[DeviceDisplayProfile], any Error>?
    /// One chrome manifest lookup per DeviceKit chrome identifier. A foldable resolves a different
    /// chrome for each lit panel, so the identifier, not the device, keys the source.
    private var sourceTasks: [String: Task<DeviceKitFrameSource?, any Error>] = [:]
    /// Output is additionally memoized by the authenticated screen geometry. Rotation, a
    /// resized guest display and a posture change (the geometry carries the lit panel) must
    /// produce a new output, while repeated reads never re-run simctl or rasterization.
    private var frameTasks: [ScreenGeometry: Task<PlatformDeviceFrame?, any Error>] = [:]

    package init(
        deviceUDID: String,
        deviceTypeSource: any IOSDeviceTypeSource,
        plistReader: any IOSDeviceKitPlistReading = FoundationIOSDeviceKitPlistReader(),
        pressableButtons: Bool = true,
        chromeRoot: URL = deviceKitChromeRoot,
        renderer: any IOSDeviceFrameRendering = CoreGraphicsIOSDeviceFrameRenderer()
    ) {
        self.deviceUDID = deviceUDID
        self.deviceTypeSource = deviceTypeSource
        self.plistReader = plistReader
        self.pressableButtons = pressableButtons
        self.chromeRoot = chromeRoot.standardizedFileURL
        self.renderer = renderer
    }

    package func resolve(screenGeometry: ScreenGeometry) async throws -> PlatformDeviceFrame? {
        try Task.checkCancellation()
        if let task = frameTasks[screenGeometry] {
            return try await task.value
        }

        // Register the geometry task before the first suspension point. Otherwise two callers
        // can both observe an empty cache while awaiting source discovery and rasterize the same
        // DeviceKit artwork twice.
        let deviceTypeTask = deviceTypeResolutionTask()
        let deviceTypeTaskSnapshot = deviceTypeTask
        let litPanel = screenGeometry.display.flatMap { $0.panelCount > 1 ? $0 : nil }
        // Also without a lit panel (a cached shell while the device boots or the mirror
        // connects): the default chrome's panel still has its own corner radii.
        let displaysTask = displayProfilesTask(deviceTypeTask: deviceTypeTask)
        let deviceUDID = self.deviceUDID
        let renderer = self.renderer
        let task = Task<PlatformDeviceFrame?, any Error> { [self] in
            guard let deviceType = try await deviceTypeTask.value else { return nil }
            var chromeIdentifier = deviceType.profileChromeIdentifier
            var panelRadii: DeviceFrameNativeRadii?
            if let litPanel {
                let profile = try await displaysTask.value.first { $0.screenID == litPanel.identifier }
                if let profileChrome = profile?.trimmedChromeIdentifier {
                    chromeIdentifier = profileChrome
                }
                panelRadii = profile?.nativeRadii
                if panelRadii == nil {
                    logUnavailable(
                        deviceUDID: deviceUDID,
                        reason: "no per-corner radii for display \(litPanel.identifier); deriving from chrome"
                    )
                }
            } else {
                // The panel the default chrome draws (the iPhone Duo's cover: square on the
                // hinge side), never radii averaged from the artwork.
                panelRadii = try await displaysTask.value.first {
                    $0.trimmedChromeIdentifier == chromeIdentifier && $0.nativeRadii != nil
                }?.nativeRadii
            }
            guard let source = try await sourceResolutionTask(
                chromeIdentifier: chromeIdentifier
            ).value else {
                return nil
            }
            return try await Self.buildFrame(
                source: source,
                screenGeometry: screenGeometry,
                panelRadii: panelRadii,
                volumeFollowsOrientation: deviceType.volumeFollowsOrientation,
                renderer: renderer,
                deviceUDID: deviceUDID
            )
        }
        frameTasks[screenGeometry] = task
        do {
            let frame = try await task.value
            if frame == nil, frameTasks[screenGeometry] == task {
                // "No frame" is not a fact about the device type: a Simulator still being created
                // has no device type in `simctl` yet. Keeping it would leave that device bare for
                // the daemon's whole life, so the next request looks again.
                frameTasks[screenGeometry] = nil
                if self.deviceTypeTask == deviceTypeTaskSnapshot { self.deviceTypeTask = nil }
                if self.displaysTask == displaysTask { self.displaysTask = nil }
            }
            return frame
        } catch {
            frameTasks[screenGeometry] = nil
            throw error
        }
    }

    /// The device's pressable hardware buttons, from its DeviceKit chrome: each with the HID
    /// usage DeviceKit declares for it. Empty when the device type has no DeviceKit chrome.
    package func hardwareButtons() async throws -> [HardwareButton: IOSHardwareButtonUsage] {
        guard let deviceType = try await deviceTypeResolutionTask().value,
              let source = try await sourceResolutionTask(
                  chromeIdentifier: deviceType.profileChromeIdentifier
              ).value
        else {
            return [:]
        }
        return source.hardwareButtons
    }

    /// `hardwareButtons()` by job in `screenGeometry`: where iPadOS swapped the volume buttons'
    /// jobs for the way the iPad is held, raising the volume presses the physical button that
    /// raises it now. The frame's labels follow the same rule, so the button under the pointer,
    /// the toolbar, the CLI and MCP all mean the same thing.
    ///
    /// Decided from the chrome's button offsets and the geometry's turn alone: a press never waits
    /// for (or fails with) a frame render.
    package func hardwareButtons(screenGeometry: ScreenGeometry?) async throws -> [HardwareButton: IOSHardwareButtonUsage] {
        guard let deviceType = try await deviceTypeResolutionTask().value,
              let source = try await sourceResolutionTask(
                  chromeIdentifier: deviceType.profileChromeIdentifier
              ).value
        else {
            return [:]
        }
        var usages = source.hardwareButtons
        guard deviceType.volumeFollowsOrientation,
              let screenGeometry,
              volumeJobsSwapped(
                  source.buttons,
                  by: rotation(for: screenGeometry, requiresQuarterTurn: screenGeometry.orientation == .landscape)
              ),
              let up = usages[.volumeUp],
              let down = usages[.volumeDown]
        else {
            return usages
        }
        usages[.volumeUp] = down
        usages[.volumeDown] = up
        return usages
    }

    private func deviceTypeResolutionTask() -> Task<DeviceTypeResolution?, any Error> {
        if let deviceTypeTask {
            return deviceTypeTask
        }

        let deviceUDID = self.deviceUDID
        let deviceTypeSource = self.deviceTypeSource
        let plistReader = self.plistReader
        let task = Task<DeviceTypeResolution?, any Error> {
            do {
                try Task.checkCancellation()
                guard let deviceType = try await deviceTypeSource.deviceType() else {
                    return nil
                }
                let bundlePath = deviceType.bundleURL
                guard let chromeIdentifier = try await Self.chromeIdentifier(
                    deviceTypeBundlePath: bundlePath,
                    plistReader: plistReader
                ) else {
                    return nil
                }
                return DeviceTypeResolution(
                    bundlePath: bundlePath,
                    profileChromeIdentifier: chromeIdentifier,
                    volumeFollowsOrientation: deviceType.productFamily == "iPad"
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                IOSDeviceFrameLog.runtime.debug(
                    "iOS DeviceKit device type resolution failed for \(deviceUDID, privacy: .id); error=\(error: error)"
                )
                return nil
            }
        }
        deviceTypeTask = task
        return task
    }

    private func displayProfilesTask(
        deviceTypeTask: Task<DeviceTypeResolution?, any Error>
    ) -> Task<[DeviceDisplayProfile], any Error> {
        if let displaysTask {
            return displaysTask
        }

        let deviceUDID = self.deviceUDID
        let plistReader = self.plistReader
        let task = Task<[DeviceDisplayProfile], any Error> {
            do {
                guard let deviceType = try await deviceTypeTask.value else { return [] }
                return try await Self.displayProfiles(
                    deviceTypeBundlePath: deviceType.bundlePath,
                    plistReader: plistReader
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                IOSDeviceFrameLog.runtime.debug(
                    "iOS DeviceKit display profiles failed for \(deviceUDID, privacy: .id); error=\(error: error)"
                )
                return []
            }
        }
        displaysTask = task
        return task
    }

    private func sourceResolutionTask(
        chromeIdentifier: String
    ) -> Task<DeviceKitFrameSource?, any Error> {
        if let task = sourceTasks[chromeIdentifier] {
            return task
        }

        let deviceUDID = self.deviceUDID
        let chromeRoot = self.chromeRoot
        let pressableButtons = self.pressableButtons
        let task = Task<DeviceKitFrameSource?, any Error> {
            try await Self.resolveSource(
                deviceUDID: deviceUDID,
                chromeIdentifier: chromeIdentifier,
                chromeRoot: chromeRoot,
                pressableButtons: pressableButtons
            )
        }
        sourceTasks[chromeIdentifier] = task
        return task
    }

    private static func resolveSource(
        deviceUDID: String,
        chromeIdentifier: String,
        chromeRoot: URL,
        pressableButtons: Bool
    ) async throws -> DeviceKitFrameSource? {
        do {
            try Task.checkCancellation()
            guard chromeIdentifier.hasPrefix(deviceKitChromeIdentifierPrefix) else {
                logUnavailable(
                    deviceUDID: deviceUDID,
                    reason: "profile chrome identifier is not a DeviceKit chrome"
                )
                return nil
            }

            let suffix = String(chromeIdentifier.dropFirst(deviceKitChromeIdentifierPrefix.count))
            guard isSafePathComponent(suffix) else {
                logUnavailable(deviceUDID: deviceUDID, reason: "unsafe DeviceKit chrome identifier")
                return nil
            }
            let resources = chromeRoot
                .appendingPathComponent("\(suffix).devicechrome", isDirectory: true)
                .appendingPathComponent("Contents", isDirectory: true)
                .appendingPathComponent("Resources", isDirectory: true)
                .standardizedFileURL
            guard resources.path.hasPrefix(chromeRoot.path + "/") else {
                logUnavailable(deviceUDID: deviceUDID, reason: "DeviceKit resources escaped root")
                return nil
            }

            let manifestURL = resources.appendingPathComponent("chrome.json")
            let manifest: DeviceKitChromeManifest = try await onRenderQueue {
                let data = try Data(contentsOf: manifestURL, options: [.mappedIfSafe])
                return try JSONDecoder().decode(DeviceKitChromeManifest.self, from: data)
            }
            guard let strategy = renderStrategy(manifest: manifest, resources: resources) else {
                logUnavailable(
                    deviceUDID: deviceUDID,
                    reason: "DeviceKit chrome does not provide a composite or complete nine-slice"
                )
                return nil
            }

            return DeviceKitFrameSource(
                // The profile value selected the on-disk directory and has already passed the
                // strict DeviceKit-prefix and path-component checks above. Never propagate an
                // arbitrary manifest string into `sourceRevision`.
                chromeIdentifier: chromeIdentifier,
                resources: resources,
                strategy: strategy,
                outerCornerRadiusX: manifest.paths?.simpleOutsideBorder?.cornerRadiusX ?? 0,
                outerCornerRadiusY: manifest.paths?.simpleOutsideBorder?.cornerRadiusY ?? 0,
                hardwareButtons: pressableButtons ? hardwareButtonUsages(manifest.inputs ?? []) : [:],
                buttons: (manifest.inputs ?? []).compactMap(DeviceKitButton.init(manifestButton:)).map {
                    pressableButtons ? $0 : $0.drawnIntoShell()
                }
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            IOSDeviceFrameLog.runtime.debug(
                "iOS DeviceKit frame source resolution failed for \(deviceUDID, privacy: .id); error=\(error: error)"
            )
            return nil
        }
    }

    private static func buildFrame(
        source: DeviceKitFrameSource,
        screenGeometry: ScreenGeometry,
        panelRadii: DeviceFrameNativeRadii?,
        volumeFollowsOrientation: Bool,
        renderer: any IOSDeviceFrameRendering,
        deviceUDID: String
    ) async throws -> PlatformDeviceFrame? {
        do {
            try Task.checkCancellation()
            let natural: NaturalFrame
            switch source.strategy {
            case let .composite(name, sizing, padding, nineSlice):
                let url = try source.pdfURL(named: name)
                let raster = try await onRenderQueue {
                    try renderer.renderPDF(at: url, scale: Double(deviceFrameRenderScale))
                }
                do {
                    let fitted = try naturalCompositeFrame(
                        raster: raster,
                        screenGeometry: screenGeometry,
                        source: source
                    )
                    if let nineSlice, !fitted.isEvenlyFramed,
                       try await nineSliceHasRealArtwork(nineSlice, source: source, renderer: renderer) {
                        do {
                            natural = try await naturalNineSliceFrame(
                                nineSlice,
                                screenGeometry: screenGeometry,
                                source: source,
                                renderer: renderer
                            )
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            // The uneven composite still frames the screen; losing the shell
                            // altogether would be worse than a thick bezel.
                            IOSDeviceFrameLog.runtime.debug(
                                "iOS DeviceKit nine-slice fallback failed for \(deviceUDID, privacy: .id); keeping the composite; error=\(error: error)"
                            )
                            natural = try await composedComposite(
                                fitted, padding: padding, source: source, renderer: renderer, scale: 1
                            )
                        }
                    } else {
                        natural = try await composedComposite(
                                fitted, padding: padding, source: source, renderer: renderer, scale: 1
                            )
                    }
                } catch IOSDeviceFrameResolutionError.geometryDoesNotFitArtwork {
                    guard let sizing,
                          let scale = try compositeUpscale(raster: raster, sizing: sizing, screenGeometry: screenGeometry)
                    else {
                        throw IOSDeviceFrameResolutionError.geometryDoesNotFitArtwork
                    }
                    let scaled = try await onRenderQueue {
                        try renderer.renderPDF(at: url, scale: Double(deviceFrameRenderScale) * scale)
                    }
                    natural = try await composedComposite(
                        try naturalCompositeFrame(
                            raster: scaled,
                            screenGeometry: screenGeometry,
                            source: source
                        ),
                        padding: padding,
                        source: source,
                        renderer: renderer,
                        scale: scale
                    )
                }
            case let .nineSlice(nineSlice):
                natural = try await naturalNineSliceFrame(
                    nineSlice,
                    screenGeometry: screenGeometry,
                    source: source,
                    renderer: renderer
                )
            }

            let rotatedRaster = try await onRenderQueue {
                try renderer.rotate(natural.raster, by: natural.rotation)
            }
            let displayRect = try rotated(
                natural.displayRect,
                within: natural.frameSize,
                by: natural.rotation
            )
            let cornerRadii: DeviceFrameCornerRadii
            if let panelRadii {
                cornerRadii = try panelRadii.uprightCornerRadii(
                    quarterTurns: screenGeometry.display?.contentRotation ?? 0,
                    pixelsPerPoint: Double(deviceFrameRenderScale)
                )
            } else {
                cornerRadii = try derivedCornerRadii(
                    source: source,
                    bezelInset: natural.bezelInset
                )
            }
            // A multi-panel device swaps shell and radii when the lit panel changes. The chrome
            // identifier already differs between panels, but the screen ID keeps two panels that
            // share artwork distinct as well.
            let panelRevision = screenGeometry.display.flatMap { $0.panelCount > 1 ? "-display\($0.identifier)" : nil } ?? ""
            let layer = try DeviceFrameLayer(
                // DeviceKit's composite artwork paints the display opening opaque black.
                // It is the physical shell beneath the live surface, not an overlay: drawing
                // it above the H.264 layer hides every decoded frame. CoreSimulator already
                // includes display occlusions (for example Dynamic Island) in the captured
                // screen, so the live surface must sit on top of this shell raster.
                role: .shellUnderlay,
                pixelSize: rotatedRaster.pixelSize,
                destinationRect: ScreenRect(
                    x: 0,
                    y: 0,
                    width: Double(rotatedRaster.pixelSize.width),
                    height: Double(rotatedRaster.pixelSize.height)
                ),
                contentType: "image/png",
                data: rotatedRaster.png
            )
            var buttons = try await onRenderQueue {
                try natural.buttons.map {
                    try rotated($0, within: natural.frameSize, by: natural.rotation, renderer: renderer)
                }
            }
            if volumeFollowsOrientation, volumeJobsSwapped(source.buttons, by: natural.rotation) {
                buttons = buttons.map {
                    switch $0.button {
                    case .volumeUp: DeviceFrameButton(button: .volumeDown, rect: $0.rect, artwork: $0.artwork)
                    case .volumeDown: DeviceFrameButton(button: .volumeUp, rect: $0.rect, artwork: $0.artwork)
                    default: $0
                    }
                }
            }
            return try PlatformDeviceFrame(
                screenGeometry: screenGeometry,
                frameSize: rotatedRaster.pixelSize,
                displayRect: displayRect,
                cornerRadii: cornerRadii,
                sourceRevision: "devicekit-\(source.chromeIdentifier)\(panelRevision)-\(fnv1a(rotatedRaster.png))-\(natural.rotation.rawValue)",
                layers: [layer],
                buttons: buttons
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            IOSDeviceFrameLog.runtime.debug(
                "iOS DeviceKit frame rendering failed for \(deviceUDID, privacy: .id); error=\(error: error)"
            )
            return nil
        }
    }

    private static func composedComposite(
        _ natural: NaturalFrame,
        padding: DeviceKitDevicePadding,
        source: DeviceKitFrameSource,
        renderer: any IOSDeviceFrameRendering,
        scale: Double
    ) async throws -> NaturalFrame {
        try await onRenderQueue {
            try composeButtons(
                onto: try padded(natural, by: padding, scale: scale, renderer: renderer),
                source: source,
                renderer: renderer,
                scale: scale
            )
        }
    }

    private static func naturalNineSliceFrame(
        _ nineSlice: DeviceKitNineSliceStrategy,
        screenGeometry: ScreenGeometry,
        source: DeviceKitFrameSource,
        renderer: any IOSDeviceFrameRendering
    ) async throws -> NaturalFrame {
        let plan = try nineSlicePlan(screenGeometry: screenGeometry, nineSlice: nineSlice)
        let rendered = try await onRenderQueue {
            try renderNineSlice(plan: plan, nineSlice: nineSlice, source: source, renderer: renderer)
        }
        var natural = NaturalFrame(
            raster: rendered.raster,
            frameSize: plan.frameSize,
            displayRect: plan.displayRect,
            bezelInset: plan.bezelInset,
            rotation: plan.rotation
        )
        natural.buttons = rendered.buttons
        return natural
    }

    private static func chromeIdentifier(
        deviceTypeBundlePath: URL,
        plistReader: any IOSDeviceKitPlistReading
    ) async throws -> String? {
        let profileURL = deviceTypeBundlePath
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Resources", isDirectory: true)
            .appendingPathComponent("profile.plist")
        guard let profileData = try await plistReader.json(ofPlistAt: profileURL, label: "DeviceKit profile") else {
            return nil
        }
        let profile = try JSONDecoder().decode(DeviceTypeProfile.self, from: profileData)
        let identifier = profile.chromeIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let identifier, !identifier.isEmpty else {
            return nil
        }
        return identifier
    }

    private static func displayProfiles(
        deviceTypeBundlePath: URL,
        plistReader: any IOSDeviceKitPlistReading
    ) async throws -> [DeviceDisplayProfile] {
        let capabilitiesURL = deviceTypeBundlePath
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Resources", isDirectory: true)
            .appendingPathComponent("capabilities.plist")
        guard let data = try await plistReader.json(ofPlistAt: capabilitiesURL, label: "DeviceKit capabilities") else {
            return []
        }
        return try JSONDecoder().decode(DeviceTypeCapabilities.self, from: data)
            .capabilities?.displays ?? []
    }
}

private struct DeviceTypeProfile: Decodable, Sendable {
    let chromeIdentifier: String?
}

private struct DeviceTypeResolution: Sendable, Hashable {
    let bundlePath: URL
    let profileChromeIdentifier: String
    /// iPadOS gives the volume buttons their job by where they sit: the one to the right or on top
    /// raises the volume, whichever way the iPad is held. An iPhone's keep theirs. A real iPad can
    /// pin them (Settings › Sounds › Fixed Position Volume Controls); the Simulator has no Sounds
    /// settings, so its iPads always follow the orientation (checked on iOS 27.2).
    let volumeFollowsOrientation: Bool
}

private struct DeviceTypeCapabilities: Decodable, Sendable {
    struct Capabilities: Decodable, Sendable {
        let displays: [DeviceDisplayProfile]?
    }

    let capabilities: Capabilities?
}

/// One `capabilities.displays[]` entry of a CoreSimulator device type. Corner radii are in points
/// of the panel's native (digitizer) orientation.
private struct DeviceDisplayProfile: Decodable, Sendable {
    let screenID: Int?
    let chromeIdentifier: String?
    let cornerRadiusUL: Double?
    let cornerRadiusUR: Double?
    let cornerRadiusLR: Double?
    let cornerRadiusLL: Double?

    var trimmedChromeIdentifier: String? {
        let trimmed = chromeIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }

    var nativeRadii: DeviceFrameNativeRadii? {
        guard let cornerRadiusUL, let cornerRadiusUR, let cornerRadiusLR, let cornerRadiusLL else {
            return nil
        }
        return DeviceFrameNativeRadii(
            upperLeft: cornerRadiusUL,
            upperRight: cornerRadiusUR,
            lowerRight: cornerRadiusLR,
            lowerLeft: cornerRadiusLL
        )
    }
}

/// A panel's screen corner radii in points, in its native buffer orientation.
package struct DeviceFrameNativeRadii: Sendable, Hashable {
    package let upperLeft: Double
    package let upperRight: Double
    package let lowerRight: Double
    package let lowerLeft: Double

    package init(upperLeft: Double, upperRight: Double, lowerRight: Double, lowerLeft: Double) {
        self.upperLeft = upperLeft
        self.upperRight = upperRight
        self.lowerRight = lowerRight
        self.lowerLeft = lowerLeft
    }

    /// Brings the radii to the upright orientation the frame is drawn in and converts points to
    /// frame pixels. `quarterTurns` is `ScreenDisplay.contentRotation`: clockwise quarter turns
    /// from the native buffer to upright. Each clockwise turn carries a corner to the next one
    /// clockwise (upper-left -> upper-right -> lower-right -> lower-left -> upper-left), so the
    /// radius that sat on the lower-left corner ends up on the upper-left one. The resolver's
    /// artwork rotation orients the shell to this same upright frame, so no further turn applies.
    package func uprightCornerRadii(
        quarterTurns: Int,
        pixelsPerPoint: Double
    ) throws -> DeviceFrameCornerRadii {
        var corners = [upperLeft, upperRight, lowerRight, lowerLeft]
        let turns = ((quarterTurns % 4) + 4) % 4
        corners = Array(corners.suffix(turns) + corners.prefix(4 - turns))
        return try DeviceFrameCornerRadii(
            topLeft: corners[0] * pixelsPerPoint,
            topRight: corners[1] * pixelsPerPoint,
            bottomRight: corners[2] * pixelsPerPoint,
            bottomLeft: corners[3] * pixelsPerPoint
        )
    }
}

private struct DeviceKitChromeManifest: Decodable, Sendable {
    struct Images: Decodable, Sendable {
        /// Room the artwork reserves outside the body so a button can poke out of it, in points.
        /// Every side is optional in the manifest: iPad only pads the top and the right.
        struct DevicePadding: Decodable, Sendable {
            let top: Double?
            let left: Double?
            let bottom: Double?
            let right: Double?
        }

        struct Sizing: Decodable, Sendable {
            let leftWidth: Double?
            let rightWidth: Double?
            let topHeight: Double?
            let bottomHeight: Double?
        }

        let composite: String?
        let topLeft: String?
        let top: String?
        let topRight: String?
        let right: String?
        let bottomRight: String?
        let bottom: String?
        let bottomLeft: String?
        let left: String?
        let sizing: Sizing?
        let devicePadding: DevicePadding?
    }

    struct Paths: Decodable, Sendable {
        struct SimpleOutsideBorder: Decodable, Sendable {
            let cornerRadiusX: Double?
            let cornerRadiusY: Double?
        }

        let simpleOutsideBorder: SimpleOutsideBorder?
    }

    struct Button: Decodable, Sendable {
        struct Offset: Decodable, Sendable {
            let x: Double
            let y: Double
        }

        struct Offsets: Decodable, Sendable {
            let normal: Offset?
            /// Where the Simulator slides the button out to under the pointer.
            let rollover: Offset?
        }

        let name: String?
        let type: String?
        let usagePage: UInt64?
        let usage: UInt64?
        let image: String?
        let imageDown: String?
        let onTop: Bool?
        let anchor: String?
        let align: String?
        let offsets: Offsets?
    }

    let identifier: String?
    let images: Images?
    let paths: Paths?
    let inputs: [Button]?
}

private struct DeviceKitFrameSource: Sendable, Hashable {
    let chromeIdentifier: String
    let resources: URL
    let strategy: DeviceKitRenderStrategy
    let outerCornerRadiusX: Double
    let outerCornerRadiusY: Double
    /// The chrome's pressable buttons and the HID usage DeviceKit declares for each.
    let hardwareButtons: [HardwareButton: IOSHardwareButtonUsage]
    /// The chrome's button artwork, drawn around the body whatever the strategy.
    let buttons: [DeviceKitButton]

    func pdfURL(named name: String) throws -> URL {
        guard isSafePathComponent(name) else {
            throw IOSDeviceFrameResolutionError.unsafeAssetName
        }
        let url = resources.appendingPathComponent(name).appendingPathExtension("pdf")
            .standardizedFileURL
        guard url.path.hasPrefix(resources.path + "/") else {
            throw IOSDeviceFrameResolutionError.unsafeAssetName
        }
        return url
    }
}

private enum DeviceKitRenderStrategy: Sendable, Hashable {
    /// A fixed artwork. `sizing` (the chrome's bezel insets, in points) scales it up uniformly
    /// for a display larger than the artwork's screen area, as Device Hub does for the iPhone
    /// Duo's inner panel.
    ///
    /// `nineSlice` is the same chrome's edge-and-corner artwork when it ships both. It takes over
    /// when the composite was drawn for another screen aspect than the display it frames (the
    /// iPhone Air shares the 17 Pro Max composite, whose screen opening is taller and wider than
    /// the Air's), because a fixed picture centred on a smaller screen leaves an uneven bezel.
    case composite(
        String,
        sizing: DeviceKitNineSliceSizing?,
        padding: DeviceKitDevicePadding,
        nineSlice: DeviceKitNineSliceStrategy?
    )
    case nineSlice(DeviceKitNineSliceStrategy)
}

/// A chrome drawn from edge and corner pieces around a body, plus the buttons that stick out of it.
private struct DeviceKitNineSliceStrategy: Sendable, Hashable {
    let assets: DeviceKitNineSliceAssets
    let sizing: DeviceKitNineSliceSizing
    let padding: DeviceKitDevicePadding
    let buttons: [DeviceKitButton]
}

/// Points the artwork reserves around the body, outside it, for the buttons.
private struct DeviceKitDevicePadding: Sendable, Hashable {
    let top: Double
    let left: Double
    let bottom: Double
    let right: Double

    static let zero = DeviceKitDevicePadding(top: 0, left: 0, bottom: 0, right: 0)
}

private struct DeviceKitNineSliceAssets: Sendable, Hashable {
    let topLeft: String
    let top: String
    let topRight: String
    let right: String
    let bottomRight: String
    let bottom: String
    let bottomLeft: String
    let left: String
}

private struct DeviceKitNineSliceSizing: Sendable, Hashable {
    let leftWidth: Double
    let rightWidth: Double
    let topHeight: Double
    let bottomHeight: Double
}

private struct DeviceKitButton: Sendable, Hashable {
    /// The pressable button this artwork is; nil for one Trail does not press (Home, the ringer).
    let button: HardwareButton?
    let image: String
    /// The cap while held down (DeviceKit's `imageDown`, drawn in its place).
    let imageDown: String?
    let anchor: String
    let align: String
    let x: Double
    let y: Double
    let rolloverX: Double?
    let rolloverY: Double?
    /// Whether the button is drawn over the body. DeviceKit draws the others under it, so only the
    /// part that sticks out past the body shows.
    let onTop: Bool
}

private struct NineSlicePlan: Sendable, Hashable {
    /// The whole picture: the body plus the padding the buttons poke out into.
    let frameSize: ScreenPixelSize
    /// The body (the device's casing) inside the frame, past the padding.
    let bodyRect: ScreenRect
    let displayRect: ScreenRect
    /// The thinnest bezel between the body's edge and the screen, in frame pixels.
    let bezelInset: Double
    let rotation: IOSDeviceFrameRotation
}

private struct NaturalFrame: Sendable, Hashable {
    let raster: IOSDeviceFrameRaster
    let frameSize: ScreenPixelSize
    let displayRect: ScreenRect
    /// The thinnest bezel between the body's edge and the screen, in frame pixels.
    let bezelInset: Double
    let rotation: IOSDeviceFrameRotation
    /// Pressable buttons in the natural (unturned) frame.
    var buttons: [DeviceFrameButton] = []
}

private enum IOSDeviceFrameResolutionError: Error, Sendable, CustomStringConvertible {
    case invalidPDF(String)
    case invalidRaster
    case invalidComposition
    case rasterizationFailed
    case unsafeAssetName
    case geometryDoesNotFitArtwork
    case invalidNineSlice

    var description: String {
        switch self {
        case let .invalidPDF(name):
            "DeviceKit PDF \(name) could not be rendered."
        case .invalidRaster:
            "DeviceKit raster could not be decoded."
        case .invalidComposition:
            "DeviceKit nine-slice composition is invalid."
        case .rasterizationFailed:
            "DeviceKit artwork could not be rasterized."
        case .unsafeAssetName:
            "DeviceKit artwork contained an unsafe asset name."
        case .geometryDoesNotFitArtwork:
            "Current screen geometry does not fit the DeviceKit artwork."
        case .invalidNineSlice:
            "DeviceKit nine-slice metadata is incomplete or invalid."
        }
    }
}

private func renderStrategy(
    manifest: DeviceKitChromeManifest,
    resources _: URL
) -> DeviceKitRenderStrategy? {
    guard let images = manifest.images else { return nil }
    let sizing = DeviceKitNineSliceSizing(images: images)
    let nineSlice: DeviceKitNineSliceStrategy? = if let assets = DeviceKitNineSliceAssets(images: images),
                                                    let sizing {
        DeviceKitNineSliceStrategy(
            assets: assets,
            sizing: sizing,
            padding: DeviceKitDevicePadding(images: images),
            buttons: (manifest.inputs ?? []).compactMap(DeviceKitButton.init(manifestButton:))
        )
    } else {
        nil
    }
    if let composite = images.composite, isSafePathComponent(composite) {
        return .composite(
            composite,
            sizing: sizing,
            padding: DeviceKitDevicePadding(images: images),
            nineSlice: nineSlice
        )
    }
    return nineSlice.map(DeviceKitRenderStrategy.nineSlice)
}

private extension DeviceKitDevicePadding {
    init(images: DeviceKitChromeManifest.Images) {
        guard let padding = images.devicePadding else {
            self = .zero
            return
        }
        // A negative or non-finite inset would shrink the body past the artwork; read it as none.
        func points(_ value: Double?) -> Double {
            guard let value, value.isFinite, value > 0 else { return 0 }
            return value
        }
        self.init(
            top: points(padding.top),
            left: points(padding.left),
            bottom: points(padding.bottom),
            right: points(padding.right)
        )
    }
}

private extension DeviceKitNineSliceAssets {
    init?(images: DeviceKitChromeManifest.Images) {
        guard let topLeft = images.topLeft,
              let top = images.top,
              let topRight = images.topRight,
              let right = images.right,
              let bottomRight = images.bottomRight,
              let bottom = images.bottom,
              let bottomLeft = images.bottomLeft,
              let left = images.left
        else {
            return nil
        }
        let names = [topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left]
        guard names.allSatisfy(isSafePathComponent) else { return nil }
        self.init(
            topLeft: topLeft,
            top: top,
            topRight: topRight,
            right: right,
            bottomRight: bottomRight,
            bottom: bottom,
            bottomLeft: bottomLeft,
            left: left
        )
    }
}

private extension DeviceKitNineSliceSizing {
    init?(images: DeviceKitChromeManifest.Images) {
        guard let sizing = images.sizing,
              let leftWidth = sizing.leftWidth,
              let rightWidth = sizing.rightWidth,
              let topHeight = sizing.topHeight,
              let bottomHeight = sizing.bottomHeight
        else {
            return nil
        }
        let values = [leftWidth, rightWidth, topHeight, bottomHeight]
        guard values.allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
        self.init(
            leftWidth: leftWidth,
            rightWidth: rightWidth,
            topHeight: topHeight,
            bottomHeight: bottomHeight
        )
    }
}

private extension DeviceKitButton {
    /// The same artwork without a press job: drawn into the shell like Home and the ringer.
    func drawnIntoShell() -> DeviceKitButton {
        DeviceKitButton(
            button: nil, image: image, imageDown: imageDown, anchor: anchor, align: align,
            x: x, y: y, rolloverX: rolloverX, rolloverY: rolloverY, onTop: onTop
        )
    }

    init?(manifestButton: DeviceKitChromeManifest.Button) {
        guard let image = manifestButton.image,
              isSafePathComponent(image),
              let anchor = manifestButton.anchor?.lowercased(),
              ["left", "right", "top", "bottom"].contains(anchor),
              let offset = manifestButton.offsets?.normal,
              offset.x.isFinite, offset.y.isFinite
        else {
            return nil
        }
        let align = manifestButton.align?.lowercased() ?? "center"
        guard ["leading", "center", "trailing"].contains(align) else { return nil }
        let rollover = manifestButton.offsets?.rollover.flatMap { $0.x.isFinite && $0.y.isFinite ? $0 : nil }
        self.init(
            button: manifestButton.type == "button" ? manifestButton.name.flatMap(HardwareButton.init(deviceKitName:)) : nil,
            image: image,
            imageDown: manifestButton.imageDown.flatMap { isSafePathComponent($0) ? $0 : nil },
            anchor: anchor,
            align: align,
            x: offset.x,
            y: offset.y,
            rolloverX: rollover?.x,
            rolloverY: rollover?.y,
            // Absent means the legacy behavior: drawn over the body.
            onTop: manifestButton.onTop ?? true
        )
    }
}

private func naturalCompositeFrame(
    raster: IOSDeviceFrameRaster,
    screenGeometry: ScreenGeometry,
    source _: DeviceKitFrameSource
) throws -> NaturalFrame {
    let currentDisplay = try screenArtworkSize(screenGeometry)
    let sourceIsLandscape = raster.pixelSize.width > raster.pixelSize.height
    let currentIsLandscape = currentDisplay.width > currentDisplay.height
    let rotation = rotation(for: screenGeometry, requiresQuarterTurn: sourceIsLandscape != currentIsLandscape)
    let naturalDisplay = if rotation.swapsDimensions {
        try ScreenPixelSize(width: currentDisplay.height, height: currentDisplay.width)
    } else {
        currentDisplay
    }
    guard raster.pixelSize.width >= naturalDisplay.width,
          raster.pixelSize.height >= naturalDisplay.height
    else {
        throw IOSDeviceFrameResolutionError.geometryDoesNotFitArtwork
    }
    let displayRect = try ScreenRect(
        x: Double(raster.pixelSize.width - naturalDisplay.width) / 2,
        y: Double(raster.pixelSize.height - naturalDisplay.height) / 2,
        width: Double(naturalDisplay.width),
        height: Double(naturalDisplay.height)
    )
    return NaturalFrame(
        raster: raster,
        frameSize: raster.pixelSize,
        displayRect: displayRect,
        bezelInset: min(displayRect.x, displayRect.y),
        rotation: rotation
    )
}

private extension NaturalFrame {
    /// Whether the screen sits with the same margin on every axis. A composite drawn for a taller
    /// or wider screen than the display leaves a thick bezel on one axis and a thin one on the
    /// other, which no real device has: a margin within one point of each other is rounding.
    var isEvenlyFramed: Bool {
        abs(displayRect.x - displayRect.y) <= Double(deviceFrameRenderScale)
    }
}

/// Whether the chrome's edge-and-corner pieces are real artwork. DeviceKit ships `phone14` and
/// `phone15` (the iPhone Duo's) with pieces that are a solid red slab labelled "unused": a
/// placeholder for a chrome that is drawn only from its composite. Stretching it around the screen
/// puts that slab on the device, so such a chrome keeps its composite whatever the aspect.
private func nineSliceHasRealArtwork(
    _ nineSlice: DeviceKitNineSliceStrategy,
    source: DeviceKitFrameSource,
    renderer: any IOSDeviceFrameRendering
) async throws -> Bool {
    let url = try source.pdfURL(named: nineSlice.assets.topLeft)
    let raster = try await onRenderQueue {
        try renderer.renderPDF(at: url, scale: Double(deviceFrameRenderScale))
    }
    return !isUnusedPlaceholderArtwork(raster)
}

/// True when a piece's opaque pixels are the solid red of DeviceKit's "unused" placeholder. A piece
/// that cannot be decoded is not judged: it is treated as real artwork.
package func isUnusedPlaceholderArtwork(_ raster: IOSDeviceFrameRaster) -> Bool {
    guard let source = CGImageSourceCreateWithData(raster.png as CFData, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
          image.width > 0, image.height > 0
    else {
        return false
    }
    let width = image.width
    let height = image.height
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    let drewImage = pixels.withUnsafeMutableBytes { buffer -> Bool in
        guard let context = CGContext(
            data: buffer.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return false
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }
    guard drewImage else { return false }
    var opaque = 0
    var red = 0
    for offset in stride(from: 0, to: pixels.count, by: 4) where pixels[offset + 3] == 255 {
        opaque += 1
        if pixels[offset] > 230, pixels[offset + 1] < 80, pixels[offset + 2] < 40 {
            red += 1
        }
    }
    // The slab is red wherever its label is not; a real bezel never is.
    return opaque > 0 && red * 100 >= opaque * 60
}

/// The uniform scale that makes a composite's screen area (the artwork minus its bezel insets)
/// cover the display, or nil when the insets leave no screen area.
private func compositeUpscale(
    raster: IOSDeviceFrameRaster,
    sizing: DeviceKitNineSliceSizing,
    screenGeometry: ScreenGeometry
) throws -> Double? {
    let display = try screenArtworkSize(screenGeometry)
    let rasterIsLandscape = raster.pixelSize.width > raster.pixelSize.height
    let displayIsLandscape = display.width > display.height
    let (displayWidth, displayHeight) = rasterIsLandscape == displayIsLandscape
        ? (display.width, display.height)
        : (display.height, display.width)
    let renderScale = Double(deviceFrameRenderScale)
    let screenWidth = Double(raster.pixelSize.width) - (sizing.leftWidth + sizing.rightWidth) * renderScale
    let screenHeight = Double(raster.pixelSize.height) - (sizing.topHeight + sizing.bottomHeight) * renderScale
    guard screenWidth > 0, screenHeight > 0 else { return nil }
    let scale = max(Double(displayWidth) / screenWidth, Double(displayHeight) / screenHeight)
    guard scale.isFinite, scale > 1 else { return nil }
    return scale
}

private func nineSlicePlan(
    screenGeometry: ScreenGeometry,
    nineSlice: DeviceKitNineSliceStrategy
) throws -> NineSlicePlan {
    let sizing = nineSlice.sizing
    let padding = nineSlice.padding
    let currentDisplay = try screenArtworkSize(screenGeometry)
    let rotation = rotation(for: screenGeometry, requiresQuarterTurn: screenGeometry.orientation == .landscape)
    let naturalDisplay = if rotation.swapsDimensions {
        try ScreenPixelSize(width: currentDisplay.height, height: currentDisplay.width)
    } else {
        currentDisplay
    }
    let left = try artworkPixels(sizing.leftWidth)
    let right = try artworkPixels(sizing.rightWidth)
    let top = try artworkPixels(sizing.topHeight)
    let bottom = try artworkPixels(sizing.bottomHeight)
    let paddingLeft = try paddingPixels(padding.left)
    let paddingRight = try paddingPixels(padding.right)
    let paddingTop = try paddingPixels(padding.top)
    let paddingBottom = try paddingPixels(padding.bottom)
    let bodyWidth = naturalDisplay.width + left + right
    let bodyHeight = naturalDisplay.height + top + bottom
    return NineSlicePlan(
        frameSize: try ScreenPixelSize(
            width: bodyWidth + paddingLeft + paddingRight,
            height: bodyHeight + paddingTop + paddingBottom
        ),
        bodyRect: try rect(x: paddingLeft, y: paddingTop, width: bodyWidth, height: bodyHeight),
        displayRect: try ScreenRect(
            x: Double(paddingLeft + left),
            y: Double(paddingTop + top),
            width: Double(naturalDisplay.width),
            height: Double(naturalDisplay.height)
        ),
        bezelInset: Double(min(left, right, top, bottom)),
        rotation: rotation
    )
}

private func renderNineSlice(
    plan: NineSlicePlan,
    nineSlice: DeviceKitNineSliceStrategy,
    source: DeviceKitFrameSource,
    renderer: any IOSDeviceFrameRendering
) throws -> (raster: IOSDeviceFrameRaster, buttons: [DeviceFrameButton]) {
    let assets = nineSlice.assets
    var rasterCache: [String: IOSDeviceFrameRaster] = [:]
    func raster(named name: String) throws -> IOSDeviceFrameRaster {
        if let cached = rasterCache[name] { return cached }
        let rendered = try renderer.renderPDF(
            at: try source.pdfURL(named: name),
            scale: Double(deviceFrameRenderScale)
        )
        rasterCache[name] = rendered
        return rendered
    }

    let topLeft = try raster(named: assets.topLeft)
    let top = try raster(named: assets.top)
    let topRight = try raster(named: assets.topRight)
    let right = try raster(named: assets.right)
    let bottomRight = try raster(named: assets.bottomRight)
    let bottom = try raster(named: assets.bottom)
    let bottomLeft = try raster(named: assets.bottomLeft)
    let left = try raster(named: assets.left)

    let leftCornerWidth = max(topLeft.pixelSize.width, bottomLeft.pixelSize.width)
    let rightCornerWidth = max(topRight.pixelSize.width, bottomRight.pixelSize.width)
    let topCornerHeight = max(topLeft.pixelSize.height, topRight.pixelSize.height)
    let bottomCornerHeight = max(bottomLeft.pixelSize.height, bottomRight.pixelSize.height)
    // The pieces tile the body, not the whole frame: the padding around it belongs to the buttons.
    let bodyX = Int(plan.bodyRect.x)
    let bodyY = Int(plan.bodyRect.y)
    let bodyWidth = Int(plan.bodyRect.width)
    let bodyHeight = Int(plan.bodyRect.height)
    guard bodyWidth > leftCornerWidth + rightCornerWidth,
          bodyHeight > topCornerHeight + bottomCornerHeight
    else {
        throw IOSDeviceFrameResolutionError.invalidNineSlice
    }

    let middleWidth = bodyWidth - leftCornerWidth - rightCornerWidth
    let middleHeight = bodyHeight - topCornerHeight - bottomCornerHeight
    let bodyRight = bodyX + bodyWidth
    let bodyBottom = bodyY + bodyHeight

    var pieces: [IOSDeviceFrameNineSlicePiece] = []
    // Edges first; corners go last to preserve the DeviceKit joins exactly.
    pieces.append(.init(raster: top, destinationRect: try rect(
        x: bodyX + leftCornerWidth, y: bodyY, width: middleWidth, height: topCornerHeight
    )))
    pieces.append(.init(raster: right, destinationRect: try rect(
        x: bodyRight - rightCornerWidth,
        y: bodyY + topCornerHeight,
        width: rightCornerWidth,
        height: middleHeight
    )))
    pieces.append(.init(raster: bottom, destinationRect: try rect(
        x: bodyX + leftCornerWidth,
        y: bodyBottom - bottomCornerHeight,
        width: middleWidth,
        height: bottomCornerHeight
    )))
    pieces.append(.init(raster: left, destinationRect: try rect(
        x: bodyX, y: bodyY + topCornerHeight, width: leftCornerWidth, height: middleHeight
    )))
    pieces.append(.init(raster: topLeft, destinationRect: try rect(
        x: bodyX, y: bodyY, width: leftCornerWidth, height: topCornerHeight
    )))
    pieces.append(.init(raster: topRight, destinationRect: try rect(
        x: bodyRight - rightCornerWidth,
        y: bodyY,
        width: rightCornerWidth,
        height: topCornerHeight
    )))
    pieces.append(.init(raster: bottomRight, destinationRect: try rect(
        x: bodyRight - rightCornerWidth,
        y: bodyBottom - bottomCornerHeight,
        width: rightCornerWidth,
        height: bottomCornerHeight
    )))
    pieces.append(.init(raster: bottomLeft, destinationRect: try rect(
        x: bodyX,
        y: bodyBottom - bottomCornerHeight,
        width: leftCornerWidth,
        height: bottomCornerHeight
    )))

    let caseRaster = try renderer.composeNineSlice(
        IOSDeviceFrameNineSliceComposition(frameSize: plan.frameSize, pieces: pieces)
    )
    return try placeButtons(
        nineSlice.buttons,
        aroundCase: caseRaster,
        frameSize: plan.frameSize,
        displayRect: plan.displayRect,
        scale: 1,
        renderer: renderer,
        raster: raster(named:)
    )
}

/// The composite paints only the body: the buttons are separate artwork, placed around it as on
/// the nine-slice. `scale` is the composite's upscale.
/// DeviceKit draws a composite as the body alone; the Simulator sets it inside `devicePadding`, the
/// room the buttons slide out into, as the nine-slice plan does. Without it a cap's whole travel
/// lies under the opaque case and its well is empty, so the button never shows (the 17 Pro's
/// `phone11`).
private func padded(
    _ natural: NaturalFrame,
    by padding: DeviceKitDevicePadding,
    scale: Double,
    renderer: any IOSDeviceFrameRendering
) throws -> NaturalFrame {
    let left = try paddingPixels(padding.left * scale)
    let right = try paddingPixels(padding.right * scale)
    let top = try paddingPixels(padding.top * scale)
    let bottom = try paddingPixels(padding.bottom * scale)
    guard left + right + top + bottom > 0 else { return natural }
    let frameSize = try ScreenPixelSize(
        width: natural.frameSize.width + left + right,
        height: natural.frameSize.height + top + bottom
    )
    let raster = try renderer.composeNineSlice(IOSDeviceFrameNineSliceComposition(
        frameSize: frameSize,
        pieces: [IOSDeviceFrameNineSlicePiece(
            raster: natural.raster,
            destinationRect: try ScreenRect(
                x: Double(left),
                y: Double(top),
                width: Double(natural.frameSize.width),
                height: Double(natural.frameSize.height)
            )
        )]
    ))
    var result = NaturalFrame(
        raster: raster,
        frameSize: frameSize,
        displayRect: try ScreenRect(
            x: natural.displayRect.x + Double(left),
            y: natural.displayRect.y + Double(top),
            width: natural.displayRect.width,
            height: natural.displayRect.height
        ),
        bezelInset: natural.bezelInset,
        rotation: natural.rotation
    )
    result.buttons = natural.buttons
    return result
}

private func composeButtons(
    onto natural: NaturalFrame,
    source: DeviceKitFrameSource,
    renderer: any IOSDeviceFrameRendering,
    scale: Double
) throws -> NaturalFrame {
    guard !source.buttons.isEmpty else { return natural }
    var rasterCache: [String: IOSDeviceFrameRaster] = [:]
    let placed = try placeButtons(
        source.buttons,
        aroundCase: natural.raster,
        frameSize: natural.frameSize,
        displayRect: natural.displayRect,
        scale: scale,
        renderer: renderer
    ) { name in
        if let cached = rasterCache[name] { return cached }
        let rendered = try renderer.renderPDF(
            at: try source.pdfURL(named: name),
            scale: Double(deviceFrameRenderScale) * scale
        )
        rasterCache[name] = rendered
        return rendered
    }
    var composed = NaturalFrame(
        raster: placed.raster,
        frameSize: natural.frameSize,
        displayRect: natural.displayRect,
        bezelInset: natural.bezelInset,
        rotation: natural.rotation
    )
    composed.buttons = placed.buttons
    return composed
}

/// Puts the chrome's buttons around its case. A button Trail presses keeps its cap apart, as
/// artwork the client slides out under the pointer and swaps while held; the others are drawn into
/// the shell, slid out so they read. Caps behind the case show only where it is fully transparent.
private func placeButtons(
    _ buttons: [DeviceKitButton],
    aroundCase caseRaster: IOSDeviceFrameRaster,
    frameSize: ScreenPixelSize,
    displayRect: ScreenRect,
    scale: Double,
    renderer: any IOSDeviceFrameRendering,
    raster: (String) throws -> IOSDeviceFrameRaster
) throws -> (raster: IOSDeviceFrameRaster, buttons: [DeviceFrameButton]) {
    var behind: [IOSDeviceFrameNineSlicePiece] = []
    var over: [IOSDeviceFrameNineSlicePiece] = []
    var pressable: [DeviceFrameButton] = []
    for button in buttons {
        do {
            let cap = try raster(button.image)
            if let hardwareButton = button.button,
               let rest = try buttonDestination(
                   button: button, pixelSize: cap.pixelSize, frameSize: frameSize, scale: scale
               ),
               let hit = try buttonHitRect(
                   button: button,
                   pixelSize: cap.pixelSize,
                   frameSize: frameSize,
                   displayRect: displayRect,
                   scale: scale
               )
            {
                let revealed = try buttonDestination(
                    button: button, pixelSize: cap.pixelSize, frameSize: frameSize, scale: scale, rollover: true
                ) ?? rest
                pressable.append(DeviceFrameButton(
                    button: hardwareButton,
                    rect: hit,
                    artwork: try buttonArtwork(
                        button,
                        cap: cap,
                        rest: rest,
                        revealed: revealed,
                        caseRaster: caseRaster,
                        renderer: renderer,
                        raster: raster
                    )
                ))
                continue
            }
            guard let destination = try visibleButtonDestination(
                button: button, pixelSize: cap.pixelSize, frameSize: frameSize, scale: scale
            ) else {
                IOSDeviceFrameLog.runtime.debug(
                    "iOS DeviceKit button artwork falls outside its frame; image=\(button.image, privacy: .private)"
                )
                continue
            }
            let piece = IOSDeviceFrameNineSlicePiece(raster: cap, destinationRect: destination)
            if button.onTop { over.append(piece) } else { behind.append(piece) }
        } catch {
            IOSDeviceFrameLog.runtime.debug(
                "iOS DeviceKit optional button artwork failed; image=\(button.image, privacy: .private), error=\(error: error)"
            )
        }
    }
    let composed = behind.isEmpty && over.isEmpty
        ? caseRaster
        : try renderer.composeHeldBack(frameSize: frameSize, behind: behind, caseRaster: caseRaster, over: over)
    return (composed, pressable)
}

private func buttonArtwork(
    _ button: DeviceKitButton,
    cap: IOSDeviceFrameRaster,
    rest: ScreenRect,
    revealed: ScreenRect,
    caseRaster: IOSDeviceFrameRaster,
    renderer: any IOSDeviceFrameRendering,
    raster: (String) throws -> IOSDeviceFrameRaster
) throws -> DeviceFrameButtonArtwork {
    var pressed: DeviceFrameInlineImage?
    if let imageDown = button.imageDown {
        do {
            let down = try raster(imageDown)
            pressed = try DeviceFrameInlineImage(pixelSize: down.pixelSize, data: down.png)
        } catch {
            IOSDeviceFrameLog.runtime.debug(
                "iOS DeviceKit pressed button artwork failed; image=\(imageDown, privacy: .private), error=\(error: error)"
            )
        }
    }
    var artwork = DeviceFrameButtonArtwork(
        restRect: rest,
        revealedRect: revealed,
        image: try DeviceFrameInlineImage(pixelSize: cap.pixelSize, data: cap.png),
        pressedImage: pressed,
        well: nil
    )
    if !button.onTop {
        // Whole pixels, with room past the travel for the rim the client draws around the cap.
        let travel = artwork.travelRect
        let margin = Double(deviceFrameRenderScale * buttonWellMarginPoints)
        let minX = max(0, (travel.x - margin).rounded(.down))
        let minY = max(0, (travel.y - margin).rounded(.down))
        let maxX = min(Double(caseRaster.pixelSize.width), (travel.x + travel.width + margin).rounded(.up))
        let maxY = min(Double(caseRaster.pixelSize.height), (travel.y + travel.height + margin).rounded(.up))
        let wellRect = try ScreenRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        if let well = try renderer.transparentWell(of: caseRaster, in: wellRect) {
            artwork = DeviceFrameButtonArtwork(
                restRect: rest,
                revealedRect: revealed,
                image: artwork.image,
                pressedImage: pressed,
                well: DeviceFrameButtonWell(
                    rect: wellRect,
                    image: try DeviceFrameInlineImage(pixelSize: well.pixelSize, data: well.png)
                )
            )
        }
    }
    return artwork
}

/// Where the button is drawn. At DeviceKit's resting offset a button sticks out 1 pt past the
/// casing, so it reads as absent; the Simulator slides it to `rollover` under the pointer. A frame
/// is one still image, so the button sits at `rollover` for good: visibly there and pressable.
/// Falls back to the resting place when the revealed one leaves the frame.
private func visibleButtonDestination(
    button: DeviceKitButton,
    pixelSize: ScreenPixelSize,
    frameSize: ScreenPixelSize,
    scale: Double = 1
) throws -> ScreenRect? {
    if let revealed = try buttonDestination(
        button: button,
        pixelSize: pixelSize,
        frameSize: frameSize,
        scale: scale,
        rollover: true
    ) {
        return revealed
    }
    return try buttonDestination(button: button, pixelSize: pixelSize, frameSize: frameSize, scale: scale)
}

private func buttonDestination(
    button: DeviceKitButton,
    pixelSize: ScreenPixelSize,
    frameSize: ScreenPixelSize,
    scale: Double = 1,
    rollover: Bool = false
) throws -> ScreenRect? {
    let pointX = rollover ? (button.rolloverX ?? button.x) : button.x
    let pointY = rollover ? (button.rolloverY ?? button.y) : button.y
    let offsetX = Double(try signedArtworkPixels(pointX * scale))
    let offsetY = Double(try signedArtworkPixels(pointY * scale))
    let width = Double(pixelSize.width)
    let height = Double(pixelSize.height)
    let frameWidth = Double(frameSize.width)
    let frameHeight = Double(frameSize.height)
    let x: Double
    let y: Double

    switch button.anchor {
    case "left":
        x = offsetX
        y = offsetY
    case "right":
        x = frameWidth + offsetX - width
        y = offsetY
    case "top":
        x = alignedOffset(button.align, offset: offsetX, item: width, container: frameWidth)
        y = offsetY
    case "bottom":
        x = alignedOffset(button.align, offset: offsetX, item: width, container: frameWidth)
        y = frameHeight + offsetY - height
    default:
        return nil
    }
    guard x >= 0, y >= 0, x + width <= frameWidth, y + height <= frameHeight else {
        return nil
    }
    return try ScreenRect(x: x, y: y, width: width, height: height)
}

/// Where a person presses a button: its resting place joined with where the Simulator slides it
/// out under the pointer, kept inside the frame. Nil when neither fits.
private func buttonHitRect(
    button: DeviceKitButton,
    pixelSize: ScreenPixelSize,
    frameSize: ScreenPixelSize,
    displayRect: ScreenRect,
    scale: Double = 1
) throws -> ScreenRect? {
    let resting = try buttonDestination(button: button, pixelSize: pixelSize, frameSize: frameSize, scale: scale)
    let revealed = try buttonDestination(
        button: button,
        pixelSize: pixelSize,
        frameSize: frameSize,
        scale: scale,
        rollover: true
    )
    let rects = [resting, revealed].compactMap { $0 }
    guard let first = rects.first else { return nil }
    let minX = rects.map(\.x).min() ?? first.x
    let minY = rects.map(\.y).min() ?? first.y
    var maxX = rects.map { $0.x + $0.width }.max() ?? first.x + first.width
    var maxY = rects.map { $0.y + $0.height }.max() ?? first.y + first.height
    var clippedMinX = minX
    var clippedMinY = minY
    // Never over the screen: a press there belongs to the live surface. The button keeps only
    // the band between the frame's edge and the display, on its own side.
    switch button.anchor {
    case "left": maxX = min(maxX, displayRect.x)
    case "right": clippedMinX = max(clippedMinX, displayRect.x + displayRect.width)
    case "top": maxY = min(maxY, displayRect.y)
    case "bottom": clippedMinY = max(clippedMinY, displayRect.y + displayRect.height)
    default: return nil
    }
    guard maxX - clippedMinX >= 1, maxY - clippedMinY >= 1 else { return nil }
    return try ScreenRect(x: clippedMinX, y: clippedMinY, width: maxX - clippedMinX, height: maxY - clippedMinY)
}

private func alignedOffset(
    _ align: String,
    offset: Double,
    item: Double,
    container: Double
) -> Double {
    switch align {
    case "leading": offset
    case "trailing": container - item + offset
    default: (container - item) / 2 + offset
    }
}

private func derivedCornerRadii(
    source: DeviceKitFrameSource,
    bezelInset: Double
) throws -> DeviceFrameCornerRadii {
    let outerX = max(0, source.outerCornerRadiusX) * Double(deviceFrameRenderScale)
    let outerY = max(0, source.outerCornerRadiusY) * Double(deviceFrameRenderScale)
    let radius = max(0, min(outerX, outerY) - bezelInset)
    return try DeviceFrameCornerRadii(
        topLeft: radius,
        topRight: radius,
        bottomRight: radius,
        bottomLeft: radius
    )
}

/// Whether iPadOS has swapped the volume buttons' jobs with the device turned by `rotation`. It
/// gives the job by place, measured on a live iPad Pro 13-inch (M5): on a top or bottom edge the
/// right one raises, on a left or right edge the upper one. So the upright pair (volume-up above)
/// swaps held landscape left and upside down, not in portrait or landscape right.
private func volumeJobsSwapped(_ buttons: [DeviceKitButton], by rotation: IOSDeviceFrameRotation) -> Bool {
    guard let up = buttons.first(where: { $0.button == .volumeUp }),
          let down = buttons.first(where: { $0.button == .volumeDown }),
          up.anchor == down.anchor
    else {
        return false
    }
    let sideEdge = up.anchor == "left" || up.anchor == "right"
    return volumeJobsSwapped(
        onSideEdge: sideEdge,
        upAlong: up.positionAlongEdge,
        downAlong: down.positionAlongEdge,
        by: rotation
    )
}

/// `upAlong`/`downAlong`: each button's place along its upright edge, growing down a side edge or
/// rightward along a top or bottom one.
package func volumeJobsSwapped(
    onSideEdge: Bool,
    upAlong: Double,
    downAlong: Double,
    by rotation: IOSDeviceFrameRotation
) -> Bool {
    let along = upAlong - downAlong
    // From volume-down to volume-up, upright, then turned as the frame is (y grows down).
    var dx = onSideEdge ? 0 : along
    var dy = onSideEdge ? along : 0
    switch rotation {
    case .none: break
    case .clockwise: (dx, dy) = (-dy, dx)
    case .counterclockwise: (dx, dy) = (dy, -dx)
    case .upsideDown: (dx, dy) = (-dx, -dy)
    }
    return abs(dx) > abs(dy) ? dx < 0 : dy > 0
}

private extension DeviceKitButton {
    /// Its place along its edge, for ordering buttons of one edge (`buttonDestination`): a side
    /// edge measures from the top; a top or bottom edge from its `align` end.
    var positionAlongEdge: Double {
        if anchor == "left" || anchor == "right" { return y }
        switch align {
        case "trailing": return 1_000_000 + x
        case "center": return 500_000 + x
        default: return x
        }
    }
}

private func rotation(
    for geometry: ScreenGeometry,
    requiresQuarterTurn: Bool
) -> IOSDeviceFrameRotation {
    // A single display's shell follows the interface it holds; a turn the interface refused
    // (portrait-only apps, upside down on an iPhone) is the client's to show, from the physical
    // orientation, by turning shell and screen together.
    if let display = geometry.display, !display.isFoldable {
        switch display.contentRotation {
        case 1: return .clockwise
        case 2: return .upsideDown
        case 3: return .counterclockwise
        default: return .none
        }
    }
    if requiresQuarterTurn {
        switch geometry.devicePhysicalOrientation {
        case .landscapeLeft:
            return .counterclockwise
        case .landscapeRight:
            return .clockwise
        default:
            // The host geometry remains authoritative even before a physical-orientation
            // callback arrives. Pick a stable orientation until the next geometry epoch.
            return .clockwise
        }
    }
    return geometry.devicePhysicalOrientation == .portraitUpsideDown ? .upsideDown : .none
}

private func rotated(
    _ button: DeviceFrameButton,
    within frameSize: ScreenPixelSize,
    by rotation: IOSDeviceFrameRotation,
    renderer: any IOSDeviceFrameRendering
) throws -> DeviceFrameButton {
    let rect = try rotated(button.rect, within: frameSize, by: rotation)
    guard rotation != .none, let artwork = button.artwork else {
        return DeviceFrameButton(button: button.button, rect: rect, artwork: button.artwork)
    }
    func turned(_ image: DeviceFrameInlineImage) throws -> DeviceFrameInlineImage {
        let raster = try renderer.rotate(
            IOSDeviceFrameRaster(png: image.data, pixelSize: image.pixelSize),
            by: rotation
        )
        return try DeviceFrameInlineImage(pixelSize: raster.pixelSize, data: raster.png)
    }
    return DeviceFrameButton(
        button: button.button,
        rect: rect,
        artwork: DeviceFrameButtonArtwork(
            restRect: try rotated(artwork.restRect, within: frameSize, by: rotation),
            revealedRect: try rotated(artwork.revealedRect, within: frameSize, by: rotation),
            image: try turned(artwork.image),
            pressedImage: try artwork.pressedImage.map(turned),
            well: try artwork.well.map {
                DeviceFrameButtonWell(
                    rect: try rotated($0.rect, within: frameSize, by: rotation),
                    image: try turned($0.image)
                )
            }
        )
    )
}

private func rotated(
    _ rect: ScreenRect,
    within frameSize: ScreenPixelSize,
    by rotation: IOSDeviceFrameRotation
) throws -> ScreenRect {
    let frameWidth = Double(frameSize.width)
    let frameHeight = Double(frameSize.height)
    switch rotation {
    case .none:
        return rect
    case .clockwise:
        return try ScreenRect(
            x: frameHeight - rect.y - rect.height,
            y: rect.x,
            width: rect.height,
            height: rect.width
        )
    case .counterclockwise:
        return try ScreenRect(
            x: rect.y,
            y: frameWidth - rect.x - rect.width,
            width: rect.height,
            height: rect.width
        )
    case .upsideDown:
        return try ScreenRect(
            x: frameWidth - rect.x - rect.width,
            y: frameHeight - rect.y - rect.height,
            width: rect.width,
            height: rect.height
        )
    }
}

private func screenArtworkSize(_ geometry: ScreenGeometry) throws -> ScreenPixelSize {
    try pixelSize(
        width: geometry.viewportInScreenPoints.width * Double(deviceFrameRenderScale),
        height: geometry.viewportInScreenPoints.height * Double(deviceFrameRenderScale)
    )
}

private func artworkPixels(_ points: Double) throws -> Int {
    let value = points * Double(deviceFrameRenderScale)
    guard value.isFinite, value > 0, value <= Double(Int.max) else {
        throw IOSDeviceFrameResolutionError.invalidNineSlice
    }
    return Int(value.rounded(.toNearestOrAwayFromZero))
}

/// Padding may be zero (an iPad pads only two sides); a negative or non-finite one is a bad manifest.
private func paddingPixels(_ points: Double) throws -> Int {
    guard points == 0 else { return try artworkPixels(points) }
    return 0
}

private func signedArtworkPixels(_ points: Double) throws -> Int {
    let value = points * Double(deviceFrameRenderScale)
    guard value.isFinite,
          value >= Double(Int.min),
          value <= Double(Int.max)
    else {
        throw IOSDeviceFrameResolutionError.invalidNineSlice
    }
    return Int(value.rounded(.toNearestOrAwayFromZero))
}

private func pixelSize(width: Double, height: Double) throws -> ScreenPixelSize {
    guard width.isFinite, height.isFinite,
          width > 0, height > 0,
          width <= Double(Int.max), height <= Double(Int.max)
    else {
        throw IOSDeviceFrameResolutionError.rasterizationFailed
    }
    return try ScreenPixelSize(
        width: Int(width.rounded(.toNearestOrAwayFromZero)),
        height: Int(height.rounded(.toNearestOrAwayFromZero))
    )
}

private func rect(x: Int, y: Int, width: Int, height: Int) throws -> ScreenRect {
    try ScreenRect(x: Double(x), y: Double(y), width: Double(width), height: Double(height))
}

private func isSafePathComponent(_ value: String) -> Bool {
    !value.isEmpty
        && !value.contains("/")
        && !value.contains("\\")
        && value != "."
        && value != ".."
}

private func fnv1a(_ data: Data) -> String {
    var hash: UInt64 = 0xcbf29ce484222325
    for byte in data {
        hash ^= UInt64(byte)
        hash &*= 0x100000001b3
    }
    return String(hash, radix: 16)
}

private func onRenderQueue<Value: Sendable>(
    _ operation: @escaping @Sendable () throws -> Value
) async throws -> Value {
    try await withCheckedThrowingContinuation { continuation in
        deviceFrameRenderQueue.async {
            do {
                continuation.resume(returning: try operation())
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}

private func logUnavailable(deviceUDID: String, reason: String) {
    IOSDeviceFrameLog.runtime.debug(
        "iOS DeviceKit frame unavailable for \(deviceUDID, privacy: .id); reason=\(reason, privacy: .private)"
    )
}

/// A hardware button's HID usage, as the DeviceKit chrome declares it (`usagePage`, `usage`).
package struct IOSHardwareButtonUsage: Sendable, Hashable {
    package let page: UInt64
    package let code: UInt64

    package init(page: UInt64, code: UInt64) {
        self.page = page
        self.code = code
    }
}

package extension HardwareButton {
    /// DeviceKit's `inputs[].name` for this button. Camera Control has none: no chrome declares it.
    init?(deviceKitName: String) {
        switch deviceKitName {
        case "volume-up": self = .volumeUp
        case "volume-down": self = .volumeDown
        case "power": self = .power
        case "action": self = .action
        default: return nil
        }
    }
}

/// Only `button` inputs: a `switch` (the ringer) holds a position and a `crown` turns, neither is
/// a press. Home stays the Session's own `home` action.
private func hardwareButtonUsages(
    _ inputs: [DeviceKitChromeManifest.Button]
) -> [HardwareButton: IOSHardwareButtonUsage] {
    var usages: [HardwareButton: IOSHardwareButtonUsage] = [:]
    for input in inputs where input.type == "button" {
        guard let name = input.name,
              let button = HardwareButton(deviceKitName: name),
              let page = input.usagePage,
              let code = input.usage,
              page > 0, code > 0
        else { continue }
        usages[button] = IOSHardwareButtonUsage(page: page, code: code)
    }
    return usages
}
