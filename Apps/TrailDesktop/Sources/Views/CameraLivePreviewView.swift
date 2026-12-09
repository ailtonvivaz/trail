import AppKit
import AVFoundation
import TrailLogging
import SwiftUI

/// A source that plays on the device rather than as a frame Trail holds, previewed on the Mac
/// while the Camera tab shows it, shaped like the whole frame the app receives (the sensor).
enum CameraLivePreviewSource: Hashable {
    /// The video file, placed in the frame the way Trail composes it: scaled with this fit against
    /// the visible part of the frame and centered on it, flipped when `mirror`.
    case video(URL, fit: DesktopCameraSourceFit, mirror: Bool, frame: DesktopCameraFrameGeometry)
    /// A Mac camera by AVFoundation unique ID, cropped the way the Android Emulator crops it.
    case emulatorWebcam(id: String, frame: DesktopCameraFrameGeometry)
    /// A Mac camera by AVFoundation unique ID, placed in the frame the way Trail composes it for
    /// the iOS Simulator (its producer draws the picture upright with this fit, scaled against the
    /// visible part and centered on it, flipped when `mirror`).
    case simulatorWebcam(id: String, fit: DesktopCameraSourceFit, mirror: Bool, frame: DesktopCameraFrameGeometry)
}

/// Plays a live preview inside the preview card. It owns no app state: the Camera controller
/// decides what runs, and this view only shows it while it is on screen.
struct CameraLivePreviewView: NSViewRepresentable {
    let source: CameraLivePreviewSource
    /// Tells whether the live layer has drawn a frame: until it has, the card may show a still as
    /// a placeholder; after it, the live picture replaces the still.
    var onDrawingChange: (@MainActor (Bool) -> Void)?

    func makeNSView(context _: Context) -> CameraLivePreviewNSView {
        let view = CameraLivePreviewNSView()
        view.onDrawingChange = onDrawingChange
        view.show(source)
        return view
    }

    func updateNSView(_ view: CameraLivePreviewNSView, context _: Context) {
        view.onDrawingChange = onDrawingChange
        view.show(source)
    }

    static func dismantleNSView(_ view: CameraLivePreviewNSView, coordinator _: ()) {
        view.stop()
    }
}

