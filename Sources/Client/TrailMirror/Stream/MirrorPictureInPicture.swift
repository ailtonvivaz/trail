import Foundation

/// The rules of the mirror's Picture in Picture that do not touch AVKit, so they hold (and are
/// tested) on every platform.
public enum MirrorPictureInPictureRules {
    /// The system may start Picture in Picture by itself when the app leaves the foreground only
    /// when the person allows it AND there is a live, usable picture on the layer AND the app
    /// does not have to turn that picture (the system ignores the layer's transform), AND the
    /// scene may open the window (`sceneAllowsWindow`: on an iPad only when it is fullscreen).
    public static func canStartAutomatically(
        startsAutomatically: Bool,
        isLive: Bool,
        pictureIsTurned: Bool,
        sceneAllowsWindow: Bool = true
    ) -> Bool {
        startsAutomatically && isLive && !pictureIsTurned && sceneAllowsWindow
    }

    /// On an iPad the window opens only when the app's scene is fullscreen: in a windowed app, Split
    /// View or Stage Manager the person still sees the app, so the mirror stays where it is. The
    /// iPhone has no such scene and is never restricted.
    public static func sceneAllowsWindow(isPad: Bool, sceneIsFullScreen: Bool) -> Bool {
        !isPad || sceneIsFullScreen
    }

    /// A scene is fullscreen when its coordinate space is as large as its screen (Split View, Slide
    /// Over and Stage Manager windows are smaller; both sizes follow the interface orientation).
    /// A point of tolerance absorbs rounding.
    public static func sceneIsFullScreen(
        sceneWidth: Double,
        sceneHeight: Double,
        screenWidth: Double,
        screenHeight: Double
    ) -> Bool {
        abs(sceneWidth - screenWidth) <= 1 && abs(sceneHeight - screenHeight) <= 1
    }

    /// What a stream does when the app leaves the foreground.
    public enum BackgroundDecision: Equatable {
        /// The window is open and playing: the stream goes on.
        case keep
        /// The window may start by itself, the event has not come yet: wait for it briefly.
        case wait
        /// Nothing shows the picture: the stream ends, as it did before Picture in Picture.
        case end
    }

    public static func backgroundDecision(
        isActive: Bool,
        isPaused: Bool,
        canStartAutomatically: Bool
    ) -> BackgroundDecision {
        if isActive { return isPaused ? .end : .keep }
        return canStartAutomatically ? .wait : .end
    }

    /// Whether a stream is wanted at all: shown in the foreground, or kept alive by a playing
    /// window, and some view shows the device.
    public static func streamIsWanted(
        inBackground: Bool,
        pictureInPictureActive: Bool,
        pictureInPicturePaused: Bool,
        viewerCount: Int
    ) -> Bool {
        let shown = !inBackground || (pictureInPictureActive && !pictureInPicturePaused)
        return shown && viewerCount > 0
    }

    /// A picture the window may show: the Mac's live stream of a device this client controls. A
    /// foldable too: its 3D mirror draws in Metal, but the video layer under it takes every frame
    /// of the lit panel, so the window shows that panel flat and follows its size as it folds.
    public static func isLive(
        linkIsLive: Bool,
        hostIsUp: Bool,
        deviceIsActive: Bool,
        heldByAnotherTrail: Bool
    ) -> Bool {
        linkIsLive && hostIsUp && deviceIsActive && !heldByAnotherTrail
    }
}

#if os(iOS)
import AVFoundation
import AVKit
import CoreImage
import CoreText
import TrailLogging
import UIKit

/// Picture in Picture for the device mirror's video layer (iOS and iPadOS).
///
/// The system takes the stream's own `AVSampleBufferDisplayLayer` into the floating window: no new
/// decoder, no copy. This object owns the `AVPictureInPictureController` for the layer it is bound
/// to (`bind`/`unbind`, driven by `VideoDisplayBridge`) and tells the app what happens to the
/// window through callbacks; the app decides what that means for the stream.
///
/// Measured on a physical iPhone:
/// - the system ignores the layer's transform and sublayers, so a stream the app turns must not
///   offer Picture in Picture (`isLive` false);
/// - closing with the X sends `setPlaying(false)` before `didStop`, and a state left paused
///   makes the next automatic start never happen: `didStop` resets it;
/// - without a `.playback` audio session the system does not start it (`prepareAudioSession`).
@MainActor
public final class MirrorPictureInPicture: NSObject {
    public enum State: Sendable {
        case idle, starting, active, stopping
    }

    /// Why the app (or the layer's host) closes the window: written in the log as is.
    public enum StopReason: TrailLogCase, Sendable {
        case streamNoLongerLive, lastHostRemoved, settingOff, deviceStopped, controlLost
        case layerUnbound, pictureTurned
    }

