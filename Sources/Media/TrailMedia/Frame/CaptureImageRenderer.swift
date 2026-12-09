import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// An image Capture's screen and how the device was at that instant: everything its framed
/// picture is drawn from.
public struct CaptureImageScene: Sendable {
    /// The screen upright, as the interface draws it.
    public let screen: CGImage
    /// Clockwise quarter turns that bring the panel's native buffer upright.
    public let contentRotation: Int
    /// The physical orientation (`DevicePhysicalOrientation` raw value), when known.
    public let holding: String?
    /// A foldable's lit panel; nil on a single-panel device.
    public let foldPanel: FoldPanel?
    /// A foldable's hinge reading.
    public let hingeAngle: Double?
    /// The 3D view a client drew of the device, exactly as drawn.
    public let view: FoldPose?
    /// The 3D model a foldable is drawn on; nil for a single-panel device, or a foldable without
    /// its own model (never drawn on another's).
    public let foldModel: FoldDeviceModel?

    public init(
        screen: CGImage,
        contentRotation: Int,
        holding: String?,
        foldPanel: FoldPanel?,
        hingeAngle: Double?,
        view: FoldPose?,
        foldModel: FoldDeviceModel?
    ) {
        self.screen = screen
        self.contentRotation = contentRotation
        self.holding = holding
        self.foldPanel = foldPanel
        self.hingeAngle = hingeAngle
        self.view = view
        self.foldModel = foldModel
    }
}

/// Draws an image Capture in its device frame: a single-panel device in its 2D shell, held the
/// way it was; a foldable as its 3D model, posed as it was seen. On the style's background, in its
/// proportion.
public enum CaptureImageRenderer {
    /// The 3D render's long side before it is placed on the canvas.
    public static let foldLongSide = 2_400

    /// A single-panel device in its 2D shell.
    public static func framed(_ scene: CaptureImageScene, shell: DeviceShell, style: CaptureStyle) -> CGImage? {
        let turns = ((scene.contentRotation % 4) + 4) % 4
        // The renderer draws the panel's native buffer and turns the device the way it was held.
        guard let native = rotated(scene.screen, counterclockwiseQuarterTurns: turns) else { return nil }
        let size = CGSize(width: native.width, height: native.height)
        guard let art = DeviceShellArt.render(shell: shell, displayPixels: size) else { return nil }
        let held = scene.holding.flatMap(VideoTimeline.turns) ?? 0
        let renderer = CaptureFrameRenderer(
            art: art,
            timeline: .still(heldQuarterTurns: held, uprightQuarterTurns: turns),
            style: style,
            durationNanoseconds: 0
        )
        return renderer.cgImage(screen: CIImage(cgImage: native), at: 0)
    }

    /// A foldable as its 3D model: the drawn view when there is one, else the pose its hinge, lit
    /// panel and hold rest in. `renderer` is shared (loading the model is the costly part).
    @MainActor
    public static func framedFold(
        _ scene: CaptureImageScene,
        renderer: FoldSceneRenderer,
        style: CaptureStyle
    ) async -> CGImage? {
        let panel = scene.foldPanel ?? .inner
        let pose = scene.view ?? {
            var poser = FoldVideoExporter.Poser(timeline: .still(
                panel: panel,
                contentRotation: scene.contentRotation,
                holding: scene.holding,
                hingeAngle: scene.hingeAngle
            ))
            return poser.pose(at: 0)
        }()
        renderer.apply(pose)
        renderer.blank(.inner)
        renderer.blank(.cover)
        guard let buffer = pixelBuffer(scene.screen) else { return nil }
        renderer.show(
            buffer,
            on: panel,
            // The screenshot is upright on every device: its reported turn brings it to the panel.
            rotation: FoldPresentation.textureRotation(
                panel: panel,
                contentRotation: ScreenContentRotation(rawValue: ((scene.contentRotation % 4) + 4) % 4) ?? .none,
                device: renderer.model.device
            )
        )
        do {
            guard let device = try await renderer.image(side: foldLongSide, padding: 0) else { return nil }
            return place(device, style: style)
        } catch {
            MediaLog.render.debug("Capture 3D image not drawn error=\(error: error)")
            return nil
        }
    }

