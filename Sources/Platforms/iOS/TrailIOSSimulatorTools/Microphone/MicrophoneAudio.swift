import AVFoundation
import Foundation
import Synchronization
import TrailLogging
import TrailRuntime

/// All sources deliver headerless, mono, signed 16-bit PCM at 48 kHz.
public enum MicrophoneAudio {
    static let sampleRate = 48_000
    static let maximumBytes = 5 * 60 * sampleRate * MemoryLayout<Int16>.size

    public static var permission: String {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: "authorized"
        case .notDetermined: "notDetermined"
        case .restricted: "restricted"
        case .denied: "denied"
        @unknown default: "restricted"
        }
    }

    /// Only an explicit choice of the Mac microphone may enter this path.
    static func prepareHost() async throws -> HostMicrophoneCapture.Prepared {
        try Task.checkCancellation()
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        }
        try Task.checkCancellation()
        try checkHostAccess()
        return try HostMicrophoneCapture.Prepared()
    }

    private static func checkHostAccess() throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw TrailError(
                code: .forbidden,
                message: "Allow microphone access in System Settings, then try again.",
                details: [.init(key: "reason", value: "microphone_permission_denied")]
            )
        }
    }

    // A guest recording may begin long after the user selected the source.
    // Never trigger a new permission prompt in response to an app event.
    static func startHost(
        prepared: HostMicrophoneCapture.Prepared? = nil,
        onFailure: @escaping @Sendable () -> Void,
        onPCM: @escaping @Sendable (Data) -> Void
    ) throws -> HostMicrophoneCapture {
        try checkHostAccess()
        return try HostMicrophoneCapture(prepared: prepared, onFailure: onFailure, onPCM: onPCM)
    }

    public static func file(path: String) async throws -> Data {
        try Task.checkCancellation()
        let url = URL(fileURLWithPath: path)
        do {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw invalidFile
            }
            let file = try AVAudioFile(forReading: url)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096) else {
                throw invalidFile
            }
            var renderer = MicrophonePCMRenderer()
            // AVAudioFile can throw eofErr on a read past the final partial buffer.
            while file.framePosition < file.length {
                try Task.checkCancellation()
                let remaining = file.length - file.framePosition
                try file.read(into: buffer, frameCount: AVAudioFrameCount(min(remaining, Int64(buffer.frameCapacity))))
                guard buffer.frameLength > 0 else { break }
                try renderer.append(buffer)
            }
            return try renderer.finish()
        } catch let error as TrailError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            TrailLogger(.ios, "microphone").debug("Could not read audio file", ["error.type": .type(of: error)])
            throw invalidFile
        }
    }

    private static let invalidFile = TrailError(
        code: .invalidArgument, message: "Choose a readable audio file on the Mac."
    )

    public static func speech(text: String, voice: String?, language: String?) async throws -> Data {
        try Task.checkCancellation()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TrailError(code: .invalidArgument, message: "Enter the text to speak.")
        }
        let utterance = AVSpeechUtterance(string: text)
        if let voice {
            let available = AVSpeechSynthesisVoice.speechVoices()
            guard let match = available.first(where: { $0.identifier == voice })
                ?? available.first(where: { $0.name == voice && (language == nil || $0.language == language) })
            else {
                throw TrailError(code: .invalidArgument, message: "Choose a voice installed on the Mac.")
            }
            utterance.voice = match
        } else if let language {
            guard let match = AVSpeechSynthesisVoice(language: language) else {
                throw TrailError(code: .invalidArgument, message: "Choose an available speech language.")
            }
            utterance.voice = match
        }

        let synthesizer = AVSpeechSynthesizer()
        let result = SpeechAudioResult()
        synthesizer.delegate = result
        defer {
            synthesizer.delegate = nil
            synthesizer.stopSpeaking(at: .immediate)
        }
        synthesizer.write(utterance) { buffer in result.receive(buffer) }
        // An unavailable speech service may never send its terminal buffer.
        let timeout = Task {
            try await ContinuousRuntimeClock().sleep(for: .seconds(60))
            result.continuation.finish(throwing: TrailError(code: .timeout, message: "Speech synthesis timed out."))
        }
        defer { timeout.cancel() }
        for try await data in result.stream {
            try Task.checkCancellation()
            return data
        }
        throw CancellationError()
    }
}

/// A converter belongs to a single utterance or file. Keep the resampler's state across
/// buffers, then drain the delayed frames exactly once at the end of the input.
struct MicrophonePCMRenderer {
    private var converter: AVAudioConverter?
    private var data = Data()

    mutating func append(_ buffer: AVAudioPCMBuffer) throws {
        guard buffer.frameLength > 0 else { return }
        if converter == nil {
            guard let output = AVAudioFormat(
                commonFormat: .pcmFormatInt16, sampleRate: Double(MicrophoneAudio.sampleRate),
                channels: 1, interleaved: true
            ) else { throw Self.invalidFormat }
            converter = AVAudioConverter(from: buffer.format, to: output)
            converter?.downmix = true
            converter?.dither = false
        }
        guard converter?.inputFormat == buffer.format else { throw Self.invalidFormat }
        try convert(buffer)
    }

