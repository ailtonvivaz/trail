#if canImport(CTrailCairo)
import CTrailCairo
import Foundation
import TrailLogging

/// Why a framed picture could not be drawn off the Mac.
public enum CaptureFrameDrawingFailure: Error, Equatable {
    /// cairo is not on this host (libcairo.so.2), with the loader's reason.
    case cairoUnavailable(String)
    /// An image (the screen, a shell layer) cairo could not read.
    case unreadableImage
    case notDrawn
}

/// libcairo.so.2, loaded once for the process.
enum CairoLibrary {
    /// Written once, then only read: the table of C function pointers never changes.
    nonisolated(unsafe) private static let loaded: Result<UnsafePointer<TrailCairoAPI>, CaptureFrameDrawingFailure> = {
        var error = [CChar](repeating: 0, count: 512)
        guard let api = trail_cairo_load(&error, error.count) else {
            let reason = String(decoding: error.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            CaptureFrameLog.render.debug("cairo unavailable", ["reason": .private(reason)])
            return .failure(.cairoUnavailable(reason))
        }
        return .success(api)
    }()

    static func api() throws(CaptureFrameDrawingFailure) -> TrailCairoAPI {
        try loaded.get().pointee
    }
}

/// An ARGB32 (premultiplied) cairo image surface, destroyed with its owner.
package final class CairoSurface {
    let api: TrailCairoAPI
    let pointer: OpaquePointer
    package let width: Int
    package let height: Int

    private init(api: TrailCairoAPI, pointer: OpaquePointer) {
        self.api = api
        self.pointer = pointer
        width = Int(api.cairo_image_surface_get_width(pointer))
        height = Int(api.cairo_image_surface_get_height(pointer))
    }

    deinit {
        api.cairo_surface_destroy(pointer)
    }

    /// A transparent surface.
    package static func make(width: Int, height: Int) throws(CaptureFrameDrawingFailure) -> CairoSurface {
        let api = try CairoLibrary.api()
        guard width > 0, height > 0, let pointer = api.cairo_image_surface_create(
            TRAIL_CAIRO_FORMAT_ARGB32, Int32(width), Int32(height)
        ) else { throw .notDrawn }
        let surface = CairoSurface(api: api, pointer: pointer)
        guard api.cairo_surface_status(pointer) == TRAIL_CAIRO_STATUS_SUCCESS else { throw .notDrawn }
        return surface
    }

    /// A PNG or WebP image (frame art comes as either; the file name does not say which).
    static func make(png: Data) throws(CaptureFrameDrawingFailure) -> CairoSurface {
        let api = try CairoLibrary.api()
        if png.count > 12, png.prefix(4) == Data("RIFF".utf8), png[png.startIndex + 8 ..< png.startIndex + 12] == Data("WEBP".utf8) {
            return try make(webp: png, api: api)
        }
        let made: OpaquePointer? = withUnsafePointer(to: api) { table in
            png.withUnsafeBytes { bytes in
                guard let base = bytes.bindMemory(to: UInt8.self).baseAddress else { return nil }
                return trail_cairo_surface_from_png(table, base, bytes.count)
            }
        }
        guard let made else { throw .unreadableImage }
        let surface = CairoSurface(api: api, pointer: made)
        // A PNG cairo cannot read still yields a surface, in an error state.
        guard api.cairo_surface_status(made) == TRAIL_CAIRO_STATUS_SUCCESS, surface.width > 0 else {
            throw .unreadableImage
        }
        return surface
    }

    private static func make(webp: Data, api: TrailCairoAPI) throws(CaptureFrameDrawingFailure) -> CairoSurface {
        var error = [CChar](repeating: 0, count: 256)
        let made: OpaquePointer? = withUnsafePointer(to: api) { table in
            webp.withUnsafeBytes { bytes in
                guard let base = bytes.bindMemory(to: UInt8.self).baseAddress else { return nil }
                return trail_cairo_surface_from_webp(table, base, bytes.count, &error, error.count)
            }
        }
        guard let made else {
            let reason = String(decoding: error.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            CaptureFrameLog.render.debug("WebP image not decoded", ["reason": .private(reason)])
            throw .unreadableImage
        }
        return CairoSurface(api: api, pointer: made)
    }

    func png() throws(CaptureFrameDrawingFailure) -> Data {
        var bytes: UnsafeMutablePointer<UInt8>?
        var length = 0
        let status = withUnsafePointer(to: api) { table in
            trail_cairo_surface_to_png(table, pointer, &bytes, &length)
        }
        guard status == 0, let bytes else { throw .notDrawn }
        defer { trail_cairo_free(bytes) }
        return Data(bytes: bytes, count: length)
    }

    /// The pixels, BGRA premultiplied (cairo's ARGB32 on a little-endian host), `stride` bytes a row:
    /// written by `body` (a decoder's converter) and handed back to cairo.
    package func writePixels(_ body: (UnsafeMutablePointer<UInt8>, Int) throws -> Void) throws {
        api.cairo_surface_flush(pointer)
        guard let data = api.cairo_image_surface_get_data(pointer) else { throw CaptureFrameDrawingFailure.notDrawn }
        try body(data, Int(api.cairo_image_surface_get_stride(pointer)))
        api.cairo_surface_mark_dirty(pointer)
    }

    /// The pixels to read (an encoder's converter), as `writePixels` lays them out.
    package func readPixels<T>(_ body: (UnsafePointer<UInt8>, Int) throws -> T) throws -> T {
        api.cairo_surface_flush(pointer)
        guard let data = api.cairo_image_surface_get_data(pointer) else { throw CaptureFrameDrawingFailure.notDrawn }
        return try body(UnsafePointer(data), Int(api.cairo_image_surface_get_stride(pointer)))
    }

    /// Draws into the surface through a fresh context.
    func draw(_ body: (CairoContext) -> Void) throws(CaptureFrameDrawingFailure) {
        guard let cr = api.cairo_create(pointer) else { throw .notDrawn }
        defer { api.cairo_destroy(cr) }
        body(CairoContext(api: api, cr: cr))
        guard api.cairo_status(cr) == TRAIL_CAIRO_STATUS_SUCCESS else { throw .notDrawn }
    }
}

/// A cairo context: user space is y down, in pixels, as CoreGraphics' with the flip applied.
struct CairoContext {
    let api: TrailCairoAPI
    let cr: OpaquePointer

    func saved(_ body: () -> Void) {
        api.cairo_save(cr)
        body()
        api.cairo_restore(cr)
    }

    func fill(_ rect: CGRect, red: Double, green: Double, blue: Double, alpha: Double = 1) {
        api.cairo_set_source_rgba(cr, red, green, blue, alpha)
        api.cairo_rectangle(cr, rect.minX, rect.minY, rect.width, rect.height)
        api.cairo_fill(cr)
    }

    /// `image`'s `source` part (its pixels) stretched into `destination`, smoothly.
    func draw(_ image: CairoSurface, from source: CGRect? = nil, in destination: CGRect) {
        let source = source ?? CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard source.width > 0, source.height > 0, destination.width > 0, destination.height > 0 else { return }
        saved {
            api.cairo_rectangle(cr, destination.minX, destination.minY, destination.width, destination.height)
            api.cairo_clip(cr)
            api.cairo_translate(cr, destination.minX, destination.minY)
            api.cairo_scale(cr, destination.width / source.width, destination.height / source.height)
            api.cairo_set_source_surface(cr, image.pointer, -source.minX, -source.minY)
            if let pattern = api.cairo_get_source(cr) {
                api.cairo_pattern_set_filter(pattern, TRAIL_CAIRO_FILTER_GOOD)
                // The edge pixels repeat instead of fading into transparency at the clip.
                api.cairo_pattern_set_extend(pattern, TRAIL_CAIRO_EXTEND_PAD)
            }
            api.cairo_paint(cr)
        }
    }

    func set(operator value: cairo_operator_t) {
        api.cairo_set_operator(cr, value)
    }

    /// A rectangle with continuous (Apple-style) corners, `radii` top-left, top-right, bottom-right,
    /// bottom-left. The corner curve is the published iOS 7 approximation: it starts 1.528 radii
    /// from the corner, as SwiftUI's `.continuous` style does, and falls back to a circular arc when
    /// a side is too short for it.
    func addContinuousRoundedRect(_ rect: CGRect, radii: [Double]) {
        let r = radii.count == 4 ? radii : [0, 0, 0, 0]
        api.cairo_new_path(cr)
        let limit = min(rect.width, rect.height) / 2
        // Each corner: its point, then the unit directions along the side it leaves and the one it enters.
        let corners: [(CGPoint, CGPoint, CGPoint, Double)] = [
            (CGPoint(x: rect.maxX, y: rect.minY), CGPoint(x: 1, y: 0), CGPoint(x: 0, y: 1), r[1]),
            (CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: 0, y: 1), CGPoint(x: -1, y: 0), r[2]),
            (CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: -1, y: 0), CGPoint(x: 0, y: -1), r[3]),
            (CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: 0, y: -1), CGPoint(x: 1, y: 0), r[0]),
        ]
        var started = false
        for (corner, incoming, outgoing, radius) in corners {
            // A point at `a` back along the incoming side and `b` along the outgoing one.
            func at(_ a: Double, _ b: Double) -> (Double, Double) {
                (corner.x - incoming.x * a + outgoing.x * b, corner.y - incoming.y * a + outgoing.y * b)
            }
            let radius = max(0, radius)
            if radius == 0 {
                let p = at(0, 0)
                started ? api.cairo_line_to(cr, p.0, p.1) : api.cairo_move_to(cr, p.0, p.1)
                started = true
            } else if radius * 1.52866483 <= limit {
                let s = radius
                let p0 = at(1.52866483 * s, 0)
                started ? api.cairo_line_to(cr, p0.0, p0.1) : api.cairo_move_to(cr, p0.0, p0.1)
                started = true
                let c1 = at(1.08849323 * s, 0), c2 = at(0.86840689 * s, 0), p1 = at(0.66993427 * s, 0.06549600 * s)
                api.cairo_curve_to(cr, c1.0, c1.1, c2.0, c2.1, p1.0, p1.1)
                let p2 = at(0.63149399 * s, 0.07491100 * s)
                api.cairo_line_to(cr, p2.0, p2.1)
                let c3 = at(0.37282392 * s, 0.16905899 * s), c4 = at(0.16905899 * s, 0.37282392 * s)
                let p3 = at(0.07491100 * s, 0.63149399 * s)
                api.cairo_curve_to(cr, c3.0, c3.1, c4.0, c4.1, p3.0, p3.1)
                let p4 = at(0.06549600 * s, 0.66993427 * s)
                api.cairo_line_to(cr, p4.0, p4.1)
                let c5 = at(0, 0.86840689 * s), c6 = at(0, 1.08849323 * s), p5 = at(0, 1.52866483 * s)
                api.cairo_curve_to(cr, c5.0, c5.1, c6.0, c6.1, p5.0, p5.1)
            } else {
                let s = min(radius, limit)
                // Circular: a quarter arc as one cubic (k = 0.5523).
                let p0 = at(s, 0)
                started ? api.cairo_line_to(cr, p0.0, p0.1) : api.cairo_move_to(cr, p0.0, p0.1)
                started = true
                let c1 = at(s * (1 - 0.5523), 0), c2 = at(0, s * (1 - 0.5523)), p1 = at(0, s)
                api.cairo_curve_to(cr, c1.0, c1.1, c2.0, c2.1, p1.0, p1.1)
            }
        }
        api.cairo_close_path(cr)
    }

    func clip() {
        api.cairo_clip(cr)
    }
}

