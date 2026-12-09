import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import TrailTools

public enum CameraProducerHealth: Equatable, Sendable {
    case idle
    case running(lastFrameAt: ContinuousClock.Instant?)
    case failed(String)
}

public protocol CameraFrameProducing: Actor {
    func prepare() async throws
    func start() async throws
    func stop() async
    func health() -> CameraProducerHealth
    /// Signals each time `health()` may have changed on its own, outside `start`/`stop` (a
    /// failure, a recovery, a source that went away), until the stream is dropped or its consumer
    /// is cancelled. A signal carries no value: the observer reads `health()` again.
    nonisolated func healthChanges() -> AsyncStream<Void>
}

public extension CameraFrameProducing {
    /// A producer whose health changes only with its lifecycle calls (a still image): nothing to
    /// signal, so the stream ends at once.
    nonisolated func healthChanges() -> AsyncStream<Void> {
        AsyncStream<Void> { continuation in continuation.finish() }
    }
}

public enum IOSCameraRuntimeSource: Equatable, Sendable {
    case image(fileURL: URL, fit: CameraFrameFit, mirror: Bool = false)
    case video(fileURL: URL, fit: CameraFrameFit, mirror: Bool = false)
    case webcam(deviceID: String?, fit: CameraFrameFit, mirror: Bool = false)

    /// Static images write once to the arena and hold no host capture hardware or decode loop.
    /// Live sources (video, webcam) run only while the target app has an active capture session.
    public var isStatic: Bool {
        if case .image = self { return true }
        return false
    }
}

public actor CameraImageProducer: CameraFrameProducing {
    private let fileURL: URL
    private let fit: CameraFrameFit
    private let mirror: Bool
    private let geometry: CameraPixelGeometry
    private let arena: CameraFrameArena
    private var preparedFrame: ComposedCameraFrame?
    private var state: CameraProducerHealth = .idle

    public init(
        fileURL: URL,
        fit: CameraFrameFit,
        mirror: Bool = false,
        geometry: CameraPixelGeometry,
        arena: CameraFrameArena
    ) {
        self.fileURL = fileURL
        self.fit = fit
        self.mirror = mirror
        self.geometry = geometry
        self.arena = arena
    }

    public func prepare() async throws {
        let image = try CameraFrameComposer.loadImage(at: fileURL)
        preparedFrame = try CameraFrameComposer.compose(image, geometry: geometry, fit: fit, mirror: mirror)
    }

    public func start() async throws {
        if preparedFrame == nil { try await prepare() }
        guard let frame = preparedFrame else {
            throw IOSCameraRuntimeError.producerFailed("Image producer was not prepared")
        }
        try arena.publish(width: frame.width, height: frame.height, bgra: frame.bgra)
        state = .running(lastFrameAt: .now)
    }

    public func stop() async {
        state = .idle
    }

    public func health() -> CameraProducerHealth {
        state
    }
}