    // MARK: App-facing state

    /// The app setting: may the system start Picture in Picture by itself.
    public var startsAutomatically = true {
        didSet {
            guard startsAutomatically != oldValue else { return }
            applyAutomaticStart()
            if !startsAutomatically, isActive { stop(reason: .settingOff) }
        }
    }

    /// The app says a live, usable picture is on the layer. Turning false while the window is
    /// starting or open closes it (`stop`).
    public var isLive = false {
        didSet {
            guard isLive != oldValue else { return }
            applyAutomaticStart()
            if !isLive, isActive { stop(reason: .streamNoLongerLive) }
        }
    }

    /// The picture on the layer is shown turned by the app (a classic simulator held sideways).
    /// Set by the view that hosts the layer (`SampleBufferHostView`), the one place that knows the
    /// turn it applies. The system shows the buffer upright in the window, so no window then.
    var pictureIsTurned = false {
        didSet {
            guard pictureIsTurned != oldValue else { return }
            applyAutomaticStart()
            if pictureIsTurned, isActive { stop(reason: .pictureTurned) }
        }
    }

    /// The app's scene covers its whole screen (`MirrorPictureInPictureRules.sceneIsFullScreen`).
    /// On an iPad the window starts only then. Set by the app as the scene resizes.
    public var sceneIsFullScreen = true {
        didSet {
            guard sceneIsFullScreen != oldValue else { return }
            applyAutomaticStart()
        }
    }

    public private(set) var state: State = .idle

    /// The window is starting or open.
    public var isActive: Bool { state == .starting || state == .active }

    /// The system may start the window by itself when the app leaves the foreground now.
    public var canStartAutomatically: Bool { automaticStartAllowed && controller != nil }

    /// The window's play/pause: paused means the app stopped the stream and the window shows the
    /// paused frame.
    public private(set) var isPaused = false

    /// Text painted on the paused frame, already localized by the app.
    public var pausedText = ""

    // MARK: Callbacks

    /// The window is about to start (`willStart`).
    public var onStarting: (@MainActor () -> Void)?
    public var onFailedToStart: (@MainActor () -> Void)?
    /// The person paused (`false`) or resumed (`true`) in the window, or locked the screen.
    public var onPlayingChanged: (@MainActor (Bool) -> Void)?
    /// The window closed (`didStop`), by the X, by the return button or by `stop`.
    public var onStopped: (@MainActor () -> Void)?
    /// The person tapped the return button: bring the device back in the app. `true` when nil.
    public var onRestore: (@MainActor () async -> Bool)?

    /// For `DisplayTargets`: the layer is the app's to place again (the window closed or the
    /// layer is going away). Kept apart from `onStopped`, which belongs to the app.
    var onLayerReleased: (@MainActor () -> Void)?

    // MARK: Private

    private var controller: AVPictureInPictureController?
    private weak var boundLayer: AVSampleBufferDisplayLayer?
    private var observations: [NSKeyValueObservation] = []
    private var stopReason: StopReason?

    private static let softwareContext = CIContext(options: [.useSoftwareRenderer: true])

    // MARK: Audio session

