import CoreGraphics
import Metal
import QuartzCore
import SwiftUI

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Single-pass analytic rounded-rectangle SDF Metal renderer for the 2D presence glow.
///
/// Renders each opposing soft arc once into a static `CGImage` backed by a plain `CALayer`
/// (no `CAMetalLayer` swapchain, no `CADisplayLink`, no `TimelineView`, no `.blur()`, no
/// `.compositingGroup()`). Core Animation drives only `opacity` (`CABasicAnimation`) capped via
/// `preferredFrameRateRange`. Under Reduce Motion, renders a single static uniform halo at 0 fps.
@MainActor
final class PresenceGlowMetalRenderer {
    static let shared = PresenceGlowMetalRenderer()

    private struct Uniforms {
        var size: SIMD2<Float>
        var halfBox: SIMD2<Float>
        var cornerRadius: Float
        var pad: Float
        var angleRad: Float
        var uniformHalo: Float
        var tint: SIMD4<Float>
        var lightMode: Float
        var _pad0: Float = 0
        var _pad1: Float = 0
        var _pad2: Float = 0
    }

    private let device: MTLDevice?
    private let queue: MTLCommandQueue?
    private let pipeline: MTLRenderPipelineState?

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms {
        float2 size;
        float2 halfBox;
        float cornerRadius;
        float pad;
        float angleRad;
        float uniformHalo;
        float4 tint;
        float lightMode;
        float _pad0;
        float _pad1;
        float _pad2;
    };

    struct VertexOut {
        float4 position [[position]];
    };

    vertex VertexOut glowVertex(uint vid [[vertex_id]]) {
        float2 pos[3] = {
            float2(-1.0, -1.0),
            float2( 3.0, -1.0),
            float2(-1.0,  3.0)
        };
        VertexOut out;
        out.position = float4(pos[vid], 0.0, 1.0);
        return out;
    }