public actor CameraVideoProducer: CameraFrameProducing {
    private let fileURL: URL
    private let fit: CameraFrameFit
    private let mirror: Bool
    private let geometry: CameraPixelGeometry
    private let arena: CameraFrameArena
    private var pumpTask: Task<Void, Never>?
    private var state: CameraProducerHealth = .idle
    private var prepared = false
    /// The pump fails on its own (the file went away, a decode error): `healthChanges`.
    private let healthSignal = ChangeSignal<Int>()

    public init(
        fileURL: URL,
        fit: CameraFrameFit,
        mirror: Bool = false,
        geometry: CameraPixelGeometry,
        arena: CameraFrameArena
    ) {
        self.fileURL = fileURL
        self.fit = fit
        self.mirror = mirror
        self.geometry = geometry
        self.arena = arena
    }

    public func prepare() async throws {
        let asset = AVURLAsset(url: fileURL)
        guard !(try await asset.loadTracks(withMediaType: .video)).isEmpty else {
            throw IOSCameraRuntimeError.invalidSource("No video track in \(fileURL.path)")
        }
        prepared = true
    }

    public func start() async throws {
        if pumpTask != nil { return }
        if !prepared { try await prepare() }
        state = .running(lastFrameAt: nil)
        pumpTask = Task { [weak self] in
            await self?.pumpLoop()
        }
    }

    public func stop() async {
        let task = pumpTask
        pumpTask = nil
        task?.cancel()
        await task?.value
        state = .idle
    }

    public func health() -> CameraProducerHealth {
        state
    }

    public nonisolated func healthChanges() -> AsyncStream<Void> {
        healthSignal.changes()
    }

    private func pumpLoop() async {
        while !Task.isCancelled {
            do {
                try await pumpOnce()
            } catch is CancellationError {
                break
            } catch {
                state = .failed(String(describing: error))
                pumpTask = nil
                healthSignal.notifyAll()
                return
            }
        }
    }

    private func pumpOnce() async throws {
        let asset = AVURLAsset(url: fileURL)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw IOSCameraRuntimeError.invalidSource("No video track in \(fileURL.path)")
        }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            ]
        )
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw IOSCameraRuntimeError.producerFailed("Video reader rejected BGRA output")
        }
        reader.add(output)
        guard reader.startReading() else {
            throw IOSCameraRuntimeError.producerFailed(
                reader.error?.localizedDescription ?? "Could not start video reader"
            )
        }
        defer { reader.cancelReading() }

        let clock = ContinuousClock()
        let wallStart = clock.now
        var firstPresentationSeconds: Double?
        let ciContext = CIContext(options: nil)

        while !Task.isCancelled, let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let presentationSeconds = CMTimeGetSeconds(
                CMSampleBufferGetPresentationTimeStamp(sample)
            )
            if presentationSeconds.isFinite {
                if firstPresentationSeconds == nil { firstPresentationSeconds = presentationSeconds }
                let elapsed = max(0, presentationSeconds - (firstPresentationSeconds ?? presentationSeconds))
                let target = wallStart.advanced(by: .seconds(elapsed))
                if target > clock.now { try await clock.sleep(until: target) }
            }
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            let image = CIImage(cvPixelBuffer: pixelBuffer)
            guard let cgImage = ciContext.createCGImage(image, from: image.extent) else {
                continue
            }
            let frame = try CameraFrameComposer.compose(cgImage, geometry: geometry, fit: fit, mirror: mirror)
            try arena.publish(width: frame.width, height: frame.height, bgra: frame.bgra)
            state = .running(lastFrameAt: .now)
        }

        if !Task.isCancelled, reader.status == .failed {
            throw IOSCameraRuntimeError.producerFailed(
                reader.error?.localizedDescription ?? "Video reader failed"
            )
        }
        // Successful EOF intentionally returns to `pumpLoop`, which reopens the asset for a loop.
    }
}

public enum CameraHostAuthorization: String, Codable, Equatable, Sendable {
    case authorized
    case denied
    case restricted
    case notDetermined
}

public struct CameraHostDevice: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case builtIn
        case external
        case continuity
        case deskView
        case virtual
    }

    public let id: String
    public let name: String
    public let kind: Kind

    public init(id: String, name: String, kind: Kind) {
        self.id = id
        self.name = name
        self.kind = kind
    }
}

public enum CameraHostCatalog {
    public static func authorization() -> CameraHostAuthorization {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: .authorized
        case .denied: .denied
        case .restricted: .restricted
        case .notDetermined: .notDetermined
        @unknown default: .restricted
        }
    }

    /// Requests access only when a source is being prepared. Discovery remains side-effect free.
    public static func requestAuthorizationIfNeeded() async -> CameraHostAuthorization {
        guard authorization() == .notDetermined else { return authorization() }
        _ = await withCheckedContinuation { continuation in
            AVCaptureDevice.requestAccess(for: .video) { granted in
                continuation.resume(returning: granted)
            }
        }
        return authorization()
    }

    public static func devices() -> [CameraHostDevice] {
        discoverySession().devices.map { device in
            CameraHostDevice(
                id: device.uniqueID,
                name: device.localizedName,
                kind: kind(of: device)
            )
        }
    }

    public static func defaultDeviceID() -> String? {
        AVCaptureDevice.default(for: .video)?.uniqueID
    }

    /// A signal each time a Mac camera is plugged in or out (USB, Continuity Camera coming in
    /// range), until the stream's consumer stops: the discovery session's `devices` changes by
    /// key-value observing, no read in between. The camera grant has
    /// no notification: a change made in System Settings is not signalled.
    public static func changes() -> AsyncStream<Void> {
        let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let session = discoverySession()
        let observation = session.observe(\.devices, options: [.new]) { _, _ in
            continuation.yield()
        }
        let holder = CameraDiscoveryObservation(session: session, observation: observation)
        continuation.onTermination = { @Sendable _ in holder.invalidate() }
        return changes
    }

    private static func discoverySession() -> AVCaptureDevice.DiscoverySession {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [
                .builtInWideAngleCamera,
                .external,
                .continuityCamera,
                .deskViewCamera,
            ],
            mediaType: .video,
            position: .unspecified
        )
    }

    private static func kind(of device: AVCaptureDevice) -> CameraHostDevice.Kind {
        if device.transportType == 0x7669_7274 { return .virtual } // CoreMediaIO 'virt'
        switch device.deviceType {
        case .builtInWideAngleCamera: return .builtIn
        case .continuityCamera: return .continuity
        case .deskViewCamera: return .deskView
        default: return .external
        }
    }
}