    /// `.playback` is required for the system to start Picture in Picture (no window without it, on
    /// a device); `.mixWithOthers` keeps other apps' audio playing. Call once, at launch.
    public static func prepareAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .moviePlayback, options: .mixWithOthers)
        } catch {
            let nsError = error as NSError
            MirrorLog.stream.error(
                "Picture in Picture audio session failed domain=\(nsError.domain, privacy: .private) code=\(nsError.code, privacy: .public)"
            )
        }
    }

    // MARK: Binding

    /// Makes (or remakes) the controller for `layer`.
    public func bind(_ layer: AVSampleBufferDisplayLayer) {
        guard boundLayer !== layer else { return }
        if boundLayer != nil { teardown(reason: .layerUnbound) }
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            MirrorLog.stream.debug("Picture in Picture bind skipped: not supported on this device")
            return
        }
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: layer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.requiresLinearPlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = automaticStartAllowed
        observations = [
            controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { controller, _ in
                let possible = controller.isPictureInPicturePossible
                Task { @MainActor in
                    MirrorLog.stream.debug(
                        "Picture in Picture possible=\(possible, privacy: .public)"
                    )
                }
            },
        ]
        self.controller = controller
        boundLayer = layer
        MirrorLog.stream.debug("Picture in Picture bound")
    }

    /// Drops the controller of `layer`. Unbinding while the window is open closes it first.
    public func unbind(_ layer: AVSampleBufferDisplayLayer) {
        guard boundLayer === layer else { return }
        teardown(reason: .layerUnbound)
    }

    private func teardown(reason: StopReason) {
        let wasActive = isActive
        if wasActive { controller?.stopPictureInPicture() }
        observations = []
        controller?.delegate = nil
        controller = nil
        boundLayer = nil
        let wasPaused = isPaused
        isPaused = false
        state = .idle
        stopReason = nil
        MirrorLog.stream.debug(
            "Picture in Picture unbound reason=\(reason, privacy: .public) wasActive=\(wasActive, privacy: .public) wasPaused=\(wasPaused, privacy: .public)"
        )
        // No `didStop` reaches a controller that is gone: tell the app and the placement here.
        if wasActive {
            onStopped?()
            onLayerReleased?()
        }
    }

    // MARK: Stop

    /// Closes the window (no-op when it is not starting or open). `reason` goes to the log.
    public func stop(reason: StopReason) {
        // One request at a time: the first reason is the one that closed it.
        guard let controller, isActive, stopReason == nil else { return }
        stopReason = reason
        MirrorLog.stream.info("Picture in Picture stop requested reason=\(reason, privacy: .public)")
        controller.stopPictureInPicture()
    }

    // MARK: Internals

    private var automaticStartAllowed: Bool {
        MirrorPictureInPictureRules.canStartAutomatically(
            startsAutomatically: startsAutomatically,
            isLive: isLive,
            pictureIsTurned: pictureIsTurned,
            sceneAllowsWindow: MirrorPictureInPictureRules.sceneAllowsWindow(
                isPad: UIDevice.current.userInterfaceIdiom == .pad,
                sceneIsFullScreen: sceneIsFullScreen
            )
        )
    }

    private func applyAutomaticStart() {
        controller?.canStartPictureInPictureAutomaticallyFromInline = automaticStartAllowed
    }

    private func playbackChanged(playing: Bool) {
        MirrorLog.stream.info("Picture in Picture setPlaying=\(playing, privacy: .public)")
        if playing {
            isPaused = false
            onPlayingChanged?(true)
            controller?.invalidatePlaybackState()
            return
        }
        // The last picture is read BEFORE the app reacts: it may flush the layer.
        let last = boundLayer?.sampleBufferRenderer.displayedPixelBuffer()
        isPaused = true
        controller?.invalidatePlaybackState()
        onPlayingChanged?(false)
        guard let last, let renderer = boundLayer?.sampleBufferRenderer else {
            MirrorLog.stream.debug("Picture in Picture paused frame skipped: no displayed pixel buffer")
            return
        }
        guard let sample = Self.pausedSample(from: last, text: pausedText) else { return }
        renderer.flush(removingDisplayedImage: false, completionHandler: nil)
        renderer.enqueue(sample)
        let width = CVPixelBufferGetWidth(last)
        let height = CVPixelBufferGetHeight(last)
        MirrorLog.stream.debug(
            "Picture in Picture paused frame enqueued size=\(width, privacy: .public)x\(height, privacy: .public) rendererStatus=\(renderer.status.rawValue, privacy: .public)"
        )
    }

    // MARK: Paused frame

    /// The last picture blurred, under a dark veil, with `text` below the middle (the system's
    /// play button sits on the center), as one raw frame marked to show at once. Core Image runs in
    /// software: the app is in the background, where GPU work is not allowed.
    private static func pausedSample(from last: CVPixelBuffer, text: String) -> CMSampleBuffer? {
        let width = CVPixelBufferGetWidth(last)
        let height = CVPixelBufferGetHeight(last)
        let extent = CGRect(x: 0, y: 0, width: width, height: height)
        let blurred = CIImage(cvPixelBuffer: last)
            .clampedToExtent()
            .applyingGaussianBlur(sigma: Double(min(width, height)) * 0.04)
            .cropped(to: extent)
        var created: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        let status = CVPixelBufferCreate(
            nil, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &created
        )
        guard status == kCVReturnSuccess, let output = created else {
            MirrorLog.stream.debug(
                "Picture in Picture paused frame skipped: pixel buffer create status=\(status, privacy: .public)"
            )
            return nil
        }
        softwareContext.render(blurred, to: output)
        CVPixelBufferLockBaseAddress(output, [])
        if let context = CGContext(
            data: CVPixelBufferGetBaseAddress(output),
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(output),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) {
            context.setFillColor(CGColor(gray: 0, alpha: 0.35))
            context.fill(extent)
            if !text.isEmpty { draw(text, in: context, width: width, height: height) }
        } else {
            MirrorLog.stream.debug("Picture in Picture paused frame: no bitmap context, text not drawn")
        }
        CVPixelBufferUnlockBaseAddress(output, [])
        return Self.sample(from: output)
    }

    private static func draw(_ text: String, in context: CGContext, width: Int, height: Int) {
        let size = CGFloat(width) * 0.11
        let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, size, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
        ]))
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        context.textPosition = CGPoint(
            x: (CGFloat(width) - bounds.width) / 2 - bounds.minX,
            // CG coordinates grow upward: 30% from the bottom is below the middle.
            y: CGFloat(height) * 0.30 - bounds.height / 2 - bounds.minY
        )
        CTLineDraw(line, context)
    }

    private static func sample(from pixelBuffer: CVPixelBuffer) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: nil, imageBuffer: pixelBuffer, formatDescriptionOut: &format
        )
        guard let format else {
            MirrorLog.stream.debug("Picture in Picture paused frame skipped: no format description")
            return nil
        }
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil,
            imageBuffer: pixelBuffer,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sample
        )
        guard let sample else {
            MirrorLog.stream.debug("Picture in Picture paused frame skipped: no sample buffer")
            return nil
        }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dictionary,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return sample
    }

    // MARK: Delegate events (main thread)

    private func willStart() {
        state = .starting
        MirrorLog.stream.info("Picture in Picture willStart")
        onStarting?()
    }

    private func didStart() {
        state = .active
        MirrorLog.stream.info("Picture in Picture didStart")
    }

    private func failedToStart(_ error: NSError) {
        state = .idle
        MirrorLog.stream.error(
            "Picture in Picture failedToStart domain=\(error.domain, privacy: .private) code=\(error.code, privacy: .public)"
        )
        onFailedToStart?()
    }

    private func willStop() {
        state = .stopping
        MirrorLog.stream.info(
            "Picture in Picture willStop reason=\(self.stopReason, privacy: .public)"
        )
    }

    private func didStop() {
        // The X sends `setPlaying(false)` first; left paused, the next automatic start never happens.
        isPaused = false
        controller?.invalidatePlaybackState()
        state = .idle
        MirrorLog.stream.info(
            "Picture in Picture didStop reason=\(self.stopReason, privacy: .public)"
        )
        stopReason = nil
        onStopped?()
        onLayerReleased?()
    }

    private func restore(_ completion: @escaping @Sendable (Bool) -> Void) {
        MirrorLog.stream.info("Picture in Picture restoreUserInterface")
        Task { @MainActor in
            let restored = await onRestore?() ?? true
            completion(restored)
        }
    }
}

