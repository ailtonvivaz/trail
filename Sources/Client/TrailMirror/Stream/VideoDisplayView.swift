import AVFoundation
import CoreImage
import QuartzCore
import SwiftUI
import TrailClient
import TrailMedia
#if os(macOS)
import AppKit

public typealias VideoDisplayPlatformView = NSView
#else
import UIKit

public typealias VideoDisplayPlatformView = UIView
#endif

/// The device's decoded video, in the `AVSampleBufferDisplayLayer` the stream feeds
/// (`VideoDisplayBridge`). Trail Desktop hosts it in an NSView, Trail Remote in a UIView; only that
/// host differs.
///
/// Each stream has ONE layer, moved to whichever view shows it last (`DisplayTargets`): a view
/// that covers another (Full Screen on iPhone, a branch SwiftUI swaps on the Mac) takes it and
/// gives it back, with no new decoder, no keyframe to wait for, no black and no stale picture.
@MainActor
public struct VideoDisplayView {
    let bridge: VideoDisplayBridge
    /// The streamed frame's size: the picture is fitted inside this view (the whole viewport).
    /// Zero fills the view, the picture keeping its aspect.
    var sourceSize: CGSize
    /// How the streamed frame turns onto the view: a classic simulator streams its native
    /// buffer, which a sideways-held device shows turned (`ScreenOrientationReconciler`).
    var rotation: ScreenContentRotation
    /// The turn a new epoch's frames take, for the view to lay out that epoch at once.
    var rotationForEpoch: (MirrorStreamGeometry) -> ScreenContentRotation
    /// The vision simulation, or the paused mirror's blur over the last frame. Only the Mac draws
    /// it: UIKit ignores a layer's Core Image filters.
    var effect: VisualAccessibilityEffect

    public init(
        bridge: VideoDisplayBridge,
        sourceSize: CGSize = .zero,
        rotation: ScreenContentRotation = .none,
        rotationForEpoch: @escaping (MirrorStreamGeometry) -> ScreenContentRotation = { _ in .none },
        effect: VisualAccessibilityEffect = .none
    ) {
        self.bridge = bridge
        self.sourceSize = sourceSize
        self.rotation = rotation
        self.rotationForEpoch = rotationForEpoch
        self.effect = effect
    }

    public func makeCoordinator() -> Coordinator { Coordinator(bridge: bridge) }

    private func makeHost() -> SampleBufferHostView {
        let view = SampleBufferHostView()
        configure(view)
        DisplayTargets.show(in: view, bridge: bridge)
        return view
    }

    private func updateHost(_ view: SampleBufferHostView, coordinator: Coordinator) {
        configure(view)
        // SwiftUI may update an outgoing representable after its replacement took the layer: only
        // a reused view that selects another device moves, to that device's layer.
        guard coordinator.bridge !== bridge else { return }
        DisplayTargets.remove(view, bridge: coordinator.bridge)
        coordinator.bridge = bridge
        DisplayTargets.show(in: view, bridge: bridge)
    }

    private func configure(_ view: SampleBufferHostView) {
        view.rotationForEpoch = rotationForEpoch
        view.updateVisualAccessibilityEffect(effect)
        view.update(sourceSize: sourceSize, rotation: rotation)
    }

    @MainActor
    public final class Coordinator {
        var bridge: VideoDisplayBridge
        init(bridge: VideoDisplayBridge) { self.bridge = bridge }
    }
}

#if os(macOS)
extension VideoDisplayView: NSViewRepresentable {
    public func makeNSView(context: Context) -> SampleBufferHostView { makeHost() }

    public func updateNSView(_ nsView: SampleBufferHostView, context: Context) {
        updateHost(nsView, coordinator: context.coordinator)
    }

    public static func dismantleNSView(_ nsView: SampleBufferHostView, coordinator: Coordinator) {
        DisplayTargets.remove(nsView, bridge: coordinator.bridge)
    }
}
#else
extension VideoDisplayView: UIViewRepresentable {
    public func makeUIView(context: Context) -> SampleBufferHostView { makeHost() }

    public func updateUIView(_ uiView: SampleBufferHostView, context: Context) {
        updateHost(uiView, coordinator: context.coordinator)
    }

