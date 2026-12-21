#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif
import CoreGraphics
import CoreVideo
import Foundation
import Metal
import MetalPerformanceShaders

public enum FoldScreenTextureWriterError: Error, Equatable, Sendable {
    case metalUnavailable
    case pipeline(String)
    case textureCache(CVReturn)
    case pixelBufferTexture(CVReturn)
}

/// Turns an upright stream frame onto a panel's texture on the GPU: one compute pass samples
/// the decoded frame (zero-copy through its IOSurface) and writes it rotated into the texture
/// the model's screen material reads.
@MainActor
public final class FoldScreenTextureWriter {
    private let pipeline: MTLComputePipelineState
    private let textureCache: CVMetalTextureCache
    private let device: MTLDevice
    /// The blurred frame, upright, reused while the frame size holds.
    private var blurTarget: MTLTexture?
    /// The touches drawn over the frame (`TouchTrail`), at half its pixels, reused while the
    /// frame size holds; a clear pixel stands in when there are none.
    private var touchLayer: MTLTexture?
    private var clearTouchLayer: MTLTexture?
    /// The share of the frame's pixels the touches are drawn at, as the 2D export draws them.
    private static let touchScale = 0.5

    public init(device: MTLDevice) throws {
        self.device = device
        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: Self.source, options: nil)
        } catch {
            throw FoldScreenTextureWriterError.pipeline(String(describing: error))
        }
        guard let function = library.makeFunction(name: "foldScreenWrite") else {
            throw FoldScreenTextureWriterError.pipeline("foldScreenWrite missing")
        }
        do {
            pipeline = try device.makeComputePipelineState(function: function)
        } catch {
            throw FoldScreenTextureWriterError.pipeline(String(describing: error))
        }
        var cache: CVMetalTextureCache?
        let status = CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        guard status == kCVReturnSuccess, let cache else {
            throw FoldScreenTextureWriterError.textureCache(status)
        }
        textureCache = cache
    }

    /// Encodes the write of `pixelBuffer` (BGRA, upright) turned by `rotation` into `target`.
    /// `touches` are drawn over it in `touchColor` (the accent color when nil). A picture that is
    /// the upright frame turned half way (`pictureIsHalfTurned`, an iOS panel's native buffer
    /// under an upside-down interface) is sampled turned back; the touches and highlights, in
    /// upright coordinates, are not.
    /// The returned CoreVideo texture must stay alive until `commandBuffer` completes.
    public func encode(
        _ pixelBuffer: CVPixelBuffer,
        rotation: ScreenContentRotation,
        pictureIsHalfTurned: Bool = false,
        highlights: [FoldScreenHighlight] = [],
        touches: [TouchTrailMoment] = [],
        touchColor: CGColor? = nil,
        visualEffect: ScreenVisionEffect = .none,
        into target: MTLTexture,
        commandBuffer: MTLCommandBuffer
    ) throws -> CVMetalTexture {
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            pixelBuffer,
            nil,
            .bgra8Unorm_srgb,
            CVPixelBufferGetWidth(pixelBuffer),
            CVPixelBufferGetHeight(pixelBuffer),
            0,
            &cvTexture
        )
        guard status == kCVReturnSuccess, let cvTexture,
              var source = CVMetalTextureGetTexture(cvTexture)
        else { throw FoldScreenTextureWriterError.pixelBufferTexture(status) }

        // Vision simulation, as the 2D mirror filters its layer: the blur runs on the upright
        // frame before it is turned onto the panel, so the Elements markers stay sharp.
        var colorMatrix = ScreenVisionEffect.identityMatrix
        switch visualEffect {
        case .none:
            break
        case let .colorMatrix(matrix):
            colorMatrix = matrix
        case let .gaussianBlur(standardDeviation):
            if let scratch = blurScratch(width: source.width, height: source.height) {
                // Points to frame pixels: simulator frames are drawn at 3x.
                let blur = MPSImageGaussianBlur(device: device, sigma: Float(standardDeviation * 3))
                blur.edgeMode = .clamp
                blur.encode(commandBuffer: commandBuffer, sourceTexture: source, destinationTexture: scratch)
                source = scratch
            }
        }

        // frame = origin + texture.x * axisX + texture.y * axisY (normalized, top-left origin)
        let origin = FoldPresentation.framePoint(forTexturePoint: .zero, rotation: rotation)
        let alongX = FoldPresentation.framePoint(forTexturePoint: CGPoint(x: 1, y: 0), rotation: rotation)
        let alongY = FoldPresentation.framePoint(forTexturePoint: CGPoint(x: 0, y: 1), rotation: rotation)
        var mapping: [Float] = [
            Float(alongX.x - origin.x), Float(alongX.y - origin.y),
            Float(alongY.x - origin.x), Float(alongY.y - origin.y),
            Float(origin.x), Float(origin.y),
        ]

        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw FoldScreenTextureWriterError.pipeline("compute encoder unavailable")
        }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(target, index: 1)
        encoder.setBytes(&mapping, length: MemoryLayout<Float>.stride * mapping.count, index: 0)
        var marks = FoldScreenHighlight.packed(
            highlights,
            frameWidth: CVPixelBufferGetWidth(pixelBuffer),
            frameHeight: CVPixelBufferGetHeight(pixelBuffer)
        )
        var markCount = UInt32(highlights.count)
        var tint = FoldScreenHighlight.linearAccentTint()
        encoder.setBytes(&marks, length: MemoryLayout<Float>.stride * marks.count, index: 1)
        encoder.setBytes(&markCount, length: MemoryLayout<UInt32>.stride, index: 2)
        encoder.setBytes(&tint, length: MemoryLayout<Float>.stride * tint.count, index: 3)
        // Rows padded to float4, as Metal lays out a float3x3.
        let m = colorMatrix.map(Float.init)
        var matrixRows: [Float] = [m[0], m[1], m[2], 0, m[3], m[4], m[5], 0, m[6], m[7], m[8], 0]
        encoder.setBytes(&matrixRows, length: MemoryLayout<Float>.stride * matrixRows.count, index: 4)
        var halfTurned: UInt32 = pictureIsHalfTurned ? 1 : 0
        encoder.setBytes(&halfTurned, length: MemoryLayout<UInt32>.stride, index: 5)
        encoder.setTexture(
            touchTexture(
                touches,
                frameWidth: CVPixelBufferGetWidth(pixelBuffer),
                frameHeight: CVPixelBufferGetHeight(pixelBuffer),
                color: touchColor ?? systemAccentColor()
            ),
            index: 2
        )
        let width = pipeline.threadExecutionWidth
        let height = max(pipeline.maxTotalThreadsPerThreadgroup / width, 1)
        encoder.dispatchThreads(
            MTLSize(width: target.width, height: target.height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: width, height: height, depth: 1)
        )
        encoder.endEncoding()
        return cvTexture
    }

    /// The touches drawn into the touch layer (premultiplied sRGB, y down over the frame), or a
    /// clear pixel when there are none.
    private func touchTexture(_ touches: [TouchTrailMoment], frameWidth: Int, frameHeight: Int, color: CGColor) -> MTLTexture? {
        guard !touches.isEmpty else { return clearTexture() }
        let width = max(1, Int((Double(frameWidth) * Self.touchScale).rounded()))
        let height = max(1, Int((Double(frameHeight) * Self.touchScale).rounded()))
        if touchLayer?.width != width || touchLayer?.height != height {
            touchLayer = makeTouchTexture(width: width, height: height)
        }
        guard let touchLayer,
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: width * 4,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ),
              let data = context.data
        else {
            MediaLog.render.debug("Fold touch layer unavailable width=\(width, privacy: .public) height=\(height, privacy: .public)")
            return clearTexture()
        }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        for touch in touches {
            touch.draw(in: context, width: Double(width), height: Double(height), color: color)
        }
        touchLayer.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: data,
            bytesPerRow: width * 4
        )
        return touchLayer
    }

    private func clearTexture() -> MTLTexture? {
        if let clearTouchLayer { return clearTouchLayer }
        clearTouchLayer = makeTouchTexture(width: 1, height: 1)
        var clear: UInt32 = 0
        clearTouchLayer?.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &clear, bytesPerRow: 4)
        return clearTouchLayer
    }

    /// Plain (not sRGB) storage: the bytes are premultiplied sRGB, which the shader takes apart
    /// itself, since decoding premultiplied color as sRGB darkens its edges.
    private func makeTouchTexture(width: Int, height: Int) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = .shaderRead
        return device.makeTexture(descriptor: descriptor)
    }

    private func blurScratch(width: Int, height: Int) -> MTLTexture? {
        if let blurTarget, blurTarget.width == width, blurTarget.height == height {
            return blurTarget
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        blurTarget = device.makeTexture(descriptor: descriptor)
        if blurTarget == nil {
            MediaLog.render.debug("Fold vision blur scratch unavailable width=\(width, privacy: .public) height=\(height, privacy: .public)")
        }
        return blurTarget
    }

    /// Fills `target` with opaque black: the panel that is not lit.
    public func encodeClear(_ target: MTLTexture, commandBuffer: MTLCommandBuffer) {
        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = target
        descriptor.colorAttachments[0].loadAction = .clear
        descriptor.colorAttachments[0].storeAction = .store
        descriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        commandBuffer.makeRenderCommandEncoder(descriptor: descriptor)?.endEncoding()
    }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    kernel void foldScreenWrite(
        texture2d<float, access::sample> frame [[texture(0)]],
        texture2d<float, access::write> panel [[texture(1)]],
        texture2d<float, access::sample> touches [[texture(2)]],
        constant float2 *mapping [[buffer(0)]],
        constant float4 *marks [[buffer(1)]],
        constant uint &markCount [[buffer(2)]],
        constant float4 &tint [[buffer(3)]],
        constant float4 *colorRows [[buffer(4)]],
        constant uint &halfTurned [[buffer(5)]],
        uint2 gid [[thread_position_in_grid]])
    {
        if (gid.x >= panel.get_width() || gid.y >= panel.get_height()) { return; }
        constexpr sampler linearClamp(coord::normalized, filter::linear, address::clamp_to_edge);
        float2 texturePoint = (float2(gid) + 0.5) / float2(panel.get_width(), panel.get_height());
        float2 framePoint = mapping[2] + texturePoint.x * mapping[0] + texturePoint.y * mapping[1];
        float4 color = frame.sample(linearClamp, halfTurned != 0 ? 1.0 - framePoint : framePoint);
        // Vision simulation in linear light (the sRGB frame samples linear).
        color.rgb = saturate(float3(
            dot(colorRows[0].xyz, color.rgb),
            dot(colorRows[1].xyz, color.rgb),
            dot(colorRows[2].xyz, color.rgb)));
        // marks: (minX, minY, maxX, maxY), (fill alpha, stroke alpha, stroke x, stroke y)
        for (uint i = 0; i < markCount; i++) {
            float4 rect = marks[2 * i];
            float4 style = marks[2 * i + 1];
            if (framePoint.x < rect.x || framePoint.x > rect.z
                || framePoint.y < rect.y || framePoint.y > rect.w) { continue; }
            bool edge = framePoint.x < rect.x + style.z || framePoint.x > rect.z - style.z
                || framePoint.y < rect.y + style.w || framePoint.y > rect.w - style.w;
            color.rgb = mix(color.rgb, tint.rgb, edge ? style.y : style.x);
        }
        // Touches (premultiplied sRGB): laid over in linear light, as the 2D export composites.
        float4 touch = touches.sample(linearClamp, framePoint);
        if (touch.a > 0) {
            float3 srgb = saturate(touch.rgb / touch.a);
            float3 lin = select(pow((srgb + 0.055) / 1.055, 2.4), srgb / 12.92, srgb <= 0.04045);
            color.rgb = mix(color.rgb, lin, touch.a);
        }
        panel.write(color, gid);
    }
    """
}

/// A rectangle marked on the lit screen (the Elements tool's hover and selection), in upright
/// normalized frame coordinates: the same markers the 2D mirror draws over the video.
public struct FoldScreenHighlight: Equatable, Sendable {
    public let rect: CGRect
    public let selected: Bool

    public init(rect: CGRect, selected: Bool) {
        self.rect = rect
        self.selected = selected
    }

    /// Two `float4` per mark; a placeholder pair when there are none, since Metal rejects an
    /// empty buffer.
    public static func packed(_ highlights: [FoldScreenHighlight], frameWidth: Int, frameHeight: Int) -> [Float] {
        guard !highlights.isEmpty else { return Array(repeating: 0, count: 8) }
        return highlights.flatMap { mark in
            // Frame pixels: the 3D screen is drawn smaller than the 2D mirror.
            let stroke: Double = mark.selected ? 6 : 3
            return [
                Float(mark.rect.minX), Float(mark.rect.minY), Float(mark.rect.maxX), Float(mark.rect.maxY),
                mark.selected ? 0.12 : 0.06,
                mark.selected ? 1 : 0.7,
                Float(stroke / Double(max(frameWidth, 1))),
                Float(stroke / Double(max(frameHeight, 1))),
            ]
        }
    }

    /// The system accent in linear light: the kernel blends in the linear values it samples
    /// from the sRGB frame.
    @MainActor
    public static func linearAccentTint() -> [Float] {
        let accent = systemAccentColor()
        let components = accent.converted(
            to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil
        )?.components ?? [0, 0.48, 1, 1]
        func linear(_ component: CGFloat) -> Float {
            let value = Double(component)
            return Float(value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4))
        }
        return [linear(components[0]), linear(components[1]), linear(components[2]), 1]
    }
}

/// The system accent in sRGB: the Mac's accent color, the app's tint on iOS.
private func systemAccentColor() -> CGColor {
    #if canImport(AppKit)
    NSColor.controlAccentColor.usingColorSpace(.sRGB)?.cgColor
        ?? CGColor(srgbRed: 0, green: 0.48, blue: 1, alpha: 1)
    #else
    UIColor.tintColor.cgColor
    #endif
}
