import Metal
import QuartzCore
import SwiftUI
import TrailLogging
import TrailMedia

#if canImport(AppKit)
import AppKit

/// The 3D fold mirror's drawing surface in SwiftUI: draw-only (input goes to the surface the app
/// puts above it), ticked by the display while it is on screen.
public struct FoldMirrorMetalView: NSViewRepresentable {
    public let controller: FoldMirrorController
    /// The presence ring's color while another client uses the device; nil without one.
    public var presenceGlow: NSColor?

    public init(controller: FoldMirrorController, presenceGlow: NSColor? = nil) {
        self.controller = controller
        self.presenceGlow = presenceGlow
    }

    public func makeNSView(context: Context) -> FoldMetalHostView {
        let view = FoldMetalHostView()
        view.attach(controller)
        view.setPresenceGlow(presenceGlow)
        return view
    }

    public func updateNSView(_ nsView: FoldMetalHostView, context: Context) {
        nsView.attach(controller)
        nsView.setPresenceGlow(presenceGlow)
    }

    public static func dismantleNSView(_ nsView: FoldMetalHostView, coordinator: ()) {
        nsView.stop()
    }
}

/// Hosts the Metal layer the renderer draws into, ticked by the display link for as long as the
/// view is on screen; each tick draws only when the scene changed. The device's finish follows the
/// view's appearance.
@MainActor
public final class FoldMetalHostView: NSView {
    private weak var controller: FoldMirrorController?
    private let metalLayer = CAMetalLayer()
    private var displayLink: CADisplayLink?
    /// A frame was presented since the view came to its window: until then the empty layer would
    /// show for a few vsyncs (the canvas flashed bare when returning to a fold).
    private var presentedInWindow = false
    /// Ends the frames presented with the transaction once the view has stopped changing size.
    private var transactionEnd: DispatchWorkItem?
    /// The glow's color while it shows: the breathing follows it.
    private var presenceGlow: NSColor?
    private var reduceMotionObserver: (any NSObjectProtocol)?

    private static let breathingOpacityKey = "presence.breathing.opacity"
    private static let breathingRadiusKey = "presence.breathing.radius"

