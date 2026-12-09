import CoreGraphics
import CoreVideo
import CryptoKit
import Foundation
import ImageIO
import IOSurface
import Synchronization
import TrailRuntime
import UniformTypeIdentifiers

protocol IOSSimulatorScreenshotCapturing: Sendable {
    /// Establishes and retains the SimulatorKit framebuffer connection for this Session generation.
    func prepare() async throws
    func capture(geometrySeed: ScreenGeometry) async throws -> PlatformScreenshot
    func shutdown() async
}

/// Session-scoped screenshot source backed by the same native SimulatorKit display surface used
/// by the live mirror. The source owns independent callback UUIDs and remains warm until Session
/// teardown, so repeated screenshots pay only the IOSurface copy and lossless PNG encode.
final class IOSSimulatorScreenshotProvider: IOSSimulatorScreenshotCapturing, Sendable {
    private struct State {
        var started = false
        var closed = false
        var latestFrame: IOSSimulatorFramebuffer?
    }

    private let workQueue: DispatchQueue
    private let source: any IOSSimulatorFramebufferSourcing
    private let encoder: IOSSimulatorScreenshotPNGEncoder
    private let state = Mutex(State())

    convenience init(deviceUDID: String) {
        let queue = DispatchQueue(
            label: "dev.trail.ios-simulator.screenshot.\(deviceUDID)",
            qos: .userInitiated
        )
        self.init(
            workQueue: queue,
            source: IOSSimulatorFramebufferSource(
                deviceUDID: deviceUDID,
                callbackQueue: queue,
                backend: SimulatorKitFramebufferBackend()
            )
        )
    }

    init(
        workQueue: DispatchQueue,
        source: any IOSSimulatorFramebufferSourcing,
        encoder: IOSSimulatorScreenshotPNGEncoder = .init()
    ) {
        self.workQueue = workQueue
        self.source = source
        self.encoder = encoder
    }

    deinit {
        // `IOSSimulatorFramebufferSource.stop()` is synchronized and idempotent. This is the
        // last-resort ownership fence when setup fails before the Session can call `shutdown()`.
        source.stop()
    }

    func prepare() async throws {
        _ = try await perform(
            failureMessage: "The iOS Simulator screenshot source could not be prepared."
        ) { [self] in
            try startIfNeeded()
        }
    }

    /// A multi-panel seed names the lit panel by its native shape: the source binds to that
    /// panel first, in its own step, so the panel's current frame is delivered (on the same
    /// serial queue) before the capture reads it.
    func capture(geometrySeed: ScreenGeometry) async throws -> PlatformScreenshot {
        let panel = geometrySeed.display.flatMap { $0.isFoldable ? $0.nativePixelSize : nil }
        if let panel {
            try await perform(
                failureMessage: "The iOS Simulator screenshot panel could not be selected."
            ) { [self] in
                try startIfNeeded()
                source.select(nativePixelSize: panel, onUnselectedDamage: nil)
            }
        }
        return try await perform(
            failureMessage: "The iOS Simulator screenshot could not be captured."
        ) { [self] in
            try startIfNeeded()
            let frame = try state.withLock { state in
                guard !state.closed else {
                    throw TrailError(
                        code: .cancelled,
                        message: "The iOS Simulator screenshot source is closed."
                    )
                }
                guard let latestFrame = state.latestFrame else {
                    throw TrailError(
                        code: .deviceChanged,
                        message: "The iOS Simulator framebuffer is temporarily unavailable.",
                        retryable: true
                    )
                }
                return latestFrame
            }
            if let panel, !IOSSimulatorFramebufferSource.matches(frame, panel) {
                throw TrailError(
                    code: .deviceChanged,
                    message: "The iOS Simulator lit panel changed during the screenshot.",
                    retryable: true
                )
            }
            return try encoder.encode(frame: frame, geometrySeed: geometrySeed)
        }
    }

    func shutdown() async {
        await withCheckedContinuation { continuation in
            workQueue.async { [self] in
                let shouldStop = state.withLock { state -> Bool in
                    guard !state.closed else { return false }
                    state.closed = true
                    state.latestFrame = nil
                    defer { state.started = false }
                    return state.started
                }
                if shouldStop { source.stop() }
                continuation.resume()
            }
        }
    }