    fragment float4 glowFragment(VertexOut in [[stage_in]], constant Uniforms &u [[buffer(0)]]) {
        float2 halfBox = max(float2(1.0), u.halfBox);
        float r = clamp(u.cornerRadius, 0.0, min(halfBox.x, halfBox.y));
        float2 p = in.position.xy - u.size * 0.5;

        // Exact rounded-box SDF (dist <= 0 inside the opaque bezel, dist > 0 outside).
        // The opaque device shell renders on top of this layer so light emerges flush with zero gap.
        float2 q = abs(p) - (halfBox - float2(r));
        float dist = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
        float d = max(0.0, dist);

        // Tight ambient bloom + sleek outer halo fading smoothly to 0 before `u.pad`.
        // Light mode widens and intensifies the halo slightly and avoids mixing the core toward
        // white (which washes out on light backgrounds).
        float innerSigma = mix(2.5, 3.2, u.lightMode);
        float outerSigma = mix(9.5, 11.5, u.lightMode);
        float innerBloom = exp(-(d * d) / (2.0 * innerSigma * innerSigma));
        float outerHalo = exp(-(d * d) / (2.0 * outerSigma * outerSigma));
        float borderFade = 1.0 - smoothstep(u.pad * 0.65, max(u.pad - 1.0, 1.0), d);

        // Aspect-normalized angle so 45° / 135° always land squarely on the device's opposite corners.
        float2 pn = p / halfBox;
        float theta = atan2(pn.y, pn.x) - u.angleRad;
        float lobe = max(0.0, cos(theta * 2.0));
        float arc = pow(lobe, 2.2);
        float core = pow(lobe, 7.0) * (1.0 - u.uniformHalo);

        float arcWeight = mix(0.08 + 0.92 * arc, 0.58, u.uniformHalo);
        float bloomWeight = mix(0.16 + 0.84 * arc, 0.68, u.uniformHalo);

        float innerGain = mix(0.50, 0.82, u.lightMode);
        float outerGain = mix(0.52, 0.72, u.lightMode);
        float alpha = clamp((innerBloom * innerGain * bloomWeight + outerHalo * outerGain * arcWeight) * borderFade * u.tint.a, 0.0, 1.0);
        float3 darkRGB = mix(u.tint.rgb, float3(1.0), core * 0.50 * (innerBloom * 0.65 + outerHalo * 0.40));
        float3 lightRGB = mix(u.tint.rgb, u.tint.rgb * 0.82, core * 0.35 * (innerBloom * 0.65 + outerHalo * 0.40));
        float3 rgb = mix(darkRGB, lightRGB, u.lightMode);
        return float4(rgb * alpha, alpha);
    }
    """

    private init() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: Self.shaderSource, options: nil),
              let vertex = library.makeFunction(name: "glowVertex"),
              let fragment = library.makeFunction(name: "glowFragment")
        else {
            self.device = nil
            self.queue = nil
            self.pipeline = nil
            return
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        self.device = device
        self.queue = queue
        self.pipeline = try? device.makeRenderPipelineState(descriptor: descriptor)
    }

    func render(
        size: CGSize,
        halfBox: CGSize,
        cornerRadius: CGFloat,
        pad: CGFloat,
        rgba: SIMD4<Float>,
        angleDegrees: Float,
        uniformHalo: Bool,
        isLightMode: Bool
    ) -> CGImage? {
        guard let device, let queue, let pipeline else { return nil }
        let width = max(4, Int(size.width.rounded(.up)))
        let height = max(4, Int(size.height.rounded(.up)))

        let texDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        texDesc.usage = [.renderTarget]
        texDesc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: texDesc) else { return nil }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

        guard let buffer = queue.makeCommandBuffer(),
              let encoder = buffer.makeRenderCommandEncoder(descriptor: pass)
        else { return nil }

        var uniforms = Uniforms(
            size: SIMD2<Float>(Float(width), Float(height)),
            halfBox: SIMD2<Float>(Float(halfBox.width), Float(halfBox.height)),
            cornerRadius: Float(cornerRadius),
            pad: Float(pad),
            angleRad: angleDegrees * .pi / 180.0,
            uniformHalo: uniformHalo ? 1.0 : 0.0,
            tint: rgba,
            lightMode: isLightMode ? 1.0 : 0.0
        )

        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()

        let bytesPerRow = width * 4
        var pixels = Data(count: bytesPerRow * height)
        pixels.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            texture.getBytes(base, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        guard let provider = CGDataProvider(data: pixels as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }

        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: space,
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    static func srgbComponents(of color: MirrorPlatformColor, isLightMode: Bool) -> SIMD4<Float> {
        #if canImport(AppKit)
        let appearance = NSAppearance(named: isLightMode ? .aqua : .darkAqua)
        var resolved = color
        appearance?.performAsCurrentDrawingAppearance {
            resolved = color.usingColorSpace(.sRGB) ?? color
        }
        let srgb = resolved.usingColorSpace(.sRGB) ?? resolved
        return SIMD4<Float>(
            Float(srgb.redComponent),
            Float(srgb.greenComponent),
            Float(srgb.blueComponent),
            1.0
        )
        #else
        let trait = UITraitCollection(userInterfaceStyle: isLightMode ? .light : .dark)
        let resolved = color.resolvedColor(with: trait)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        if resolved.getRed(&r, green: &g, blue: &b, alpha: &a) {
            return SIMD4<Float>(Float(r), Float(g), Float(b), 1.0)
        }
        if let cg = resolved.cgColor.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil),
           let comps = cg.components, comps.count >= 3 {
            return SIMD4<Float>(Float(comps[0]), Float(comps[1]), Float(comps[2]), 1.0)
        }
        return SIMD4<Float>(0.6, 0.3, 0.9, 1.0)
        #endif
    }
}

/// Shared Core Animation layer controller used by both the macOS `NSView` and iOS `UIView` hosts.
@MainActor
private final class PresenceGlowLayerController {
    let containerLayer = CALayer()
    let arcALayer = CALayer()
    let arcBLayer = CALayer()

    private var color: MirrorPlatformColor?
    private var cornerRadius: CGFloat?
    private var inset: CGSize = .zero
    private var pad: CGFloat = PresenceGlow.defaultPad
    private var reduceMotion = false
    private var isLightMode = false

    private var lastRenderedSize: CGSize = .zero
    private var lastRenderedRGBA: SIMD4<Float>?
    private var lastRenderedCornerRadius: CGFloat?
    private var lastRenderedInset: CGSize?
    private var lastRenderedReduceMotion: Bool?
    private var lastRenderedLightMode: Bool?

    private static let tradeKey = "presence.shader.trade"
    private static let breatheKey = "presence.shader.breathe"
    private static let frameRateRange = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)

    init(rootLayer: CALayer) {
        rootLayer.masksToBounds = false
        for sub in [arcALayer, arcBLayer] {
            sub.contentsGravity = .resize
            sub.magnificationFilter = .linear
            sub.minificationFilter = .linear
            containerLayer.addSublayer(sub)
        }
        rootLayer.addSublayer(containerLayer)
    }

    var hasRenderedTexture: Bool { lastRenderedSize != .zero }

    func update(
        color: MirrorPlatformColor?,
        cornerRadius: CGFloat?,
        inset: CGSize,
        pad: CGFloat,
        reduceMotion: Bool,
        isLightMode: Bool,
        bounds: CGRect,
        deferRender: Bool
    ) {
        let colorChanged = self.color != color
        let shapeChanged = self.cornerRadius != cornerRadius || self.inset != inset || self.pad != pad
        let motionChanged = self.reduceMotion != reduceMotion
        let appearanceChanged = self.isLightMode != isLightMode
        self.color = color
        self.cornerRadius = cornerRadius
        self.inset = inset
        self.pad = pad
        self.reduceMotion = reduceMotion
        self.isLightMode = isLightMode

        if color == nil {
            stopAnimations()
            arcALayer.contents = nil
            arcBLayer.contents = nil
            lastRenderedRGBA = nil
            return
        }

        if !deferRender, (colorChanged || shapeChanged || motionChanged || appearanceChanged || !hasRenderedTexture) {
            if appearanceChanged {
                stopAnimations()
            }
            renderIfNeeded(bounds: bounds, force: true)
            updateAnimations()
        } else if motionChanged || appearanceChanged {
            if appearanceChanged {
                stopAnimations()
            }
            updateAnimations()
        }
    }

    func layout(bounds: CGRect, deferRender: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        containerLayer.frame = bounds
        arcALayer.frame = bounds
        arcBLayer.frame = bounds
        CATransaction.commit()

        if deferRender && hasRenderedTexture {
            return
        }
        renderIfNeeded(bounds: bounds, force: false)
    }

    func windowChanged(inWindow: Bool, bounds: CGRect) {
        if inWindow {
            renderIfNeeded(bounds: bounds, force: false)
            updateAnimations()
        } else {
            stopAnimations()
        }
    }

    func reduceMotionChanged(to reduce: Bool, bounds: CGRect) {
        guard reduceMotion != reduce else { return }
        reduceMotion = reduce
        renderIfNeeded(bounds: bounds, force: true)
        updateAnimations()
    }

    func renderIfNeeded(bounds: CGRect, force: Bool) {
        guard let color, bounds.width > 8, bounds.height > 8 else { return }
        let roundedSize = CGSize(width: bounds.width.rounded(), height: bounds.height.rounded())
        let rgba = PresenceGlowMetalRenderer.srgbComponents(of: color, isLightMode: isLightMode)
        if !force,
           roundedSize == lastRenderedSize,
           rgba == lastRenderedRGBA,
           cornerRadius == lastRenderedCornerRadius,
           inset == lastRenderedInset,
           reduceMotion == lastRenderedReduceMotion,
           isLightMode == lastRenderedLightMode
        {
            return
        }

        let innerW = max(1, roundedSize.width - pad * 2)
        let innerH = max(1, roundedSize.height - pad * 2)
        let halfBox = CGSize(
            width: max(1, innerW * 0.5 - inset.width),
            height: max(1, innerH * 0.5 - inset.height)
        )
        let resolvedRadius = min(
            cornerRadius ?? (min(halfBox.width, halfBox.height) * 0.34),
            min(halfBox.width, halfBox.height)
        )
        let renderer = PresenceGlowMetalRenderer.shared
        let animated = !reduceMotion

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if animated {
            arcALayer.contents = renderer.render(
                size: roundedSize, halfBox: halfBox, cornerRadius: resolvedRadius, pad: pad,
                rgba: rgba, angleDegrees: 45, uniformHalo: false, isLightMode: isLightMode
            )
            arcBLayer.contents = renderer.render(
                size: roundedSize, halfBox: halfBox, cornerRadius: resolvedRadius, pad: pad,
                rgba: rgba, angleDegrees: 135, uniformHalo: false, isLightMode: isLightMode
            )
            arcBLayer.isHidden = false
        } else {
            arcALayer.contents = renderer.render(
                size: roundedSize, halfBox: halfBox, cornerRadius: resolvedRadius, pad: pad,
                rgba: rgba, angleDegrees: 45, uniformHalo: true, isLightMode: isLightMode
            )
            arcBLayer.contents = nil
            arcBLayer.isHidden = true
            arcALayer.opacity = 1.0
            containerLayer.opacity = 1.0
        }
        CATransaction.commit()

        lastRenderedSize = roundedSize
        lastRenderedRGBA = rgba
        lastRenderedCornerRadius = cornerRadius
        lastRenderedInset = inset
        lastRenderedReduceMotion = reduceMotion
        lastRenderedLightMode = isLightMode
        updateAnimations()
    }

    func updateAnimations() {
        guard color != nil, !reduceMotion else {
            stopAnimations()
            arcALayer.opacity = 1.0
            arcBLayer.opacity = 0.0
            containerLayer.opacity = 1.0
            return
        }
        guard arcALayer.animation(forKey: Self.tradeKey) == nil else { return }

        let fadeOut = CABasicAnimation(keyPath: "opacity")
        fadeOut.fromValue = Float(1.0)
        fadeOut.toValue = Float(0.0)
        fadeOut.duration = 3.2
        fadeOut.autoreverses = true
        fadeOut.repeatCount = .infinity
        fadeOut.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        fadeOut.preferredFrameRateRange = Self.frameRateRange

        let fadeIn = CABasicAnimation(keyPath: "opacity")
        fadeIn.fromValue = Float(0.0)
        fadeIn.toValue = Float(1.0)
        fadeIn.duration = 3.2
        fadeIn.autoreverses = true
        fadeIn.repeatCount = .infinity
        fadeIn.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        fadeIn.preferredFrameRateRange = Self.frameRateRange

        let breathe = CABasicAnimation(keyPath: "opacity")
        breathe.fromValue = Float(isLightMode ? 0.74 : 0.58)
        breathe.toValue = Float(1.0)
        breathe.duration = 1.8
        breathe.autoreverses = true
        breathe.repeatCount = .infinity
        breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        breathe.preferredFrameRateRange = Self.frameRateRange

        arcALayer.add(fadeOut, forKey: Self.tradeKey)
        arcBLayer.add(fadeIn, forKey: Self.tradeKey)
        containerLayer.add(breathe, forKey: Self.breatheKey)
    }

    func stopAnimations() {
        arcALayer.removeAnimation(forKey: Self.tradeKey)
        arcBLayer.removeAnimation(forKey: Self.tradeKey)
        containerLayer.removeAnimation(forKey: Self.breatheKey)
    }
}

private struct PresenceGlowSuspendedKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// True while the canvas around the glow is being resized: the glow fades out until the size
    /// settles, so it never stretches to a stale rectangle.
    public var presenceGlowSuspended: Bool {
        get { self[PresenceGlowSuspendedKey.self] }
        set { self[PresenceGlowSuspendedKey.self] = newValue }
    }
}

/// The 2D presence glow rendered behind a device shell (or shell-less screen) via a single-pass
/// analytic rounded-rectangle SDF Metal shader.
public struct PresenceGlow: View {
    public static let defaultPad: CGFloat = 34

    public let color: MirrorPlatformColor
    /// Outer corner radius of the device box in points; nil uses a rounded-device default.
    public let cornerRadius: CGFloat?
    /// Optional inset inside the target rect (for example the frame PNG's transparent button margin).
    public let inset: CGSize
    /// Outer glow spread margin added on each side of the target rect.
    public let pad: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.presenceGlowSuspended) private var suspended

    public init(
        color: MirrorPlatformColor,
        cornerRadius: CGFloat? = nil,
        inset: CGSize = .zero,
        pad: CGFloat = PresenceGlow.defaultPad
    ) {
        self.color = color
        self.cornerRadius = cornerRadius
        self.inset = inset
        self.pad = pad
    }

    public var body: some View {
        PresenceGlowHost(
            color: color,
            cornerRadius: cornerRadius,
            inset: inset,
            pad: pad,
            isLightMode: colorScheme == .light
        )
        .opacity(suspended ? 0 : 1)
        .animation(.easeOut(duration: suspended ? 0.1 : 0.35), value: suspended)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

#if canImport(AppKit)
private struct PresenceGlowHost: NSViewRepresentable {
    let color: NSColor
    let cornerRadius: CGFloat?
    let inset: CGSize
    let pad: CGFloat
    let isLightMode: Bool

    func makeNSView(context: Context) -> PresenceGlowMetalNSView {
        let view = PresenceGlowMetalNSView()
        view.update(color: color, cornerRadius: cornerRadius, inset: inset, pad: pad, isLightMode: isLightMode)
        return view
    }

    func updateNSView(_ nsView: PresenceGlowMetalNSView, context: Context) {
        nsView.update(color: color, cornerRadius: cornerRadius, inset: inset, pad: pad, isLightMode: isLightMode)
    }
}

@MainActor
private final class PresenceGlowMetalNSView: NSView {
    private var controller: PresenceGlowLayerController!
    private var reduceMotionObserver: (any NSObjectProtocol)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        let root = CALayer()
        layer = root
        controller = PresenceGlowLayerController(rootLayer: root)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func update(color: NSColor, cornerRadius: CGFloat?, inset: CGSize, pad: CGFloat, isLightMode: Bool) {
        controller.update(
            color: color,
            cornerRadius: cornerRadius,
            inset: inset,
            pad: pad,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            isLightMode: isLightMode,
            bounds: bounds,
            deferRender: inLiveResize
        )
    }

    override func layout() {
        super.layout()
        controller.layout(bounds: bounds, deferRender: inLiveResize)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            if reduceMotionObserver == nil {
                reduceMotionObserver = NSWorkspace.shared.notificationCenter.addObserver(
                    forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.controller.reduceMotionChanged(
                            to: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
                            bounds: self.bounds
                        )
                    }
                }
            }
            controller.windowChanged(inWindow: true, bounds: bounds)
        } else {
            if let reduceMotionObserver {
                NSWorkspace.shared.notificationCenter.removeObserver(reduceMotionObserver)
            }
            reduceMotionObserver = nil
            controller.windowChanged(inWindow: false, bounds: bounds)
        }
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        controller.renderIfNeeded(bounds: bounds, force: false)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

#elseif canImport(UIKit)
private struct PresenceGlowHost: UIViewRepresentable {
    let color: UIColor
    let cornerRadius: CGFloat?
    let inset: CGSize
    let pad: CGFloat
    let isLightMode: Bool

    func makeUIView(context: Context) -> PresenceGlowMetalUIView {
        let view = PresenceGlowMetalUIView()
        view.update(color: color, cornerRadius: cornerRadius, inset: inset, pad: pad, isLightMode: isLightMode)
        return view
    }

    func updateUIView(_ uiView: PresenceGlowMetalUIView, context: Context) {
        uiView.update(color: color, cornerRadius: cornerRadius, inset: inset, pad: pad, isLightMode: isLightMode)
    }
}

@MainActor
private final class PresenceGlowMetalUIView: UIView {
    private var controller: PresenceGlowLayerController!
    private var reduceMotionObserver: (any NSObjectProtocol)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false
        controller = PresenceGlowLayerController(rootLayer: layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func update(color: UIColor, cornerRadius: CGFloat?, inset: CGSize, pad: CGFloat, isLightMode: Bool) {
        controller.update(
            color: color,
            cornerRadius: cornerRadius,
            inset: inset,
            pad: pad,
            reduceMotion: UIAccessibility.isReduceMotionEnabled,
            isLightMode: isLightMode,
            bounds: bounds,
            deferRender: false
        )
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        controller.layout(bounds: bounds, deferRender: false)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            if reduceMotionObserver == nil {
                reduceMotionObserver = NotificationCenter.default.addObserver(
                    forName: UIAccessibility.reduceMotionStatusDidChangeNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.controller.reduceMotionChanged(
                            to: UIAccessibility.isReduceMotionEnabled,
                            bounds: self.bounds
                        )
                    }
                }
            }
            controller.windowChanged(inWindow: true, bounds: bounds)
        } else {
            if let reduceMotionObserver {
                NotificationCenter.default.removeObserver(reduceMotionObserver)
            }
            reduceMotionObserver = nil
            controller.windowChanged(inWindow: false, bounds: bounds)
        }
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        nil
    }
}
#endif