/// Keeps a discovery session and its `devices` observation alive for one change stream.
private final class CameraDiscoveryObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var session: AVCaptureDevice.DiscoverySession?
    private var observation: NSKeyValueObservation?

    init(session: AVCaptureDevice.DiscoverySession, observation: NSKeyValueObservation) {
        self.session = session
        self.observation = observation
    }

    func invalidate() {
        lock.lock()
        let observation = self.observation
        self.observation = nil
        session = nil
        lock.unlock()
        observation?.invalidate()
    }
}

private final class CameraWebcamFrameDelegate: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let fit: CameraFrameFit
    private let mirror: Bool
    private let geometry: CameraPixelGeometry
    private let arena: CameraFrameArena
    private let ciContext = CIContext(options: nil)
    private let state: CameraWebcamProducerState

    init(
        fit: CameraFrameFit,
        mirror: Bool = false,
        geometry: CameraPixelGeometry,
        arena: CameraFrameArena,
        state: CameraWebcamProducerState
    ) {
        self.fit = fit
        self.mirror = mirror
        self.geometry = geometry
        self.arena = arena
        self.state = state
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cgImage = ciContext.createCGImage(image, from: image.extent) else { return }
        do {
            let frame = try CameraFrameComposer.compose(cgImage, geometry: geometry, fit: fit, mirror: mirror)
            try arena.publish(width: frame.width, height: frame.height, bgra: frame.bgra)
            state.recordFrame()
        } catch {
            state.recordFailure(String(describing: error))
        }
    }
}

final class CameraWebcamProducerState: @unchecked Sendable {
    // Safety invariant for `@unchecked Sendable`: `health` is the only mutable field and every
    // read/write is guarded by `lock`. AVFoundation's serial callback queue owns frame processing;
    // capture notifications arrive on whatever thread posts them. `signal` is itself Sendable.
    private let lock = NSLock()
    private var health: CameraProducerHealth = .idle
    /// Fires on each change the producer makes on its own: running to failed (a decode error, a
    /// capture runtime error, the camera unplugged) and failed back to running (frames again).
    let signal = ChangeSignal<Int>()

    func read() -> CameraProducerHealth { lock.withLock { health } }
    func setRunning() { lock.withLock { health = .running(lastFrameAt: nil) } }
    func setIdle() { lock.withLock { health = .idle } }

    /// A frame reached the arena. Ignored once stopped (a frame still in flight during `stop`).
    func recordFrame() {
        let recovered = lock.withLock { () -> Bool in
            switch health {
            case .idle:
                return false
            case .running:
                health = .running(lastFrameAt: .now)
                return false
            case .failed:
                health = .running(lastFrameAt: .now)
                return true
            }
        }
        if recovered { signal.notifyAll() }
    }

    /// The producer failed on its own. The first failure is kept (a runtime error is followed by
    /// the session stopping); a failure after `stop` began is the stop itself and is ignored.
    func recordFailure(_ message: String) {
        let failed = lock.withLock { () -> Bool in
            guard case .running = health else { return false }
            health = .failed(message)
            return true
        }
        if failed { signal.notifyAll() }
    }
}