    private func startIfNeeded() throws {
        dispatchPrecondition(condition: .onQueue(workQueue))
        let shouldStart = try state.withLock { state -> Bool in
            guard !state.closed else {
                throw TrailError(
                    code: .cancelled,
                    message: "The iOS Simulator screenshot source is closed."
                )
            }
            guard !state.started else { return false }
            state.started = true
            return true
        }
        guard shouldStart else { return }

        do {
            try source.start(
                onFrame: { [weak self] frame in
                    self?.state.withLock { state in
                        guard state.started, !state.closed else { return }
                        state.latestFrame = frame
                    }
                },
                onTerminal: { [weak self] error in
                    guard let self else { return }
                    state.withLock { state in
                        state.started = false
                        state.latestFrame = nil
                    }
                    IOSSimulatorLog.runtime.debug(
                        "iOS Simulator screenshot framebuffer ended; code=\(error.code, privacy: .public)"
                    )
                }
            )
            guard state.withLock({ $0.latestFrame != nil }) else {
                source.stop()
                state.withLock { $0.started = false }
                throw TrailError(
                    code: .deviceChanged,
                    message: "The iOS Simulator screenshot source produced no current frame.",
                    retryable: true
                )
            }
        } catch {
            state.withLock { state in
                state.started = false
                state.latestFrame = nil
            }
            throw error
        }
    }

    private func perform<Value: Sendable>(
        failureMessage: String,
        operation: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let wait = IOSSimulatorScreenshotOperationWait<Value>()
        return try await withTaskCancellationHandler {
            let result: Result<Value, TrailError> = await withCheckedContinuation { continuation in
                wait.install(continuation)
                guard !wait.isFinished else { return }
                workQueue.async {
                    guard !wait.isFinished else { return }
                    do {
                        wait.finish(with: .success(try operation()))
                    } catch {
                        wait.finish(with: .failure(Self.map(error, message: failureMessage)))
                    }
                }
            }
            return try result.get()
        } onCancel: {
            wait.finish(with: .failure(TrailError(
                code: .cancelled,
                message: "The iOS Simulator screenshot operation was cancelled."
            )))
        }
    }

    private static func map(_ error: any Error, message: String) -> TrailError {
        if let trailError = error as? TrailError { return trailError }
        if error is CancellationError {
            return TrailError(code: .cancelled, message: message)
        }
        return TrailError(
            code: .hostTransportUnavailable,
            message: message,
            retryable: true,
            details: [.init(key: "cause", value: String(describing: error))]
        )
    }
}

struct IOSSimulatorScreenshotPNGEncoder: Sendable {
    private static let maximumRawByteCount = 128 * 1_024 * 1_024

    func encode(
        frame: IOSSimulatorFramebuffer,
        geometrySeed: ScreenGeometry
    ) throws -> PlatformScreenshot {
        let pixels = try copyPixels(from: frame)
        let turns = Self.uprightQuarterTurns(for: frame, seed: geometrySeed)
        let png = try encodePNG(
            pixels: pixels,
            width: frame.width,
            height: frame.height,
            clockwiseQuarterTurns: turns
        )
        let geometry = turns == 0 ? try geometry(for: frame, seed: geometrySeed) : geometrySeed
        let digest = SHA256.hash(data: png)
            .map { String(format: "%02x", $0) }
            .joined()
        return try PlatformScreenshot(png: png, geometry: geometry, sha256: digest)
    }

