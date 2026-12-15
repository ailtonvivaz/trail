import AVFoundation
import Foundation
import Synchronization
import TrailLogging
import TrailRuntime
import TrailTools

/// File and speech sources deliver headerless, mono, signed 16-bit PCM at 48 kHz, the format both the
/// iOS Simulator's Trail Microphone and the Android Runner's virtual microphone play.
public enum MicrophoneAudio {
    public static let sampleRate = 48_000
    static let maximumBytes = 5 * 60 * sampleRate * MemoryLayout<Int16>.size
    /// Half a second of silence before the audio.
    static let leadInBytes = sampleRate / 2 * MemoryLayout<Int16>.size

    /// Seconds of prepared audio.
    public static func duration(of pcm: Data) -> Double {
        Double(pcm.count / MemoryLayout<Int16>.size) / Double(sampleRate)
    }

    /// The audio of a file or speech selection; empty for any other source (silence).
    ///
    /// The audio starts after half a second of silence: a recording begins with a pause before a
    /// person speaks, and a speech recognizer needs a moment before it hears. Audio that starts on
    /// its first sample, as a voice does, loses its first word.
    public static func prepare(_ selection: MicrophoneSelection) async throws -> Data {
        let audio = try await source(selection)
        return audio.isEmpty ? audio : Data(count: leadInBytes) + audio
    }

    private static func source(_ selection: MicrophoneSelection) async throws -> Data {
        switch selection.source {
        case "file":
            guard let path = selection.path else {
                throw TrailError(code: .invalidArgument, message: "Provide an absolute path to an audio file on the host.")
            }
            return try await file(path: path)
        case "speech":
            guard let text = selection.text else {
                throw TrailError(code: .invalidArgument, message: "Enter the text to speak.")
            }
            return try await speech(text: text, voice: selection.voice, language: selection.language)
        default:
            return Data()
        }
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
            TrailLogger(.media, "microphone").debug("Could not read audio file", ["error.type": .type(of: error)])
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