    mutating func finish() throws -> Data {
        if converter != nil { try convert(nil) }
        guard !data.isEmpty else {
            throw TrailError(code: .invalidArgument, message: "The microphone source contains no audio.")
        }
        return data
    }

    private mutating func convert(_ buffer: AVAudioPCMBuffer?) throws {
        guard let converter,
              let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: 4096)
        else { throw Self.invalidFormat }
        var supplied = false
        while true {
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, inputStatus in
                guard let buffer else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                if supplied {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                supplied = true
                inputStatus.pointee = .haveData
                return buffer
            }
            guard status != .error else { throw Self.invalidFormat }
            if output.frameLength > 0, let samples = output.int16ChannelData {
                let count = Int(output.frameLength) * MemoryLayout<Int16>.size
                guard data.count + count <= MicrophoneAudio.maximumBytes else {
                    throw TrailError(code: .invalidArgument, message: "Choose audio up to 5 minutes long.")
                }
                data.append(Data(bytes: samples[0], count: count))
            }
            guard status == .haveData else { break }
            guard output.frameLength > 0 else { throw Self.invalidFormat }
        }
    }

    private static let invalidFormat = TrailError(
        code: .invalidArgument, message: "This audio format can’t be converted to microphone input."
    )
}

private final class SpeechAudioResult: NSObject, AVSpeechSynthesizerDelegate, Sendable {
    let stream: AsyncThrowingStream<Data, any Error>
    let continuation: AsyncThrowingStream<Data, any Error>.Continuation
    private let renderer = Mutex<MicrophonePCMRenderer?>(MicrophonePCMRenderer())

    override init() {
        (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        super.init()
    }

    func receive(_ buffer: AVAudioBuffer) {
        guard let pcm = buffer as? AVAudioPCMBuffer else {
            continuation.finish(throwing: TrailError(
                code: .capabilityUnavailable, message: "The selected voice did not provide PCM audio."
            ))
            return
        }
        if pcm.frameLength == 0 {
            finish()
            return
        }
        do {
            try renderer.withLock { try $0?.append(pcm) }
        } catch {
            continuation.finish(throwing: error)
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        finish()
    }

    private func finish() {
        do {
            let data = try renderer.withLock { renderer in
                defer { renderer = nil }
                return try renderer?.finish()
            }
            if let data {
                continuation.yield(data)
                continuation.finish()
            }
        } catch {
            continuation.finish(throwing: error)
        }
    }
}

/// Owns a single capture. Dropping the handle also releases the microphone.
public final class HostMicrophoneCapture: Sendable {
    /// Configure AVFoundation on selection. No delegate or running session exists
    /// until the app opens its reader and the permission has been checked again.
    final class Prepared: Sendable {
        private let configuration: Mutex<Configuration?>

        fileprivate init() throws {
            configuration = Mutex(try HostMicrophoneCapture.prepare())
        }

        fileprivate func take() -> sending Configuration? {
            configuration.withLock { value in
                let result = value
                value = nil
                return result
            }
        }
    }

    fileprivate struct Configuration {
        let device: AVCaptureDevice
        let session: AVCaptureSession
        let output: AVCaptureAudioDataOutput
    }

    private struct Recording {
        let session: AVCaptureSession
        let output: AVCaptureAudioDataOutput
        let delegate: MicrophoneSampleDelegate
        let observers: [any NSObjectProtocol]
    }

    private let recording = Mutex<Recording?>(nil)

    fileprivate init(
        prepared: Prepared?,
        onFailure: @escaping @Sendable () -> Void,
        onPCM: @escaping @Sendable (Data) -> Void
    ) throws {
        // AVFoundation can post several notifications for one failure. Finish once,
        // outside the notification stack on which the session may still be locked.
        let failed: @Sendable (Notification) -> Void = { [weak self] _ in
            DispatchQueue.global().async { [weak self] in
                if self?.stopIfRunning() == true { onFailure() }
            }
        }
        try recording.withLock {
            $0 = try Self.start(prepared: prepared, onPCM: onPCM, failed: failed)
        }
    }

    private static let unavailable = TrailError(code: .capabilityUnavailable, message: "The Mac microphone is unavailable.")

    private static func prepare() throws -> Configuration {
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
        return Configuration(device: device, session: session, output: output)
    }

    private static func start(
        prepared: Prepared?,
        onPCM: @escaping @Sendable (Data) -> Void,
        failed: @escaping @Sendable (Notification) -> Void
    ) throws -> Recording {
        let configuration: Configuration
        if let prepared = prepared?.take(), prepared.device.isConnected,
           prepared.device.uniqueID == AVCaptureDevice.default(for: .audio)?.uniqueID {
            configuration = prepared
        } else {
            configuration = try prepare()
        }
        let (device, session, output) = (configuration.device, configuration.session, configuration.output)
        let delegate = MicrophoneSampleDelegate(onPCM: onPCM)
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

private final class MicrophoneSampleDelegate: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    let queue = DispatchQueue(label: "trail.microphone.samples")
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
