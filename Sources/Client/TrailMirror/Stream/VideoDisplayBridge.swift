import AVFoundation
import CoreVideo
import Foundation
import IOSurface
import TrailLogging

/// The picture a video layer shows, told apart by its IOSurface: a read of the renderer may hand
/// out another pixel buffer object for the same picture, the surface under it is the image itself.
public struct DisplayedPicture: Equatable, Sendable {
    private let identity: UInt

    public init?(_ pixelBuffer: CVPixelBuffer?) {
        guard let pixelBuffer else { return nil }
        if let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() {
            identity = UInt(IOSurfaceGetID(surface))
        } else {
            identity = UInt(bitPattern: ObjectIdentifier(pixelBuffer).hashValue)
        }
    }
}

/// The surface and geometry of the same picture, held while there is no live display target.
@MainActor
public struct FrozenMirrorPicture {
    let geometry: MirrorStreamGeometry
    let image: IOSurface
}

/// A host view that owns an `AVSampleBufferDisplayLayer` and can present a new epoch's size, turn,
/// and first image in one Core Animation transaction.
@MainActor
public protocol VideoDisplayEpochHosting: AnyObject {
    var displayLayer: AVSampleBufferDisplayLayer { get }
    func presentEpoch(_ geometry: MirrorStreamGeometry, image: IOSurface?, covering covered: DisplayedPicture?)
    func presentFrozen(_ picture: FrozenMirrorPicture)
    func hideEpochImage()
}

/// Feeds the stream's samples to the display layer the view currently shows. A new layer (the
/// view was replaced) is a new target generation that waits for its own configuration and
/// keyframe. Trail Desktop hosts the layer in an NSView, Trail Remote in a UIView.
@MainActor
public final class VideoDisplayBridge {
    public init() {}

    #if os(iOS)
    /// Picture in Picture for this stream's layer: bound to the layer the bridge targets.
    public let pictureInPicture = MirrorPictureInPicture()
    #endif

    /// While the Picture in Picture window shows its paused frame, no flush may take the displayed
    /// image: that frame must survive the stream being stopped. Never on the Mac.
    private func removesImage(_ requested: Bool) -> Bool {
        #if os(iOS)
        requested && !pictureInPicture.isPaused
        #else
        requested
        #endif
    }

    private weak var displayLayer: AVSampleBufferDisplayLayer?
    /// Every layer attached and not yet detached, oldest first. SwiftUI can mount two video views
    /// at once while it swaps a branch, and dismantle the newer one first: the target then falls
    /// back to the one still on screen instead of staying empty (the mirror stayed grey).
    private var mounted: [WeakDisplayLayer] = []
    private var targetGeneration: UInt64 = 0
    private var synchronizedGeneration: UInt64?
    private var configuredEpoch: UInt64?
    /// A new epoch was configured and its first frame is not enqueued yet.
    private var awaitsEpochFirstFrame = false
    var needsEpochPicture: Bool { awaitsEpochFirstFrame }
    /// What the video layer showed when the epoch's first frame went in: the epoch image covers
    /// the layer until the layer shows anything else (`VideoDisplayEpochHosting.presentEpoch`).
    private var displayedBeforeEpoch: DisplayedPicture?
    private var rejectedUnsynchronizedSample = false
    private var rejectedUnsynchronizedConfiguration = false
    private var reportedBackpressure = false
    private var synchronizationHandler: (@MainActor @Sendable (UInt64) -> Void)?
    /// Replaces the target's video layer with a new one. Set by the views that host the layer.
    var layerReplacementHandler: (@MainActor () -> Void)?
    /// The views hosting the mounted layers, so a new epoch lays out its own picture at once.
    private var hosts: [WeakEpochHost] = []
    private var frozenPicture: FrozenMirrorPicture?
    private var epochPicture: FrozenMirrorPicture?
    private var displayedGeometry: MirrorStreamGeometry?

    public func register(_ host: any VideoDisplayEpochHosting) {
        hosts.removeAll { $0.host == nil || $0.host === host }
        hosts.append(WeakEpochHost(host: host))
    }

    private func host(of displayLayer: AVSampleBufferDisplayLayer) -> (any VideoDisplayEpochHosting)? {
        hosts.first(where: { $0.host?.displayLayer === displayLayer })?.host
    }

    public func attach(_ displayLayer: AVSampleBufferDisplayLayer) {
        mounted.removeAll { $0.layer == nil || $0.layer === displayLayer }
        mounted.append(WeakDisplayLayer(layer: displayLayer))
        target(displayLayer)
    }

    private func target(_ displayLayer: AVSampleBufferDisplayLayer) {
        guard self.displayLayer !== displayLayer else { return }

        if let previous = self.displayLayer {
            // The previous layer keeps its last picture: a mirror Full Screen covered shows it
            // again at once when it comes back, until its own keyframe arrives.
            previous.sampleBufferRenderer.flush(
                removingDisplayedImage: false,
                completionHandler: nil
            )
        }
        self.displayLayer = displayLayer
        #if os(iOS)
        pictureInPicture.bind(displayLayer)
        #endif
        targetGeneration += 1
        synchronizedGeneration = nil
        configuredEpoch = nil
        awaitsEpochFirstFrame = false
        rejectedUnsynchronizedSample = false
        rejectedUnsynchronizedConfiguration = false
        reportedBackpressure = false
        MirrorLog.stream.info(
            "Video display target attached generation=\(self.targetGeneration, privacy: .public)"
        )
        synchronizationHandler?(targetGeneration)
    }