/// The device's shell in its own portrait (the panel's native buffer layout), as pixels: what is
/// drawn under the screen, the screen's opening (its alpha), and what is drawn over it. Drawn once
/// per export from the shell artwork, as `DeviceShellArt` on the Mac.
package struct CaptureFrameCairoArt {
    let size: CGSize
    /// The screen's opening, top-left origin.
    let displayRect: CGRect
    let under: CairoSurface
    let opening: CairoSurface
    let over: CairoSurface

    /// `displayPixels`: the native buffer's size, so the screen keeps its own resolution.
    package static func render(shell: DeviceShell, displayPixels: CGSize) throws(CaptureFrameDrawingFailure) -> CaptureFrameCairoArt {
        let turns = ((shell.quarterTurns % 4) + 4) % 4
        let (nativeSize, nativeDisplay) = CaptureFrameGeometry.native(size: shell.frameSize, rect: shell.displayRect, undoing: turns)
        guard nativeDisplay.width > 0, shell.frameSize.width > 0, shell.frameSize.height > 0 else { throw .notDrawn }
        let scale = displayPixels.width / nativeDisplay.width
        let width = Int((shell.frameSize.width * scale).rounded())
        let height = Int((shell.frameSize.height * scale).rounded())
        var images: [DeviceShell.Layer: CairoSurface] = [:]
        for layer in shell.layers where images[layer] == nil {
            do {
                images[layer] = try CairoSurface.make(png: layer.data)
            } catch {
                CaptureFrameLog.render.debug("Shell layer image unreadable", ["role": .private(layer.role.rawValue)])
            }
        }
        func scaled(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale)
        }
        func layered(_ role: DeviceShell.Role) throws(CaptureFrameDrawingFailure) -> CairoSurface {
            let surface = try CairoSurface.make(width: width, height: height)
            try surface.draw { context in
                for layer in shell.layers where layer.role == role {
                    guard let image = images[layer] else { continue }
                    let full = CGRect(x: 0, y: 0, width: image.width, height: image.height)
                    let source = layer.sourceRect.integral.intersection(full)
                    guard !source.isEmpty else { continue }
                    context.draw(image, from: source, in: scaled(layer.destinationRect))
                }
            }
            return surface
        }
        let under = try layered(.underlay)
        let over = try layered(.overlay)
        let opening = try CairoSurface.make(width: width, height: height)
        try opening.draw { context in
            // The screen's rounded shape, cut by the shell's display masks (shown where a visible
            // mask is, hidden where an occluding one is), as the mirror masks the video.
            let display = scaled(shell.displayRect)
            let radii = (shell.cornerRadii.count == 4 ? shell.cornerRadii : [0, 0, 0, 0]).map { Double($0) * scale }
            context.addContinuousRoundedRect(display, radii: radii)
            context.clip()
            let masks = shell.layers.filter { $0.role == .mask }
            let visible = masks.filter(\.maskShowsScreen)
            if visible.isEmpty {
                context.fill(display, red: 1, green: 1, blue: 1)
            } else {
                for layer in visible {
                    guard let image = images[layer] else { continue }
                    context.draw(image, from: layer.sourceRect.integral, in: scaled(layer.destinationRect))
                }
            }
            context.set(operator: TRAIL_CAIRO_OPERATOR_DEST_OUT)
            for layer in masks where !layer.maskShowsScreen {
                guard let image = images[layer] else { continue }
                context.draw(image, from: layer.sourceRect.integral, in: scaled(layer.destinationRect))
            }
        }
        return try CaptureFrameCairoArt(
            size: CGSize(width: nativeSize.width * scale, height: nativeSize.height * scale),
            displayRect: CGRect(
                x: nativeDisplay.minX * scale,
                y: nativeDisplay.minY * scale,
                width: nativeDisplay.width * scale,
                height: nativeDisplay.height * scale
            ),
            under: rotated(under, counterclockwise: turns),
            opening: rotated(opening, counterclockwise: turns),
            over: rotated(over, counterclockwise: turns)
        )
    }

    /// `image` turned `turns` quarter turns counterclockwise on screen.
    static func rotated(_ image: CairoSurface, counterclockwise turns: Int) throws(CaptureFrameDrawingFailure) -> CairoSurface {
        let turns = ((turns % 4) + 4) % 4
        guard turns != 0 else { return image }
        let width = Double(image.width), height = Double(image.height)
        let size = turns % 2 == 1 ? (height, width) : (width, height)
        let rotated = try CairoSurface.make(width: Int(size.0), height: Int(size.1))
        try rotated.draw { context in
            context.api.cairo_translate(context.cr, size.0 / 2, size.1 / 2)
            // Counterclockwise on screen is a negative angle with y down.
            context.api.cairo_rotate(context.cr, -Double(turns) * .pi / 2)
            context.draw(image, in: CGRect(x: -width / 2, y: -height / 2, width: width, height: height))
        }
        return rotated
    }
}