public actor CameraWebcamProducer: CameraFrameProducing {
    private let deviceID: String?
    private let fit: CameraFrameFit
    private let mirror: Bool
    private let geometry: CameraPixelGeometry
    private let arena: CameraFrameArena
    private let callbackQueue = DispatchQueue(label: "br.com.trail.camera.webcam.frames")
    private let sharedState = CameraWebcamProducerState()
    private var session: AVCaptureSession?
    private var output: AVCaptureVideoDataOutput?
    private var delegate: CameraWebcamFrameDelegate?
    private var preparedDeviceID: String?
    /// Capture notifications of the running session and its device (`healthChanges`).
    private var captureObservers: [any NSObjectProtocol] = []

    public init(
        deviceID: String?,
        fit: CameraFrameFit,
        mirror: Bool = false,
        geometry: CameraPixelGeometry,
        arena: CameraFrameArena
    ) {
        self.deviceID = deviceID
        self.fit = fit
        self.mirror = mirror
        self.geometry = geometry
        self.arena = arena
    }

    public func prepare() async throws {
        let authorization = await CameraHostCatalog.requestAuthorizationIfNeeded()
        guard authorization == .authorized else {
            throw IOSCameraRuntimeError.hostCameraUnauthorized(authorization)
        }
        let device: AVCaptureDevice?
        if let deviceID {
            device = AVCaptureDevice(uniqueID: deviceID)
        } else {
            device = AVCaptureDevice.default(for: .video)
        }
        guard let device else {
            throw IOSCameraRuntimeError.invalidSource(
                deviceID.map { "Host camera '\($0)' was not found" } ?? "No host camera is available"
            )
        }
        preparedDeviceID = device.uniqueID
    }

    public func start() async throws {
        if session != nil { return }
        if preparedDeviceID == nil { try await prepare() }
        guard let preparedDeviceID,
              let device = AVCaptureDevice(uniqueID: preparedDeviceID)
        else {
            throw IOSCameraRuntimeError.invalidSource("The prepared host camera is no longer available")
        }

        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            throw IOSCameraRuntimeError.producerFailed(error.localizedDescription)
        }
        let candidate = AVCaptureSession()
        candidate.beginConfiguration()
        guard candidate.canAddInput(input) else {
            candidate.commitConfiguration()
            throw IOSCameraRuntimeError.producerFailed("Capture session rejected host camera input")
        }
        candidate.addInput(input)

        let videoOutput = AVCaptureVideoDataOutput()
        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        let frameDelegate = CameraWebcamFrameDelegate(
            fit: fit,
            mirror: mirror,
            geometry: geometry,
            arena: arena,
            state: sharedState
        )
        videoOutput.setSampleBufferDelegate(frameDelegate, queue: callbackQueue)
        guard candidate.canAddOutput(videoOutput) else {
            videoOutput.setSampleBufferDelegate(nil, queue: nil)
            candidate.commitConfiguration()
            throw IOSCameraRuntimeError.producerFailed("Capture session rejected BGRA output")
        }
        candidate.addOutput(videoOutput)
        candidate.commitConfiguration()

        delegate = frameDelegate
        output = videoOutput
        session = candidate
        sharedState.setRunning()
        captureObservers = Self.observeCapture(
            session: candidate,
            device: device,
            state: sharedState
        )
        candidate.startRunning()
        guard candidate.isRunning else {
            await stop()
            throw IOSCameraRuntimeError.producerFailed("Host camera capture did not start")
        }
    }

    public func stop() async {
        // Idle first: the session stopping below, and a frame still in flight, are not failures.
        sharedState.setIdle()
        let center = NotificationCenter.default
        for observer in captureObservers { center.removeObserver(observer) }
        captureObservers.removeAll()
        guard let activeSession = session else { return }
        output?.setSampleBufferDelegate(nil, queue: nil)
        activeSession.stopRunning()
        callbackQueue.sync {}
        session = nil
        output = nil
        delegate = nil
        sharedState.setIdle()
    }

    public func health() -> CameraProducerHealth {
        sharedState.read()
    }

    public nonisolated func healthChanges() -> AsyncStream<Void> {
        sharedState.signal.changes()
    }

    /// The host-side ways a running capture dies without Trail asking: a runtime error, an
    /// interruption (another app took the camera), the session stopping by itself (sleep, lock),
    /// and the camera being unplugged. Each records a failure, which `healthChanges` signals.
    private static func observeCapture(
        session: AVCaptureSession,
        device: AVCaptureDevice,
        state: CameraWebcamProducerState
    ) -> [any NSObjectProtocol] {
        let center = NotificationCenter.default
        let cameraName = device.localizedName
        return [
            center.addObserver(
                forName: AVCaptureSession.runtimeErrorNotification,
                object: session,
                queue: nil
            ) { notification in
                let error = notification.userInfo?[AVCaptureSessionErrorKey] as? NSError
                state.recordFailure(
                    "Host camera capture failed: \(error?.localizedDescription ?? "unknown error")"
                )
            },
            center.addObserver(
                forName: AVCaptureSession.wasInterruptedNotification,
                object: session,
                queue: nil
            ) { _ in
                state.recordFailure("Host camera capture was interrupted")
            },
            center.addObserver(
                forName: AVCaptureSession.didStopRunningNotification,
                object: session,
                queue: nil
            ) { _ in
                state.recordFailure("Host camera capture stopped")
            },
            center.addObserver(
                forName: AVCaptureDevice.wasDisconnectedNotification,
                object: device,
                queue: nil
            ) { _ in
                state.recordFailure("Host camera '\(cameraName)' was disconnected")
            },
        ]
    }
}