    public static func dismantleUIView(_ uiView: SampleBufferHostView, coordinator: Coordinator) {
        DisplayTargets.remove(uiView, bridge: coordinator.bridge)
    }
}
#endif

/// The view a stream's layer is shown in, while it is the newest one on screen that wants it
/// (`DisplayTargets`). It keeps its own layout and effect, put on the layer whenever it takes it.
@MainActor
public final class SampleBufferHostView: VideoDisplayPlatformView {
    private weak var hosted: AVSampleBufferDisplayLayer?
    /// The stream this view shows, so entering or leaving a window can hand its layer over.
    weak var bridge: VideoDisplayBridge?
    private var visualAccessibilityEffect: VisualAccessibilityEffect = .none
    private(set) var sourceSize: CGSize = .zero
    private(set) var rotation: ScreenContentRotation = .none
    var rotationForEpoch: (MirrorStreamGeometry) -> ScreenContentRotation = { _ in .none }

    /// Watches, one check per display refresh and only while an epoch image is up, for the video
    /// layer to show its own picture of the epoch.
    private var epochImageWatch: CADisplayLink?
    /// The picture the video layer showed before the epoch: the image stays while it still does.
    private var epochImageCovers: DisplayedPicture?
    private var epochImageRefreshes = 0

    var hostsLayer: Bool { hosted != nil && hosted?.superlayer === hostLayer }

    /// The stream's layer while this view hosts it.
    var displayLayer: AVSampleBufferDisplayLayer? { hostsLayer ? hosted : nil }