/// Draws one picture of a framed Capture with cairo: the raw panel inside the shell's opening, the
/// whole device turned the way it was held, on the chosen background. `CaptureFrameRenderer` on the
/// Mac; both measure with `CaptureFrameGeometry`.
package struct CaptureFrameCairoRenderer {
    package let canvas: CGSize
    private let art: CaptureFrameCairoArt
    private let timeline: CaptureTimeline
    private let style: CaptureStyle

    /// cairo's filter for the device scaled onto the canvas: BEST for a still, GOOD for a video's
    /// pictures (BEST costs several times more per picture, with no difference in motion).
    private let filter: cairo_filter_t

    package init(
        art: CaptureFrameCairoArt,
        timeline: CaptureTimeline,
        style: CaptureStyle,
        durationNanoseconds: UInt64,
        forVideo: Bool = false
    ) {
        filter = forVideo ? TRAIL_CAIRO_FILTER_GOOD : TRAIL_CAIRO_FILTER_BEST
        self.art = art
        self.timeline = timeline
        self.style = style
        canvas = CaptureFrameGeometry.canvasSize(
            deviceSize: art.size,
            holds: timeline.holds,
            style: style,
            durationNanoseconds: durationNanoseconds
        )
    }

    /// The picture at `t` (nanoseconds from the video's start). `screen` is the raw panel as decoded
    /// (native buffer layout); nil draws the opening black.
    package func image(screen: CairoSurface?, at t: UInt64) throws(CaptureFrameDrawingFailure) -> CairoSurface {
        let device = try CairoSurface.make(width: Int(art.size.width.rounded()), height: Int(art.size.height.rounded()))
        try device.draw { context in
            let api = context.api, cr = context.cr
            context.draw(art.under, in: CGRect(origin: .zero, size: art.size))
            api.cairo_push_group(cr)
            if let screen {
                context.draw(screen, in: art.displayRect)
            } else {
                context.fill(art.displayRect, red: 0, green: 0, blue: 0)
            }
            if style.showsTouches {
                drawTouches(at: t, into: context)
            }
            api.cairo_pop_group_to_source(cr)
            api.cairo_mask_surface(cr, art.opening.pointer, 0, 0)
            context.draw(art.over, in: CGRect(origin: .zero, size: art.size))
        }
        let picture = try CairoSurface.make(width: Int(canvas.width), height: Int(canvas.height))
        try picture.draw { context in
            let api = context.api, cr = context.cr
            if case let .color(color) = style.background {
                context.fill(CGRect(origin: .zero, size: canvas), red: color.red, green: color.green, blue: color.blue)
            }
            let angle = CaptureHold.angle(timeline.holds, at: t) * .pi / 180
            let fit = CaptureFrameGeometry.fit(deviceSize: art.size, angle: angle, canvas: canvas, padding: style.padding)
            // Turned about its center; clockwise on screen is a positive angle with y down.
            api.cairo_translate(cr, canvas.width / 2, canvas.height / 2)
            api.cairo_rotate(cr, angle)
            api.cairo_scale(cr, fit, fit)
            api.cairo_translate(cr, -art.size.width / 2, -art.size.height / 2)
            api.cairo_set_source_surface(cr, device.pointer, 0, 0)
            if let pattern = api.cairo_get_source(cr) {
                api.cairo_pattern_set_filter(pattern, filter)
            }
            api.cairo_paint(cr)
        }
        return picture
    }

    /// The touches under way at `t` over the screen, in the panel's native layout, as the mirror
    /// showed them (`TouchTrail`, the same drawing as the Mac's).
    private func drawTouches(at t: UInt64, into context: CairoContext) {
        let touches = TouchTrail.moments(of: timeline.actions, at: t) { timeline.uprightQuarterTurns(at: $0) }
        guard !touches.isEmpty else { return }
        let display = art.displayRect
        let canvas = CairoTouchCanvas(context: context)
        let accent = CairoTouchCanvas.Color(red: style.touchColor.red, green: style.touchColor.green, blue: style.touchColor.blue, alpha: 1)
        for touch in touches {
            touch.trail.draw(on: canvas, at: touch.time, color: accent) { point in
                let native = touch.place(point, width: display.width, height: display.height)
                return CGPoint(x: display.minX + native.x, y: display.minY + native.y)
            }
        }
    }
}