    public func detach(_ displayLayer: AVSampleBufferDisplayLayer) {
        mounted.removeAll { $0.layer == nil || $0.layer === displayLayer }
        guard self.displayLayer === displayLayer else { return }
        frozenPicture = lastPicture
        clearEpochImage()
        #if os(iOS)
        pictureInPicture.unbind(displayLayer)
        #endif
        displayLayer.sampleBufferRenderer.flush(
            removingDisplayedImage: removesImage(true),
            completionHandler: nil
        )
        self.displayLayer = nil
        synchronizedGeneration = nil
        configuredEpoch = nil
        awaitsEpochFirstFrame = false
        MirrorLog.stream.debug(
            "Video display target detached generation=\(self.targetGeneration, privacy: .public) remaining=\(self.mounted.count, privacy: .public)"
        )
        if let survivor = mounted.last?.layer {
            target(survivor)
        }
    }

    var lastPicture: FrozenMirrorPicture? {
        guard let displayedGeometry,
              let pixelBuffer = displayLayer?.sampleBufferRenderer.displayedPixelBuffer(),
              DisplayedPicture(pixelBuffer) != displayedBeforeEpoch,
              let image = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue()
        else { return epochPicture ?? frozenPicture }
        return FrozenMirrorPicture(geometry: displayedGeometry, image: image)
    }

    func restorePicture(_ picture: FrozenMirrorPicture) {
        frozenPicture = picture
        showFrozenPicture()
    }

    func showFrozenPicture() {
        guard let frozenPicture, let displayLayer else { return }
        host(of: displayLayer)?.presentFrozen(frozenPicture)
    }

    func freezePicture() {
        frozenPicture = lastPicture
        showFrozenPicture()
    }

    public func onSynchronizationRequired(
        _ handler: @escaping @MainActor @Sendable (UInt64) -> Void
    ) {
        synchronizationHandler = handler
    }

    @discardableResult
    public func acceptConfiguration(for generation: UInt64, epoch: UInt64) -> Bool {
        guard displayLayer != nil, generation == targetGeneration else {
            if !rejectedUnsynchronizedConfiguration {
                rejectedUnsynchronizedConfiguration = true
                MirrorLog.stream.info(
                    "Ignored decoder configuration for unavailable display target generation=\(generation, privacy: .public) current=\(self.targetGeneration, privacy: .public)"
                )
            }
            return false
        }
        if configuredEpoch != epoch {
            // The last frame stays until the new epoch's first one replaces it: the stream holds
            // the new geometry back until then (`MirrorStreamSession`), so the picture never
            // goes black between epochs (a turn cleared it for a frame or two).
            displayLayer?.sampleBufferRenderer.flush(
                removingDisplayedImage: false,
                completionHandler: nil
            )
            configuredEpoch = epoch
            awaitsEpochFirstFrame = true
        }
        synchronizedGeneration = generation
        rejectedUnsynchronizedSample = false
        rejectedUnsynchronizedConfiguration = false
        reportedBackpressure = false
        return true
    }

    /// A new epoch's first frame, the video layer just took it: its size, turn and image go on
    /// screen in one Core Animation transaction, laid out here rather than on SwiftUI's next
    /// update (which came a display refresh later).
    public func presentEpoch(_ geometry: MirrorStreamGeometry, image: CVPixelBuffer?) {
        displayedGeometry = geometry
        awaitsEpochFirstFrame = false
        let covered = displayedBeforeEpoch
        guard let displayLayer, let host = host(of: displayLayer) else {
            MirrorLog.stream.debug("Epoch presentation skipped: no display target")
            return
        }
        let surface = image.flatMap { CVPixelBufferGetIOSurface($0)?.takeUnretainedValue() }
        if image != nil, surface == nil {
            MirrorLog.stream.debug("Epoch image skipped: the decoded frame has no IOSurface")
        }
        epochPicture = surface.map { FrozenMirrorPicture(geometry: geometry, image: $0) }
        frozenPicture = nil
        host.presentEpoch(geometry, image: surface, covering: covered)
    }

    /// The layer's picture goes away (detach, flush): no epoch image stays over it.
    public func clearEpochImage() {
        displayedBeforeEpoch = nil
        guard let displayLayer else { return }
        host(of: displayLayer)?.hideEpochImage()
    }

    public func isCurrentTarget(generation: UInt64) -> Bool {
        displayLayer != nil && generation == targetGeneration
    }