    #if os(macOS)
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer = CALayer()
        // AppKit silently drops a layer's `filters` unless the hosting view opts in.
        layerUsesCoreImageFilters = true
    }

    private var hostLayer: CALayer? { layer }

    override public func layout() {
        super.layout()
        layoutHostedPicture()
    }

    override public func viewWillMove(toWindow newWindow: NSWindow?) {
        willLeaveWindow(if: newWindow == nil)
        super.viewWillMove(toWindow: newWindow)
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        didChangeWindow(isOnWindow: window != nil)
    }

    private func setNeedsPictureLayout() { needsLayout = true }

    /// The display link follows the window's screen.
    private func makeDisplayLink() -> CADisplayLink {
        displayLink(target: self, selector: #selector(epochImageRefresh(_:)))
    }

    /// This view is not flipped: its layer's y grows upward, so a clockwise turn on screen is a
    /// negative angle. The fit is centered, so its center is the same with y up or down.
    private func layerPosition(of fitted: CGRect) -> CGPoint {
        CGPoint(x: fitted.midX, y: bounds.height - fitted.midY)
    }

    private static let clockwiseQuarterTurn = -CGFloat.pi / 2
    #else
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
    }

    private var hostLayer: CALayer? { layer }

    override public func layoutSubviews() {
        super.layoutSubviews()
        layoutHostedPicture()
    }

    override public func willMove(toWindow newWindow: UIWindow?) {
        willLeaveWindow(if: newWindow == nil)
        super.willMove(toWindow: newWindow)
    }

    override public func didMoveToWindow() {
        super.didMoveToWindow()
        didChangeWindow(isOnWindow: window != nil)
    }

    private func setNeedsPictureLayout() { setNeedsLayout() }

    private func makeDisplayLink() -> CADisplayLink {
        CADisplayLink(target: self, selector: #selector(epochImageRefresh(_:)))
    }

    /// A UIView's layer has y growing downward: a clockwise turn on screen is a positive angle.
    private func layerPosition(of fitted: CGRect) -> CGPoint {
        CGPoint(x: fitted.midX, y: fitted.midY)
    }

    private static let clockwiseQuarterTurn = CGFloat.pi / 2
    #endif

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    // MARK: Window moves

    /// A view leaving the window (Full Screen closing, where SwiftUI may never dismantle it) hands
    /// the layer to the view still on screen BEFORE it leaves, so the layer never leaves the
    /// render tree and keeps decoding: no black, nothing to resynchronize.
    private func willLeaveWindow(if leaving: Bool) {
        if leaving, let bridge { DisplayTargets.handOff(from: self, bridge: bridge) }
    }

    private func didChangeWindow(isOnWindow: Bool) {
        // Off a window the display link has no screen to follow: nothing to watch.
        if !isOnWindow { stopEpochImageWatch(hidingImage: true) }
        if let bridge { DisplayTargets.refresh(bridge) }
    }

    // MARK: The layer

    /// Takes the stream's layer (removing it from the view that had it), with this view's layout
    /// and effect.
    func adopt(_ displayLayer: AVSampleBufferDisplayLayer) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hostLayer?.addSublayer(displayLayer)
        hosted = displayLayer
        displayLayer.filters = Self.filters(for: visualAccessibilityEffect)
        layoutPicture()
        CATransaction.commit()
    }

    /// Another view takes the layer, or it goes: the epoch image over it goes too, as no view
    /// would watch for the video to show the epoch any more (one refresh of the earlier picture
    /// at worst).
    func relinquish() {
        stopEpochImageWatch(hidingImage: true)
        hosted = nil
    }

    func update(sourceSize: CGSize, rotation: ScreenContentRotation) {
        guard sourceSize != self.sourceSize || rotation != self.rotation else { return }
        self.sourceSize = sourceSize
        self.rotation = rotation
        setNeedsPictureLayout()
    }

    private static let effectFadeDuration: CFTimeInterval = 0.5

    func updateVisualAccessibilityEffect(_ effect: VisualAccessibilityEffect) {
        guard effect != visualAccessibilityEffect else { return }
        visualAccessibilityEffect = effect
        guard let displayLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.filters = Self.filters(for: effect)
        CATransaction.commit()
        // Filters do not animate: a short cross-fade carries the picture into and out of the
        // effect (the paused mirror's blur going and coming back, a vision simulation turned on).
        let fade = CATransition()
        fade.type = .fade
        fade.duration = Self.effectFadeDuration
        displayLayer.add(fade, forKey: "visualEffectFade")
    }

    private static func filters(for effect: VisualAccessibilityEffect) -> [CIFilter]? {
        #if os(macOS)
        VisualAccessibilityLayerFilterRenderer.filters(for: effect)
        #else
        // Core Animation on iOS does not render layer filters.
        nil
        #endif
    }

    private func layoutHostedPicture() {
        // A sublayer animates a frame change implicitly (0.25 s), so the picture trailed the view
        // while it resized; it follows the view in the same frame instead.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutPicture()
        CATransaction.commit()
    }

    /// The picture fitted in this view (the viewport) as `ScreenCoordinateTransform` fits it, so
    /// touches and overlays map onto what is drawn. Turned clockwise by quarter turns: laid out
    /// in the unturned shape, then turned about its center.
    private func layoutPicture() {
        guard let displayLayer else { return }
        let fitted = ScreenCoordinateTransform(
            sourceSize: sourceSize,
            viewportSize: bounds.size,
            rotation: rotation
        )?.fittedRect ?? bounds
        let size = rotation.swapsAxes ? CGSize(width: fitted.height, height: fitted.width) : fitted.size
        displayLayer.setAffineTransform(.identity)
        displayLayer.bounds = CGRect(origin: .zero, size: size)
        displayLayer.position = layerPosition(of: fitted)
        displayLayer.setAffineTransform(
            CGAffineTransform(rotationAngle: CGFloat(rotation.rawValue) * Self.clockwiseQuarterTurn)
        )
        #if os(iOS)
        // The system shows the layer upright in the Picture in Picture window.
        bridge?.pictureInPicture.pictureIsTurned = rotation != .none
        #endif
        Self.epochImageLayer(of: displayLayer).frame = CGRect(origin: .zero, size: size)
    }

    // MARK: Epoch image

    func presentFrozen(_ picture: FrozenMirrorPicture) {
        guard let displayLayer else { return }
        stopEpochImageWatch(hidingImage: false)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sourceSize = picture.geometry.size
        rotation = rotationForEpoch(picture.geometry)
        layoutPicture()
        let layer = Self.epochImageLayer(of: displayLayer)
        layer.contents = picture.image
        layer.isHidden = false
        CATransaction.commit()
    }

    /// `VideoDisplayBridge.presentEpoch`: the epoch's size, turn and image in one transaction.
    /// The image covers the video layer until the layer shows another picture than `covered`.
    func presentEpoch(_ geometry: MirrorStreamGeometry, image: IOSurface?, covering covered: DisplayedPicture?) {
        guard let displayLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sourceSize = geometry.size
        rotation = rotationForEpoch(geometry)
        layoutPicture()
        if let image {
            let layer = Self.epochImageLayer(of: displayLayer)
            layer.contents = image
            layer.isHidden = false
        }
        CATransaction.commit()
        // Without its own image, an earlier epoch's image must not stay over this one.
        guard image != nil else {
            hideEpochImage()
            return
        }
        epochImageCovers = covered
        epochImageRefreshes = 0
        guard epochImageWatch == nil else { return }
        let link = makeDisplayLink()
        link.add(to: .main, forMode: .common)
        epochImageWatch = link
    }

    @objc private func epochImageRefresh(_ link: CADisplayLink) {
        epochImageRefreshes += 1
        guard let displayLayer,
              let shown = DisplayedPicture(displayLayer.sampleBufferRenderer.displayedPixelBuffer()),
              shown != epochImageCovers
        else {
            if epochImageRefreshes == 120 {
                MirrorLog.stream.debug(
                    "Epoch image still up: the video layer shows no picture of the epoch after 120 refreshes"
                )
            }
            return
        }
        MirrorLog.stream.debug(
            "Epoch image released refreshes=\(self.epochImageRefreshes, privacy: .public) coveredPicture=\(self.epochImageCovers != nil, privacy: .public)"
        )
        hideEpochImage()
    }

    /// The video layer shows the epoch (or its picture went away): the image over it goes.
    func hideEpochImage() {
        stopEpochImageWatch(hidingImage: true)
    }

    private func stopEpochImageWatch(hidingImage: Bool) {
        epochImageWatch?.invalidate()
        epochImageWatch = nil
        epochImageCovers = nil
        if hidingImage, let displayLayer { Self.hideEpochImage(in: displayLayer) }
    }

    static let epochImageLayerName = "trail.epochImage"

    /// The layer `VideoDisplayBridge.presentEpoch` draws a new epoch's first image in, inside
    /// the video layer (same bounds and turn); hidden otherwise.
    static func epochImageLayer(of displayLayer: AVSampleBufferDisplayLayer) -> CALayer {
        if let existing = displayLayer.sublayers?.first(where: { $0.name == epochImageLayerName }) {
            return existing
        }
        let layer = CALayer()
        layer.name = epochImageLayerName
        layer.contentsGravity = .resizeAspect
        layer.isHidden = true
        layer.frame = displayLayer.bounds
        displayLayer.addSublayer(layer)
        return layer
    }

    static func hideEpochImage(in displayLayer: AVSampleBufferDisplayLayer) {
        guard let layer = displayLayer.sublayers?.first(where: { $0.name == epochImageLayerName }),
              !layer.isHidden
        else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.isHidden = true
        layer.contents = nil
        CATransaction.commit()
    }
}