/// A touch drawn with cairo (`TouchCanvas`).
struct CairoTouchCanvas: TouchCanvas {
    struct Color {
        let red: Double
        let green: Double
        let blue: Double
        let alpha: Double
    }

    let context: CairoContext

    func color(_ base: Color, alpha: Double) -> Color {
        Color(red: base.red, green: base.green, blue: base.blue, alpha: base.alpha * alpha)
    }

    func gray(_ white: Double, alpha: Double) -> Color {
        Color(red: white, green: white, blue: white, alpha: alpha)
    }

    func saveState() {
        context.api.cairo_save(context.cr)
    }

    func restoreState() {
        context.api.cairo_restore(context.cr)
    }

    /// The touch's transform is a rotation (a reflection at most) with a translation, so it is
    /// applied as cairo's translate, rotate and scale.
    func concatenate(a: Double, b: Double, c: Double, d: Double, tx: Double, ty: Double) {
        let api = context.api, cr = context.cr
        api.cairo_translate(cr, tx, ty)
        api.cairo_rotate(cr, atan2(b, a))
        let scaleX = (a * a + b * b).squareRoot()
        let determinant = a * d - b * c
        api.cairo_scale(cr, scaleX, scaleX > 0 ? determinant / scaleX : 1)
    }

    func fillEllipse(in rect: CGRect, color: Color) {
        addEllipse(rect)
        set(color)
        context.api.cairo_fill(context.cr)
    }