extension MirrorPictureInPicture: AVPictureInPictureControllerDelegate {
    nonisolated public func pictureInPictureControllerWillStartPictureInPicture(
        _ controller: AVPictureInPictureController
    ) {
        MainActor.assumeIsolated { willStart() }
    }

    nonisolated public func pictureInPictureControllerDidStartPictureInPicture(
        _ controller: AVPictureInPictureController
    ) {
        MainActor.assumeIsolated { didStart() }
    }

    nonisolated public func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: any Error
    ) {
        let nsError = error as NSError
        MainActor.assumeIsolated { failedToStart(nsError) }
    }

    nonisolated public func pictureInPictureControllerWillStopPictureInPicture(
        _ controller: AVPictureInPictureController
    ) {
        MainActor.assumeIsolated { willStop() }
    }

    nonisolated public func pictureInPictureControllerDidStopPictureInPicture(
        _ controller: AVPictureInPictureController
    ) {
        MainActor.assumeIsolated { didStop() }
    }

    nonisolated public func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        nonisolated(unsafe) let completion = completionHandler
        MainActor.assumeIsolated { restore { completion($0) } }
    }
}

extension MirrorPictureInPicture: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated public func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {
        MainActor.assumeIsolated { playbackChanged(playing: playing) }
    }

    nonisolated public func pictureInPictureControllerTimeRangeForPlayback(
        _ controller: AVPictureInPictureController
    ) -> CMTimeRange {
        // A live picture: an unbounded range, so the window shows "live" and no progress.
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    nonisolated public func pictureInPictureControllerIsPlaybackPaused(
        _ controller: AVPictureInPictureController
    ) -> Bool {
        MainActor.assumeIsolated { isPaused }
    }

    nonisolated public func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {
        let width = newRenderSize.width
        let height = newRenderSize.height
        MainActor.assumeIsolated {
            MirrorLog.stream.debug(
                "Picture in Picture renderSize=\(width, privacy: .public)x\(height, privacy: .public)"
            )
        }
    }

    nonisolated public func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping @Sendable () -> Void
    ) {
        // A live picture has nothing to skip.
        completionHandler()
    }
}
#endif