#if os(macOS)
@MainActor
enum VisualAccessibilityLayerFilterRenderer {
    static func filters(for effect: VisualAccessibilityEffect) -> [CIFilter] {
        effect.coreImageFilters()
    }
}
#endif

/// One display layer per stream and the views that want it, newest on top: the top view hosts
/// the layer; when it goes, the one below takes it back.
@MainActor
enum DisplayTargets {
    /// A stream's layer and the views that want it. The bridge's epoch host: a new epoch is laid
    /// out by whichever view hosts the layer right now.
    @MainActor
    private final class Target: VideoDisplayEpochHosting {
        private(set) var displayLayer = Target.makeLayer()
        var hosts: [WeakHost] = []
        private(set) weak var owner: SampleBufferHostView?
        weak var bridge: VideoDisplayBridge?

        /// The system owns the layer while the Picture in Picture window is starting or open:
        /// no view takes it until the window closes.
        var systemOwnsLayer: Bool {
            #if os(iOS)
            bridge?.pictureInPicture.isActive ?? false
            #else
            false
            #endif
        }

        private static func makeLayer() -> AVSampleBufferDisplayLayer {
            let layer = AVSampleBufferDisplayLayer()
            layer.videoGravity = .resizeAspect
            layer.backgroundColor = CGColor(gray: 0, alpha: 0)
            layer.masksToBounds = true
            return layer
        }

