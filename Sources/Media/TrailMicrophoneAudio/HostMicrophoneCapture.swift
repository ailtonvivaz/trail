import AVFoundation
import CoreMedia
import Foundation
import Synchronization
import TrailRuntime
import TrailTools

/// The Mac's default input as headerless, mono, signed 16-bit PCM at 48 kHz.
///
/// Access is requested only by `requestAccess()`, which runs on an explicit choice of the Mac's
/// microphone. A capture starts later, when the device records, and only checks that access.
public final class HostMicrophoneCapture: Sendable {
    /// The Mac's microphone authorization; reading it never asks.
    public static var permission: String {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: "authorized"
        case .notDetermined: "notDetermined"
        case .restricted: "restricted"
        case .denied: "denied"
        @unknown default: "restricted"
        }
    }

    /// Only an explicit choice of the Mac's microphone may call this: it can show the system prompt.
    public static func requestAccess() async throws {
        try Task.checkCancellation()
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        }
        try Task.checkCancellation()
        try checkAccess()
    }

    private static func checkAccess() throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw TrailError(
                code: .forbidden,
                message: "Allow microphone access in System Settings, then try again.",
                details: [.init(key: "reason", value: "microphone_permission_denied")]
            )
        }
    }

    private struct Recording {
        let session: AVCaptureSession
        let output: AVCaptureAudioDataOutput
        let delegate: SampleDelegate
        let observers: [any NSObjectProtocol]
    }

    private static let unavailable = TrailError(code: .capabilityUnavailable, message: "The Mac's microphone is unavailable.")
    private let recording = Mutex<Recording?>(nil)

    /// Starts capturing at once. `onPCM` runs on a serial queue, in capture order; `onFailure` runs
    /// once if the capture stops on its own (the device was unplugged, the session was interrupted).
    /// Never asks for access: a recording on the device can begin long after the choice.
    public init(
        onFailure: @escaping @Sendable () -> Void,
        onPCM: @escaping @Sendable (Data) -> Void
    ) throws {
        try Self.checkAccess()
        // AVFoundation can post several notifications for one failure. Finish once, outside the
        // notification stack on which the session may still be locked.
        let failed: @Sendable (Notification) -> Void = { [weak self] _ in
            DispatchQueue.global().async { [weak self] in
                if self?.stopIfRunning() == true { onFailure() }
            }
        }
        try recording.withLock {
            $0 = try Self.start(onPCM: onPCM, failed: failed)
        }
    }

    private static func start(
        onPCM: @escaping @Sendable (Data) -> Void,
        failed: @escaping @Sendable (Notification) -> Void
    ) throws -> Recording {
        guard let device = AVCaptureDevice.default(for: .audio) else { throw unavailable }
        let input = try AVCaptureDeviceInput(device: device)
        let session = AVCaptureSession()
        guard session.canAddInput(input) else { throw unavailable }
        session.addInput(input)
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: MicrophoneAudio.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        guard session.canAddOutput(output) else { throw unavailable }
        session.addOutput(output)
        let delegate = SampleDelegate(onPCM: onPCM)
        output.setSampleBufferDelegate(delegate, queue: delegate.queue)
        let center = NotificationCenter.default
        let observers = [
            center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil, using: failed),
            center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil, using: failed),
            center.addObserver(forName: AVCaptureSession.didStopRunningNotification, object: session, queue: nil, using: failed),
            center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: device, queue: nil, using: failed),
        ]
        session.startRunning()
        guard session.isRunning else {
            for observer in observers { center.removeObserver(observer) }
            output.setSampleBufferDelegate(nil, queue: nil)
            throw unavailable
        }
        return Recording(session: session, output: output, delegate: delegate, observers: observers)
    }

    /// Releases the Mac's microphone. Idempotent.
    public func stop() {
        _ = stopIfRunning()
    }

    private func stopIfRunning() -> Bool {
        recording.withLock { recording in
            guard let current = recording else { return false }
            for observer in current.observers { NotificationCenter.default.removeObserver(observer) }
            current.output.setSampleBufferDelegate(nil, queue: nil)
            current.session.stopRunning()
            recording = nil
            return true
        }
    }

    deinit { stop() }
}

private final class SampleDelegate: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, Sendable {
    let queue = DispatchQueue(label: "trail.microphone.host")
    let onPCM: @Sendable (Data) -> Void

    init(onPCM: @escaping @Sendable (Data) -> Void) {
        self.onPCM = onPCM
    }

    func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
    ) {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        let count = CMBlockBufferGetDataLength(block)
        guard count > 0 else { return }
        var data = Data(count: count)
        let status = data.withUnsafeMutableBytes { bytes -> OSStatus in
            guard let base = bytes.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count, destination: base)
        }
        if status == noErr { onPCM(data) }
    }
}

extension HostMicrophoneCapture: HostMicrophoneRecording {}

extension HostMicrophone {
    /// The Mac's default input through `HostMicrophoneCapture`.
    public static let mac = HostMicrophone(
        permission: { HostMicrophoneCapture.permission },
        requestAccess: HostMicrophoneCapture.requestAccess,
        capture: { try HostMicrophoneCapture(onFailure: $0, onPCM: $1) }
    )
}