    /// `device` (transparent around it) centered on the style's background, in its proportion,
    /// with its room on each side.
    public static func place(_ device: CGImage, style: CaptureStyle) -> CGImage? {
        let inner = CGSize(width: Double(device.width), height: Double(device.height))
        var canvas = CGSize(width: inner.width / (1 - 2 * style.padding), height: inner.height / (1 - 2 * style.padding))
        let ratio = style.aspect.ratio
        canvas = canvas.width / canvas.height < ratio
            ? CGSize(width: canvas.height * ratio, height: canvas.height)
            : CGSize(width: canvas.width, height: canvas.width / ratio)
        let cap = min(1, CaptureFrameRenderer.maximumLongSide / max(canvas.width, canvas.height))
        let size = CGSize(width: (canvas.width * cap).rounded(), height: (canvas.height * cap).rounded())
        guard let context = CGContext(
            data: nil,
            width: Int(size.width),
            height: Int(size.height),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        if case let .color(color) = style.background {
            context.setFillColor(CGColor(srgbRed: color.red, green: color.green, blue: color.blue, alpha: 1))
            context.fill(CGRect(origin: .zero, size: size))
        }
        context.interpolationQuality = .high
        let drawn = CGSize(width: inner.width * cap, height: inner.height * cap)
        context.draw(device, in: CGRect(
            x: (size.width - drawn.width) / 2,
            y: (size.height - drawn.height) / 2,
            width: drawn.width,
            height: drawn.height
        ))
        return context.makeImage()
    }

    public static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    public static func image(png: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// `image` turned `turns` quarter turns counterclockwise on screen.
    static func rotated(_ image: CGImage, counterclockwiseQuarterTurns turns: Int) -> CGImage? {
        guard turns % 4 != 0 else { return image }
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let size = turns % 2 == 1 ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
        guard let context = CGContext(
            data: nil,
            width: Int(size.width),
            height: Int(size.height),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.translateBy(x: size.width / 2, y: size.height / 2)
        context.rotate(by: CGFloat(turns) * .pi / 2)
        context.draw(image, in: CGRect(x: -width / 2, y: -height / 2, width: width, height: height))
        return context.makeImage()
    }

    private static func pixelBuffer(_ image: CGImage) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault,
            image.width,
            image.height,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary,
            &buffer
        ) == kCVReturnSuccess, let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return buffer
    }
}

/// Each 3D model loaded once and shared, one drawing at a time: every image and preview of a
/// foldable poses its model's renderer in turn.
@MainActor
public enum SharedFoldRenderer {
    private static var loading: [FoldDeviceModel: Task<FoldSceneRenderer?, Never>] = [:]
    private static var queue: Task<Void, Never>?

    /// Runs `body` with `model`'s renderer once the drawings before it finished; nil without
    /// the model on this Mac.
    public static func with<T: Sendable>(
        _ model: FoldDeviceModel,
        _ body: @MainActor @escaping (FoldSceneRenderer) async -> T?
    ) async -> T? {
        let previous = queue
        let turn = Task<T?, Never> { @MainActor in
            await previous?.value
            guard let renderer = await renderer(model) else { return nil }
            // The renderer outlives an appearance switch: every drawing takes the Mac's finish now.
            let wanted = FoldShellColor.drawingDefault
            if renderer.model.shell != wanted {
                do {
                    try await renderer.model.applyFinish(wanted)
                } catch {
                    MediaLog.render.debug(
                        "Fold capture keeps its finish device=\(model, privacy: .public) wanted=\(wanted, privacy: .private) error=\(error: error)"
                    )
                }
            }
            return await body(renderer)
        }
        queue = Task { @MainActor in _ = await turn.value }
        return await turn.value
    }

    private static func renderer(_ model: FoldDeviceModel) async -> FoldSceneRenderer? {
        if loading[model] == nil {
            loading[model] = Task { @MainActor in
                do {
                    guard let loaded = try await model.load(shell: .drawingDefault) else {
                        MediaLog.render.debug("Fold model unavailable device=\(model, privacy: .public)")
                        return nil
                    }
                    return try await FoldSceneRenderer(model: loaded)
                } catch {
                    MediaLog.render.error(
                        "Fold model not loaded device=\(model, privacy: .public) error=\(error: error)"
                    )
                    return nil
                }
            }
        }
        let renderer = await loading[model]?.value
        // A missing model is not kept: an Android fold's art can arrive while this process runs
        // (the daemon downloads it when the device frame is resolved), so the next call tries again.
        if renderer == nil { loading[model] = nil }
        return renderer
    }
}