    override public init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer = metalLayer
        FoldMetalLayerSetup.configure(metalLayer)
        // A frame drawn for the old size shows at its own size, centered, until the next one: the
        // view grows around the device (a window turning), so nothing moves or stretches for a frame.
        layerContentsPlacement = .center
        metalLayer.contentsGravity = .center
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    /// The presence ring on the 3D mirror: the layer's shadow follows the alpha the renderer
    /// draws, so the halo traces the model's own silhouette in any pose (a SwiftUI shadow never
    /// sees Metal content). Off without a color. The shadow breathes (opacity and radius, 2 s
    /// each way) like the 2D glow, unless Reduce Motion is on.
    public func setPresenceGlow(_ color: NSColor?) {
        presenceGlow = color
        let opacity: Float = color == nil ? 0 : 0.85
        if metalLayer.shadowOpacity != opacity || (color.map { metalLayer.shadowColor != $0.cgColor } ?? false) {
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.4)
            if let color { metalLayer.shadowColor = color.cgColor }
            metalLayer.shadowOffset = .zero
            metalLayer.shadowRadius = 14
            metalLayer.shadowOpacity = opacity
            CATransaction.commit()
        }
        // Even with nothing new: Reduce Motion may have changed, or the layer lost its animations
        // moving to another window.
        updateBreathing()
    }

    /// Starts or stops the breathing to match the glow and the Reduce Motion setting now.
    private func updateBreathing() {
        guard presenceGlow != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            metalLayer.removeAnimation(forKey: Self.breathingOpacityKey)
            metalLayer.removeAnimation(forKey: Self.breathingRadiusKey)
            return
        }
        // Same key: a new color keeps one loop going instead of stacking another.
        guard metalLayer.animation(forKey: Self.breathingOpacityKey) == nil else { return }
        metalLayer.add(Self.breathing("shadowOpacity", from: Float(0.55), to: Float(0.95)), forKey: Self.breathingOpacityKey)
        metalLayer.add(Self.breathing("shadowRadius", from: CGFloat(12), to: CGFloat(20)), forKey: Self.breathingRadiusKey)
    }

    private static func breathing(_ keyPath: String, from: Any, to: Any) -> CABasicAnimation {
        let animation = CABasicAnimation(keyPath: keyPath)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = 2
        animation.autoreverses = true
        animation.repeatCount = .infinity
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        animation.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)
        return animation
    }

    public func attach(_ controller: FoldMirrorController) {
        let changed = self.controller !== controller
        self.controller = controller
        if changed || window != nil {
            controller.shellChanged(FoldShellColor(effectiveAppearance))
        }
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else {
            presentedInWindow = false
            stop()
            if let reduceMotionObserver { NSWorkspace.shared.notificationCenter.removeObserver(reduceMotionObserver) }
            reduceMotionObserver = nil
            return
        }
        // The breathing follows Reduce Motion while the mirror shows.
        if reduceMotionObserver == nil {
            reduceMotionObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateBreathing() }
            }
        }
        updateBreathing()
        updateDrawableSize()
        controller?.shellChanged(FoldShellColor(effectiveAppearance))
        presentFirstFrameIfNeeded()
        guard displayLink == nil else { return }
        let link = displayLink(target: self, selector: #selector(step(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        controller?.shellChanged(FoldShellColor(effectiveAppearance))
    }

    override public func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    override public func layout() {
        super.layout()
        updateDrawableSize()
        presentFirstFrameIfNeeded()
    }

    /// The view's first frame is drawn now and presented with the transaction that puts the view
    /// on screen, never a vsync later over an empty layer. Without the scene's size yet (SwiftUI
    /// reports it after), the display link draws it as usual.
    private func presentFirstFrameIfNeeded() {
        guard !presentedInWindow, window != nil, let controller,
              metalLayer.drawableSize.width >= 1, metalLayer.drawableSize.height >= 1
        else { return }
        let started = CACurrentMediaTime()
        let resizing = metalLayer.presentsWithTransaction
        metalLayer.presentsWithTransaction = true
        let presented = controller.drawFrame(into: metalLayer, now: started, inTransaction: true)
        metalLayer.presentsWithTransaction = resizing
        presentedInWindow = presented
        MirrorLog.stream.debug(
            "Fold mirror first frame with the view presented=\(presented, privacy: .public) mainThreadMs=\(Int((CACurrentMediaTime() - started) * 1_000), privacy: .public)"
        )
    }

    /// A frame set during an animation (no layout pass): the drawable follows at once, so the
    /// picture is never drawn for one size and shown stretched to another.
    override public func setFrameSize(_ newSize: NSSize) {
        if newSize != frame.size { presentWithTransactionWhileResizing() }
        super.setFrameSize(newSize)
        updateDrawableSize()
    }

    /// While the view changes size (a window resizing or turning), each frame lands with the Core
    /// Animation transaction: a frame for a new size shows together with the window's and the
    /// view's new size, never inside the old one. That waits for each frame to be scheduled on the
    /// main thread, so it ends shortly after the last size change.
    private func presentWithTransactionWhileResizing() {
        metalLayer.presentsWithTransaction = true
        transactionEnd?.cancel()
        let end = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.metalLayer.presentsWithTransaction = false }
        }
        transactionEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: end)
    }

    /// Draw-only: input goes to the SwiftUI surface above.
    override public func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    public func stop() {
        displayLink?.invalidate()
        displayLink = nil
    }

    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        metalLayer.contentsScale = scale
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        guard size.width >= 1, size.height >= 1, metalLayer.drawableSize != size else { return }
        metalLayer.drawableSize = size
        controller?.drawableResized()
    }

    @objc private func step(_ link: CADisplayLink) {
        if controller?.drawFrame(into: metalLayer, now: link.timestamp) == true { presentedInWindow = true }
    }
}

#elseif canImport(UIKit)
import UIKit

/// The 3D fold mirror's drawing surface in SwiftUI: draw-only (input goes to the surface the app
/// puts above it), ticked by the display while it is on screen.
public struct FoldMirrorMetalView: UIViewRepresentable {
    public let controller: FoldMirrorController
    public var presenceGlow: UIColor?

    public init(controller: FoldMirrorController, presenceGlow: UIColor? = nil) {
        self.controller = controller
        self.presenceGlow = presenceGlow
    }

    public func makeUIView(context: Context) -> FoldMetalHostView {
        let view = FoldMetalHostView()
        view.attach(controller)
        view.setPresenceGlow(presenceGlow)
        return view
    }

    public func updateUIView(_ uiView: FoldMetalHostView, context: Context) {
        uiView.attach(controller)
        uiView.setPresenceGlow(presenceGlow)
    }

    public static func dismantleUIView(_ uiView: FoldMetalHostView, coordinator: ()) {
        uiView.stop()
    }
}

/// Hosts the Metal layer the renderer draws into (the view's own layer), ticked by the display
/// link up to the screen's 120 Hz for as long as the view is in a window; each tick draws only
/// when the scene changed. The device's finish follows the trait collection's interface style.
@MainActor
public final class FoldMetalHostView: UIView {
    override public class var layerClass: AnyClass { CAMetalLayer.self }