    private func copyPixels(from frame: IOSSimulatorFramebuffer) throws -> Data {
        guard frame.width > 0, frame.height > 0,
              IOSurfaceGetPixelFormat(frame.surface) == kCVPixelFormatType_32BGRA,
              IOSurfaceGetBytesPerElement(frame.surface) == 4
        else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iOS Simulator screenshot surface is not BGRA8888."
            )
        }
        let rowProduct = frame.width.multipliedReportingOverflow(by: 4)
        guard !rowProduct.overflow else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The iOS Simulator screenshot row size overflowed."
            )
        }
        let bytesPerRow = rowProduct.partialValue
        let payloadProduct = bytesPerRow.multipliedReportingOverflow(by: frame.height)
        guard !payloadProduct.overflow,
              payloadProduct.partialValue <= Self.maximumRawByteCount,
              IOSurfaceGetBytesPerRow(frame.surface) >= bytesPerRow
        else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iOS Simulator screenshot surface exceeds the bounded pixel payload."
            )
        }

        var surfaceSeed: UInt32 = 0
        guard IOSurfaceLock(frame.surface, .readOnly, &surfaceSeed) == kIOReturnSuccess else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The iOS Simulator screenshot surface could not be locked.",
                retryable: true
            )
        }

        var pixels = Data(count: payloadProduct.partialValue)
        let sourceBase = IOSurfaceGetBaseAddress(frame.surface)
        let sourceBytesPerRow = IOSurfaceGetBytesPerRow(frame.surface)
        pixels.withUnsafeMutableBytes { destination in
            guard let destinationBase = destination.baseAddress else { return }
            for row in 0 ..< frame.height {
                memcpy(
                    destinationBase.advanced(by: row * bytesPerRow),
                    sourceBase.advanced(by: row * sourceBytesPerRow),
                    bytesPerRow
                )
            }
        }
        guard IOSurfaceUnlock(frame.surface, .readOnly, &surfaceSeed) == kIOReturnSuccess else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The iOS Simulator screenshot surface could not be unlocked.",
                retryable: true
            )
        }
        return pixels
    }

    /// A panel's frame is usually laid out upright already; one in the panel's native shape is
    /// turned by the display's `contentRotation`. Only a quarter turn is visible in the shape, so
    /// a frame of the upright shape is taken as upright.
    static func uprightQuarterTurns(
        for frame: IOSSimulatorFramebuffer,
        seed: ScreenGeometry
    ) -> Int {
        guard let display = seed.display, let upright = seed.pixelSize,
              display.contentRotation % 2 == 1
        else { return 0 }
        let tolerance = IOSSimulatorFramebufferSource.panelSizeTolerance
        let isUpright = abs(frame.width - upright.width) <= tolerance
            && abs(frame.height - upright.height) <= tolerance
        return isUpright ? 0 : display.contentRotation
    }

    private func encodePNG(
        pixels: Data,
        width: Int,
        height: Int,
        clockwiseQuarterTurns: Int
    ) throws -> Data {
        let bytesPerRow = width * 4
        guard let provider = CGDataProvider(data: pixels as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let native = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: CGBitmapInfo.byteOrder32Little.union(
                      CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)
                  ),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ),
              let image = Self.rotated(native, clockwiseQuarterTurns: clockwiseQuarterTurns)
        else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The iOS Simulator screenshot image could not be materialized."
            )
        }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The iOS Simulator screenshot PNG encoder is unavailable."
            )
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The iOS Simulator screenshot PNG could not be finalized."
            )
        }
        return output as Data
    }

    /// `image` turned clockwise by `turns` quarter turns; itself when no turn is needed.
    static func rotated(_ image: CGImage, clockwiseQuarterTurns turns: Int) -> CGImage? {
        let turns = ((turns % 4) + 4) % 4
        guard turns != 0 else { return image }
        let width = turns % 2 == 1 ? image.height : image.width
        let height = turns % 2 == 1 ? image.width : image.height
        guard let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
                      | CGImageAlphaInfo.premultipliedFirst.rawValue
              )
        else { return nil }
        // Core Graphics is y-up: a clockwise turn on screen is a negative angle here.
        context.translateBy(x: CGFloat(width) / 2, y: CGFloat(height) / 2)
        context.rotate(by: -CGFloat(turns) * .pi / 2)
        context.draw(
            image,
            in: CGRect(
                x: -CGFloat(image.width) / 2,
                y: -CGFloat(image.height) / 2,
                width: CGFloat(image.width),
                height: CGFloat(image.height)
            )
        )
        return context.makeImage()
    }

    private func geometry(
        for frame: IOSSimulatorFramebuffer,
        seed: ScreenGeometry
    ) throws -> ScreenGeometry {
        if seed.pixelSize?.width == frame.width,
           seed.pixelSize?.height == frame.height
        {
            return seed
        }
        return try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(
                x: 0,
                y: 0,
                width: Double(frame.width) / seed.scale,
                height: Double(frame.height) / seed.scale
            ),
            pixelSize: ScreenPixelSize(width: frame.width, height: frame.height),
            scale: seed.scale,
            // A changed surface proves visual orientation, but not which physical side is up.
            devicePhysicalOrientation: nil
        )
    }
}

private final class IOSSimulatorScreenshotOperationWait<Value: Sendable>: Sendable {
    typealias Continuation = CheckedContinuation<Result<Value, TrailError>, Never>

    private enum State {
        case pending
        case waiting(Continuation)
        case finished(Result<Value, TrailError>)
    }

    private let state = Mutex<State>(.pending)

    var isFinished: Bool {
        state.withLock { state in
            if case .finished = state { return true }
            return false
        }
    }

    func install(_ continuation: Continuation) {
        let immediate = state.withLock { state -> Result<Value, TrailError>? in
            switch state {
            case .pending:
                state = .waiting(continuation)
                return nil
            case .waiting:
                preconditionFailure("A screenshot operation continuation can only be installed once.")
            case let .finished(result):
                return result
            }
        }
        if let immediate { continuation.resume(returning: immediate) }
    }

    func finish(with result: Result<Value, TrailError>) {
        let continuation = state.withLock { state -> Continuation? in
            switch state {
            case .pending:
                state = .finished(result)
                return nil
            case let .waiting(continuation):
                state = .finished(result)
                return continuation
            case .finished:
                return nil
            }
        }
        continuation?.resume(returning: result)
    }
}