    public func enqueue(
        _ box: VideoSampleBufferBox,
        generation: UInt64
    ) -> ScreenStreamSampleDisposition {
        guard let displayLayer,
              generation == targetGeneration,
              synchronizedGeneration == generation
        else {
            if !rejectedUnsynchronizedSample {
                rejectedUnsynchronizedSample = true
                MirrorLog.stream.info(
                    "Rejected video sample until display target is synchronized sampleGeneration=\(generation, privacy: .public) currentGeneration=\(self.targetGeneration, privacy: .public)"
                )
            }
            return .targetUnavailable
        }
        let renderer = displayLayer.sampleBufferRenderer
        if renderer.status == .failed {
            let error = renderer.error as NSError?
            MirrorLog.stream.error(
                "Video renderer failed domain=\(error?.domain ?? "unknown", privacy: .private) code=\(error?.code ?? 0, privacy: .public) generation=\(generation, privacy: .public)"
            )
            if replacesInterruptedLayer(error) { return .rendererFailed }
            renderer.flush(removingDisplayedImage: removesImage(true), completionHandler: nil)
            requestFreshSynchronization()
            return .rendererFailed
        }
        // The system stops decoding into a layer that left the render tree (moved between views,
        // the app went to the background) until it is flushed: samples would be dropped with no
        // error and the picture stays black. Flush (keeping the picture) and start from a keyframe.
        if renderer.requiresFlushToResumeDecoding {
            MirrorLog.stream.info(
                "Video renderer needs a flush to resume decoding generation=\(generation, privacy: .public)"
            )
            renderer.flush(removingDisplayedImage: false, completionHandler: nil)
            requestFreshSynchronization()
            return .rendererFailed
        }
        guard renderer.isReadyForMoreMediaData else {
            if !reportedBackpressure {
                reportedBackpressure = true
                MirrorLog.stream.debug(
                    "Video renderer applied backpressure generation=\(generation, privacy: .public)"
                )
            }
            return .backpressured
        }
        reportedBackpressure = false
        if awaitsEpochFirstFrame {
            displayedBeforeEpoch = DisplayedPicture(renderer.displayedPixelBuffer())
        } else if let before = displayedBeforeEpoch,
                  let shown = DisplayedPicture(renderer.displayedPixelBuffer()), shown != before {
            // The layer shows the epoch's own frames now. The decoder's pool reuses surfaces, so
            // the surface from before the epoch comes back later as a new frame: kept, it made
            // `lastPicture` answer with the epoch's first image (a pause froze a minute-old frame).
            displayedBeforeEpoch = nil
            epochPicture = nil
        }
        renderer.enqueue(box.sampleBuffer)
        guard renderer.status != .failed else {
            let error = renderer.error as NSError?
            MirrorLog.stream.error(
                "Video renderer rejected sample domain=\(error?.domain ?? "unknown", privacy: .private) code=\(error?.code ?? 0, privacy: .public) generation=\(generation, privacy: .public)"
            )
            if replacesInterruptedLayer(error) { return .rendererFailed }
            requestFreshSynchronization()
            return .rendererFailed
        }
        return .accepted
    }

    /// Drops decoder state so the next stream starts from a fresh IDR. A reconnect keeps the
    /// displayed image: removing it leaves an empty (black) layer, and the placeholder only
    /// returns once the controller resets `hasPresentedFrame` on `stop()`.
    public func flush(keepingDisplayedImage: Bool = false) {
        let removesImage = removesImage(!keepingDisplayedImage)
        if removesImage {
            frozenPicture = nil
            epochPicture = nil
            displayedGeometry = nil
            clearEpochImage()
        }
        displayLayer?.sampleBufferRenderer.flush(
            removingDisplayedImage: removesImage,
            completionHandler: nil
        )
        synchronizedGeneration = nil
        configuredEpoch = nil
        awaitsEpochFirstFrame = false
        reportedBackpressure = false
    }

    /// A renderer interrupted by the system (`AVError.operationInterrupted`: the app was in the
    /// background with Picture in Picture closed) rejects every sample after a flush too: the
    /// picture stayed black until the mirror was opened again. A new layer decodes; the hosting
    /// view swaps it in and attaching it asks for a fresh keyframe.
    /// `AVError.operationInterrupted`; the symbol exists only in the iOS SDK.
    private static let operationInterruptedCode = -11847

    private func replacesInterruptedLayer(_ error: NSError?) -> Bool {
        guard error?.domain == AVFoundationErrorDomain,
              error?.code == Self.operationInterruptedCode,
              let layerReplacementHandler
        else { return false }
        #if os(iOS)
        // The system holds the layer while the window is open; it is swapped once it closes.
        guard !pictureInPicture.isActive else { return false }
        #endif
        MirrorLog.stream.info("Video renderer interrupted; replacing the video layer")
        layerReplacementHandler()
        return true
    }

    private func requestFreshSynchronization() {
        clearEpochImage()
        synchronizedGeneration = nil
        configuredEpoch = nil
        awaitsEpochFirstFrame = false
        rejectedUnsynchronizedSample = false
        rejectedUnsynchronizedConfiguration = false
        reportedBackpressure = false
        targetGeneration += 1
        synchronizationHandler?(targetGeneration)
    }
}

private struct WeakDisplayLayer {
    weak var layer: AVSampleBufferDisplayLayer?
}

@MainActor
private struct WeakEpochHost {
    weak var host: (any VideoDisplayEpochHosting)?
}