    func strokeEllipse(in rect: CGRect, color: Color, lineWidth: Double) {
        addEllipse(rect)
        set(color)
        context.api.cairo_set_line_width(context.cr, lineWidth)
        context.api.cairo_stroke(context.cr)
    }

    /// cairo has no blurred shadow: a few wider, fainter strokes under the line stand in for it.
    func strokeEllipse(in rect: CGRect, color: Color, lineWidth: Double, shadowBlur: Double, shadowColor: Color) {
        for step in stride(from: 3, through: 1, by: -1) {
            strokeEllipse(
                in: rect,
                color: self.color(shadowColor, alpha: 1 / 3),
                lineWidth: lineWidth + shadowBlur * Double(step) * 2 / 3
            )
        }
        strokeEllipse(in: rect, color: color, lineWidth: lineWidth)
    }

    func fillPolygons(_ polygons: [[CGPoint]], color: Color) {
        let api = context.api, cr = context.cr
        api.cairo_new_path(cr)
        for polygon in polygons {
            guard let first = polygon.first else { continue }
            api.cairo_move_to(cr, first.x, first.y)
            for point in polygon.dropFirst() {
                api.cairo_line_to(cr, point.x, point.y)
            }
            api.cairo_close_path(cr)
        }
        set(color)
        api.cairo_fill(cr)
    }

