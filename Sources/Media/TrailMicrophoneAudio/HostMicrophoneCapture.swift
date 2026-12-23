import AVFoundation
import CoreAudio
import CoreMedia
import Foundation
import Synchronization
import TrailLogging
import TrailRuntime
import TrailTools

/// One of the Mac's inputs (its default one unless told otherwise) as headerless, mono, signed
/// 16-bit PCM at 48 kHz.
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
    private static let inputGone = TrailError(
        code: .targetNotFound, message: "That input is no longer connected to the Mac. Choose another one from get_microphone.",
        details: [.init(key: "field", value: "input")]
    )

    /// The Mac's audio inputs as macOS names them, without `excluded` IDs. Read from Core Audio, never
    /// AVFoundation: listing capture devices there can show the system's microphone prompt, which only
    /// an explicit choice of the Mac's microphone may do.
    public static func inputs(excluding excluded: Set<String>) -> [MicrophoneInput] {
        CoreAudioDevices.devices().compactMap { device in
            guard CoreAudioDevices.hasInput(device), let uid = CoreAudioDevices.string(device, kAudioDevicePropertyDeviceUID),
                  !excluded.contains(uid) else { return nil }
            return MicrophoneInput(id: uid, name: CoreAudioDevices.string(device, kAudioObjectPropertyName) ?? uid)
        }
    }

    /// The input macOS records from by default, by its Core Audio UID (the ID a capture opens).
    public static var defaultInput: String? {
        CoreAudioDevices.defaultInput().flatMap { CoreAudioDevices.string($0, kAudioDevicePropertyDeviceUID) }
    }

    /// Signals each input plugged in or out and each change of the default input.
    public static func inputChanges() -> AsyncStream<Void> {
        let (stream, sink) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let watch = HostAudioDeviceWatch { sink.yield() }
        sink.onTermination = { _ in watch.stop() }
        return stream
    }
    private let recording = Mutex<Recording?>(nil)

    /// Starts capturing at once. `onPCM` runs on a serial queue, in capture order; `onFailure` runs
    /// once if the capture stops on its own (the device was unplugged, the session was interrupted).
    /// Never asks for access: a recording on the device can begin long after the choice.
    public init(
        input: String? = nil,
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
            $0 = try Self.start(input: input, onPCM: onPCM, failed: failed)
        }
    }

    private static func start(
        input: String?,
        onPCM: @escaping @Sendable (Data) -> Void,
        failed: @escaping @Sendable (Notification) -> Void
    ) throws -> Recording {
        let chosen = input.flatMap { AVCaptureDevice(uniqueID: $0) }
        if input != nil, chosen == nil { throw inputGone }
        guard let device = chosen ?? AVCaptureDevice.default(for: .audio) else { throw unavailable }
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
    /// The Mac's inputs through `HostMicrophoneCapture`, without `excluded` IDs (Trail's own
    /// virtual input, which would play the device back to itself).
    public static func mac(excluding excluded: Set<String>) -> HostMicrophone {
        HostMicrophone(
            permission: { HostMicrophoneCapture.permission },
            requestAccess: HostMicrophoneCapture.requestAccess,
            inputs: { HostMicrophoneCapture.inputs(excluding: excluded) },
            defaultInput: { HostMicrophoneCapture.defaultInput },
            changes: { HostMicrophoneCapture.inputChanges() },
            capture: { try HostMicrophoneCapture(input: $0, onFailure: $1, onPCM: $2) }
        )
    }
}

/// Core Audio listeners on the Mac's device list and one of its default devices, removed by `stop()`.
final class HostAudioDeviceWatch: @unchecked Sendable {
    private let selectors: [AudioObjectPropertySelector]
    // Set once in init and only read after; Core Audio needs the same block to remove it.
    private let queue = DispatchQueue(label: "trail.microphone.inputs")
    private let listener: AudioObjectPropertyListenerBlock

    init(
        defaultDevice: AudioObjectPropertySelector = kAudioHardwarePropertyDefaultInputDevice,
        onChange: @escaping @Sendable () -> Void
    ) {
        selectors = [kAudioHardwarePropertyDevices, defaultDevice]
        listener = { _, _ in onChange() }
        for selector in selectors {
            var address = Self.address(selector)
            let status = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
            if status != noErr {
                TrailLogger(.media, "microphone").debug("Could not follow the Mac's audio devices", ["status": .public(Int(status))])
            }
        }
    }

    func stop() {
        for selector in selectors {
            var address = Self.address(selector)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
        }
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }
}

/// Core Audio reads of the Mac's devices. Reading properties never touches audio, so it never asks
/// for microphone access.
enum CoreAudioDevices {
    static func devices() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &devices) == noErr else { return [] }
        return devices
    }

    static func defaultInput() -> AudioDeviceID? { defaultDevice(kAudioHardwarePropertyDefaultInputDevice) }

    static func defaultDevice(_ selector: AudioObjectPropertySelector) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { return nil }
        return device
    }

    static func hasInput(_ device: AudioDeviceID) -> Bool { hasStreams(device, kAudioObjectPropertyScopeInput) }

    static func hasStreams(_ device: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams, mScope: scope, mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr && size > 0
    }

    static func isBluetooth(_ device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr else { return false }
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    static func string(_ device: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}