/// Hosts either an `AVPlayerLayer` (video, muted, looping) or an `AVCaptureVideoPreviewLayer`
/// (Mac camera). Leaving the tab dismantles the view, which stops playback and capture.
final class CameraLivePreviewNSView: NSView {
    private var shown: CameraLivePreviewSource?
    private var player: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private var playerLayer: AVPlayerLayer?
    private var capture: CameraWebcamCapture?
    private var captureLayer: AVCaptureVideoPreviewLayer?
    private var formatObservation: NSKeyValueObservation?
    /// How the picture sits in the frame the card is shaped like.
    private var placement: Placement?
    /// The upright size of the video, once its track is read: the composed rect depends on it.
    private var videoSize: CGSize?
    private var videoSizeTask: Task<Void, Never>?
    private var readyObservation: NSKeyValueObservation?
    private var sessionStartObserver: (any NSObjectProtocol)?
    var onDrawingChange: (@MainActor (Bool) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        // Top-left origin, the same as the normalized regions this view lays out.
        layer?.isGeometryFlipped = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func show(_ source: CameraLivePreviewSource) {
        guard source != shown else { return }
        stop()
        shown = source
        switch source {
        case let .video(url, fit, mirror, frame):
            placement = .composed(frame: frame, fit: fit)
            startVideo(url, fit: fit, mirror: mirror)
        case let .emulatorWebcam(id, frame):
            placement = .emulator(frame: frame)
            startWebcam(id: id, fit: nil, mirror: false)
        case let .simulatorWebcam(id, fit, mirror, frame):
            placement = .composed(frame: frame, fit: fit)
            startWebcam(id: id, fit: fit, mirror: mirror)
        }
        needsLayout = true
    }

    func stop() {
        player?.pause()
        looper?.disableLooping()
        looper = nil
        player = nil
        playerLayer?.removeFromSuperlayer()
        playerLayer = nil
        videoSizeTask?.cancel()
        videoSizeTask = nil
        videoSize = nil
        formatObservation?.invalidate()
        formatObservation = nil
        readyObservation?.invalidate()
        readyObservation = nil
        if let sessionStartObserver {
            NotificationCenter.default.removeObserver(sessionStartObserver)
        }
        sessionStartObserver = nil
        reportDrawing(false)
        capture?.stop()
        capture = nil
        captureLayer?.removeFromSuperlayer()
        captureLayer = nil
        placement = nil
        shown = nil
    }

    /// Reported on the next main turn: `show` runs inside a SwiftUI update, which must not change
    /// state synchronously.
    private func reportDrawing(_ drawing: Bool) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.onDrawingChange?(drawing) }
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let playerLayer {
            Self.place(playerLayer, in: pictureRect(sourceSize: videoSize))
        }
        if let captureLayer {
            Self.place(captureLayer, in: pictureRect(sourceSize: webcamSize))
        }
        CATransaction.commit()
        updateVideoResolution()
    }

    // MARK: Video

    private func startVideo(_ url: URL, fit: DesktopCameraSourceFit, mirror: Bool) {
        let item = AVPlayerItem(url: url)
        let player = AVQueuePlayer()
        player.isMuted = true
        player.preventsDisplaySleepDuringVideoPlayback = false
        looper = AVPlayerLooper(player: player, templateItem: item)
        let playerLayer = AVPlayerLayer(player: player)
        // The layer is laid out on the rect Trail draws the video in (`pictureRect`), so the fit
        // only matters until the video size is known and the layer stands on the visible part.
        playerLayer.videoGravity = fit == .cover ? .resizeAspectFill : .resizeAspect
        if mirror {
            // Trail flips the picture around the center of its content, like the layer's own.
            playerLayer.transform = CATransform3DMakeScale(-1, 1, 1)
        }
        readyObservation = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            let ready = layer.isReadyForDisplay
            self?.reportDrawing(ready)
        }
        layer?.addSublayer(playerLayer)
        self.player = player
        self.playerLayer = playerLayer
        player.play()
        videoSizeTask = Task { [weak self] in
            let size = await Self.uprightVideoSize(of: AVURLAsset(url: url))
            guard !Task.isCancelled, let self else { return }
            videoSize = size
            needsLayout = true
        }
    }

    /// The size of the first video track as it plays (rotation applied), or nil when the file has
    /// none Trail can read: the layer then stays on the visible part with the fit.
    private static func uprightVideoSize(of asset: AVURLAsset) async -> CGSize? {
        do {
            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                DesktopLog.application.debug("Camera preview video has no video track")
                return nil
            }
            let (size, transform) = try await track.load(.naturalSize, .preferredTransform)
            let upright = CGRect(origin: .zero, size: size).applying(transform)
            return CGSize(width: abs(upright.width), height: abs(upright.height))
        } catch {
            DesktopLog.application.debug("Camera preview video size unreadable error=\(error: error)")
            return nil
        }
    }

    /// Decodes no larger than the card shows: a 4K source previews at card size.
    private func updateVideoResolution() {
        guard let player, let playerLayer, playerLayer.bounds.width > 0, playerLayer.bounds.height > 0
        else { return }
        let scale = window?.backingScaleFactor ?? 2
        let size = CGSize(width: playerLayer.bounds.width * scale, height: playerLayer.bounds.height * scale)
        for item in player.items() where item.preferredMaximumResolution != size {
            item.preferredMaximumResolution = size
        }
    }

    // MARK: Webcam

    private func startWebcam(
        id: String,
        fit: DesktopCameraSourceFit?,
        mirror: Bool
    ) {
        // A preview never asks for the camera: opening a capture without the grant would show the
        // macOS prompt on its own. The inspector offers the request where the grant is shown.
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            DesktopLog.application.debug("Camera preview webcam skipped without the Mac camera grant")
            return
        }
        guard let device = AVCaptureDevice(uniqueID: id) else {
            DesktopLog.application.error("Camera preview webcam is not connected")
            return
        }
        let capture: CameraWebcamCapture
        do {
            capture = try CameraWebcamCapture(device: device)
        } catch {
            DesktopLog.application.error(
                "Camera preview webcam could not start error=\(error: error)"
            )
            return
        }
        let captureLayer = AVCaptureVideoPreviewLayer(session: capture.session)
        // The layer is laid out on the rect the picture takes (`pictureRect`): on the Emulator the
        // whole camera picture stretched over a layer larger than the view, so only the region
        // that lands in the frame shows; on the Simulator the composed rect, where the fit only
        // matters until the camera format is known.
        captureLayer.videoGravity = switch fit {
        case .cover?: .resizeAspectFill
        case .contain?: .resizeAspect
        case nil: .resize
        }
        if let connection = captureLayer.connection, connection.isVideoMirroringSupported {
            // The same flip Trail applies before the app receives the picture (the Emulator gets
            // the camera's own picture: `mirror` is false there).
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = mirror
        }
        sessionStartObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.didStartRunningNotification,
            object: capture.session,
            queue: .main
        ) { [weak self] _ in
            self?.reportDrawing(true)
        }
        layer?.addSublayer(captureLayer)
        self.capture = capture
        self.captureLayer = captureLayer
        formatObservation = device.observe(\.activeFormat) { [weak self] _, _ in
            Task { @MainActor in self?.needsLayout = true }
        }
        capture.start()
    }

    private var webcamSize: CGSize? {
        guard let device = capture?.device else { return nil }
        let dimensions = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        guard dimensions.width > 0, dimensions.height > 0 else { return nil }
        return CGSize(width: CGFloat(dimensions.width), height: CGFloat(dimensions.height))
    }

    /// Where the picture's layer goes in this view, which has the frame's shape.
    private func pictureRect(sourceSize: CGSize?) -> CGRect {
        switch placement {
        case let .composed(frame, fit)?:
            guard let sourceSize else {
                // Until the source size is known, the layer covers the full sensor frame and its
                // gravity applies the fit.
                return bounds
            }
            return Self.denormalize(frame.contentRegion(source: sourceSize, fit: fit), in: bounds)
        case let .emulator(frame)?:
            guard let sourceSize else { return bounds }
            let region = EmulatorWebcamGeometry.frameRegion(source: sourceSize, frame: frame)
            guard region.width > 0, region.height > 0 else { return bounds }
            let width = bounds.width / region.width
            let height = bounds.height / region.height
            return CGRect(x: -region.minX * width, y: -region.minY * height, width: width, height: height)
        case nil:
            return bounds
        }
    }

    private static func denormalize(_ region: CGRect, in bounds: CGRect) -> CGRect {
        CGRect(
            x: bounds.minX + region.minX * bounds.width,
            y: bounds.minY + region.minY * bounds.height,
            width: region.width * bounds.width,
            height: region.height * bounds.height
        )
    }

    /// Sets the layer's geometry by bounds and position: `frame` is undefined on a layer with a
    /// transform (the mirror flip).
    private static func place(_ layer: CALayer, in rect: CGRect) {
        layer.bounds = CGRect(origin: .zero, size: rect.size)
        layer.position = CGPoint(x: rect.midX, y: rect.midY)
    }

    private enum Placement {
        /// Trail composes the picture into the frame (iOS Simulator, and files on both platforms).
        case composed(frame: DesktopCameraFrameGeometry, fit: DesktopCameraSourceFit)
        /// The Android Emulator crops the Mac camera itself.
        case emulator(frame: DesktopCameraFrameGeometry)
    }
}

/// One capture session for the preview. AVFoundation lets several apps read the same camera, so
/// this runs beside the Emulator's own session; it asks for no format and takes no lock on the
/// device, leaving the camera configured as the Emulator found it. `startRunning` and
/// `stopRunning` block, so they run on a serial queue that owns the session after setup.
final class CameraWebcamCapture: @unchecked Sendable {
    let session = AVCaptureSession()
    let device: AVCaptureDevice
    private let queue = DispatchQueue(label: "app.vivaz.trail.desktop.camera-preview")

    enum Failure: Error {
        case inputRejected
    }

    init(device: AVCaptureDevice) throws {
        self.device = device
        let input = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(input) else { throw Failure.inputRejected }
        session.addInput(input)
    }

    func start() {
        queue.async { self.session.startRunning() }
    }

    func stop() {
        queue.async { self.session.stopRunning() }
    }
}