    private func set(_ color: Color) {
        context.api.cairo_set_source_rgba(context.cr, color.red, color.green, color.blue, color.alpha)
    }

    private func addEllipse(_ rect: CGRect) {
        let api = context.api, cr = context.cr
        api.cairo_new_path(cr)
        guard rect.width > 0, rect.height > 0 else { return }
        // The path keeps the shape it was laid with; restoring the scale keeps the line width even.
        api.cairo_save(cr)
        api.cairo_translate(cr, rect.midX, rect.midY)
        api.cairo_scale(cr, rect.width / 2, rect.height / 2)
        api.cairo_arc(cr, 0, 0, 1, 0, 2 * .pi)
        api.cairo_restore(cr)
    }
}

/// Framed pictures of a Capture drawn with cairo, for hosts without CoreImage (Linux).
public enum CaptureFrameCairo {
    /// Whether this host can draw framed pictures (libcairo.so.2 loads).
    public static var isAvailable: Bool {
        do {
            _ = try CairoLibrary.api()
            return true
        } catch {
            return false
        }
    }

    /// An image Capture in its 2D device frame, as PNG: `screenPNG` upright as the interface draws
    /// it, `contentRotation` the clockwise quarter turns that bring the panel's native buffer upright,
    /// `holding` the physical orientation it was taken in.
    public static func framedImage(
        screenPNG: Data,
        contentRotation: Int,
        holding: String?,
        shell: DeviceShell,
        style: CaptureStyle
    ) throws(CaptureFrameDrawingFailure) -> (png: Data, width: Int, height: Int) {
        let turns = ((contentRotation % 4) + 4) % 4
        // The renderer draws the panel's native buffer and turns the device the way it was held.
        let native = try CaptureFrameCairoArt.rotated(try CairoSurface.make(png: screenPNG), counterclockwise: turns)
        let art = try CaptureFrameCairoArt.render(
            shell: shell,
            displayPixels: CGSize(width: native.width, height: native.height)
        )
        let held = holding.flatMap(CaptureHold.turns) ?? 0
        let renderer = CaptureFrameCairoRenderer(
            art: art,
            timeline: CaptureTimeline(holds: [CaptureHold(t: 0, turns: held)], uprights: [], actions: []),
            style: style,
            durationNanoseconds: 0
        )
        let picture = try renderer.image(screen: native, at: 0)
        return (try picture.png(), picture.width, picture.height)
    }

    /// A drawn device (PNG, transparent around it) centered on the style's background, in its
    /// proportion, with its room on each side.
    public static func placed(devicePNG: Data, style: CaptureStyle) throws(CaptureFrameDrawingFailure) -> (png: Data, width: Int, height: Int) {
        let device = try CairoSurface.make(png: devicePNG)
        let placement = CaptureFrameGeometry.placed(
            deviceSize: CGSize(width: device.width, height: device.height),
            style: style
        )
        let picture = try CairoSurface.make(width: Int(placement.canvas.width), height: Int(placement.canvas.height))
        try picture.draw { context in
            if case let .color(color) = style.background {
                context.fill(CGRect(origin: .zero, size: placement.canvas), red: color.red, green: color.green, blue: color.blue)
            }
            context.draw(device, in: placement.device)
        }
        return (try picture.png(), picture.width, picture.height)
    }
}
#endif