        /// The renderer can no longer decode (`VideoDisplayBridge.replacesInterruptedLayer`): the
        /// same views host a new layer, attached as a new target that asks for a keyframe.
        func replaceLayer() {
            guard let bridge, !systemOwnsLayer else { return }
            let view = owner
            owner?.relinquish()
            owner = nil
            let old = displayLayer
            bridge.detach(old)
            old.removeFromSuperlayer()
            displayLayer = Self.makeLayer()
            bridge.attach(displayLayer)
            let views = hosts.compactMap(\.view)
            if let next = view ?? views.last(where: { $0.window != nil }) ?? views.last { move(to: next) }
        }

        func move(to view: SampleBufferHostView) {
            guard !systemOwnsLayer else {
                MirrorLog.stream.debug("Video layer move skipped: Picture in Picture owns the layer")
                return
            }
            if let owner, owner !== view { owner.relinquish() }
            view.adopt(displayLayer)
            owner = view
        }

        func presentEpoch(_ geometry: MirrorStreamGeometry, image: IOSurface?, covering covered: DisplayedPicture?) {
            guard let owner, owner.hostsLayer else {
                MirrorLog.stream.debug("Epoch presentation skipped: no view hosts the video layer")
                return
            }
            owner.presentEpoch(geometry, image: image, covering: covered)
        }

        func hideEpochImage() {
            if let owner, owner.hostsLayer {
                owner.hideEpochImage()
            } else {
                SampleBufferHostView.hideEpochImage(in: displayLayer)
            }
        }

        func presentFrozen(_ picture: FrozenMirrorPicture) {
            owner?.presentFrozen(picture)
        }
    }

    @MainActor
    private final class WeakHost {
        weak var view: SampleBufferHostView?
        init(_ view: SampleBufferHostView) { self.view = view }
    }

    private static var targets: [ObjectIdentifier: Target] = [:]

    static func show(in view: SampleBufferHostView, bridge: VideoDisplayBridge) {
        let key = ObjectIdentifier(bridge)
        let isNewTarget = targets[key] == nil
        let target: Target
        if let existing = targets[key] {
            target = existing
        } else {
            target = Target()
            target.bridge = bridge
            targets[key] = target
            #if os(iOS)
            bridge.pictureInPicture.onLayerReleased = { [weak target] in
                if let target { place(target) }
            }
            #endif
            bridge.layerReplacementHandler = { [weak target] in target?.replaceLayer() }
            bridge.register(target)
            bridge.attach(target.displayLayer)
        }
        view.bridge = bridge
        target.hosts.removeAll { $0.view == nil || $0.view === view }
        target.hosts.append(WeakHost(view))
        place(target)
        if isNewTarget { bridge.showFrozenPicture() }
    }

    static func remove(_ view: SampleBufferHostView, bridge: VideoDisplayBridge) {
        let key = ObjectIdentifier(bridge)
        guard let target = targets[key] else { return }
        view.bridge = nil
        target.hosts.removeAll { $0.view == nil || $0.view === view }
        if target.hosts.isEmpty {
            #if os(iOS)
            if bridge.pictureInPicture.isActive { bridge.pictureInPicture.stop(reason: .lastHostRemoved) }
            bridge.pictureInPicture.onLayerReleased = nil
            #endif
            view.relinquish()
            bridge.layerReplacementHandler = nil
            bridge.detach(target.displayLayer)
            target.displayLayer.removeFromSuperlayer()
            targets[key] = nil
        } else {
            place(target)
        }
    }

    /// `view` is about to leave its window: the newest other view on screen takes the layer now.
    static func handOff(from view: SampleBufferHostView, bridge: VideoDisplayBridge) {
        guard let target = targets[ObjectIdentifier(bridge)], view.hostsLayer else { return }
        let others = target.hosts.compactMap(\.view).filter { $0 !== view && $0.window != nil }
        if let next = others.last { target.move(to: next) }
    }

    /// A view entered or left a window.
    static func refresh(_ bridge: VideoDisplayBridge) {
        guard let target = targets[ObjectIdentifier(bridge)] else { return }
        place(target)
    }

    /// The newest view on screen hosts the layer (the newest at all when none is on screen yet,
    /// as a view is made before it joins a window).
    private static func place(_ target: Target) {
        let views = target.hosts.compactMap(\.view)
        guard let owner = views.last(where: { $0.window != nil }) ?? views.last, !owner.hostsLayer else { return }
        target.move(to: owner)
    }
}