    private weak var controller: FoldMirrorController?
    private var displayLink: CADisplayLink?
    private var presenceGlow: UIColor?
    private var reduceMotionObserver: (any NSObjectProtocol)?

    private static let breathingOpacityKey = "presence.breathing.opacity"
    private static let breathingRadiusKey = "presence.breathing.radius"

    private var metalLayer: CAMetalLayer {
        guard let layer = layer as? CAMetalLayer else {
            preconditionFailure("FoldMetalHostView's layer class is CAMetalLayer")
        }
        return layer
    }

    override public init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false
        FoldMetalLayerSetup.configure(metalLayer)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: FoldMetalHostView, _: UITraitCollection) in
            view.applyAppearance()
        }
        registerForTraitChanges([UITraitDisplayScale.self]) { (view: FoldMetalHostView, _: UITraitCollection) in
            view.updateDrawableSize()
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    public func attach(_ controller: FoldMirrorController) {
        guard self.controller !== controller else { return }
        self.controller = controller
        applyAppearance()
    }

    public func setPresenceGlow(_ color: UIColor?) {
        presenceGlow = color
        let opacity: Float = color == nil ? 0 : 0.85
        if metalLayer.shadowOpacity != opacity || (color.map { metalLayer.shadowColor != $0.cgColor } ?? false) {
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.4)
            if let color { metalLayer.shadowColor = color.cgColor }
            metalLayer.shadowOffset = .zero
            metalLayer.shadowRadius = 14
            metalLayer.shadowOpacity = opacity
            CATransaction.commit()
        }
        updateBreathing()
    }

    private func updateBreathing() {
        guard presenceGlow != nil, !UIAccessibility.isReduceMotionEnabled else {
            metalLayer.removeAnimation(forKey: Self.breathingOpacityKey)
            metalLayer.removeAnimation(forKey: Self.breathingRadiusKey)
            return
        }
        guard metalLayer.animation(forKey: Self.breathingOpacityKey) == nil else { return }
        metalLayer.add(Self.breathing("shadowOpacity", from: Float(0.55), to: Float(0.95)), forKey: Self.breathingOpacityKey)
        metalLayer.add(Self.breathing("shadowRadius", from: CGFloat(12), to: CGFloat(20)), forKey: Self.breathingRadiusKey)
    }

    private static func breathing(_ keyPath: String, from: Any, to: Any) -> CABasicAnimation {
        let animation = CABasicAnimation(keyPath: keyPath)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = 2
        animation.autoreverses = true
        animation.repeatCount = .infinity
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        animation.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)
        return animation
    }

    override public func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else {
            stop()
            if let reduceMotionObserver { NotificationCenter.default.removeObserver(reduceMotionObserver) }
            reduceMotionObserver = nil
            return
        }
        if reduceMotionObserver == nil {
            reduceMotionObserver = NotificationCenter.default.addObserver(
                forName: UIAccessibility.reduceMotionStatusDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateBreathing() }
            }
        }
        updateBreathing()
        applyAppearance()
        updateDrawableSize()
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(step(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    override public func layoutSubviews() {
        super.layoutSubviews()
        updateDrawableSize()
    }

    /// Draw-only: input goes to the SwiftUI surface above.
    override public func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        nil
    }

    public func stop() {
        displayLink?.invalidate()
        displayLink = nil
    }

    private func applyAppearance() {
        controller?.shellChanged(FoldShellColor(dark: traitCollection.userInterfaceStyle == .dark))
    }

    private func updateDrawableSize() {
        // The window's screen scale (the trait follows the screen the window is on).
        let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 2
        if contentScaleFactor != scale { contentScaleFactor = scale }
        metalLayer.contentsScale = scale
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        guard size.width >= 1, size.height >= 1, metalLayer.drawableSize != size else { return }
        metalLayer.drawableSize = size
        controller?.drawableResized()
    }

    @objc private func step(_ link: CADisplayLink) {
        _ = controller?.drawFrame(into: metalLayer, now: link.timestamp)
    }
}
#endif

/// The Metal layer both hosts draw into: transparent around the model, readable by the renderer.
private enum FoldMetalLayerSetup {
    @MainActor
    static func configure(_ layer: CAMetalLayer) {
        layer.isOpaque = false
        layer.framebufferOnly = false
        layer.pixelFormat = .bgra8Unorm_srgb
        layer.device = MTLCreateSystemDefaultDevice()
        layer.maximumDrawableCount = 3
    }
}
