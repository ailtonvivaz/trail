import AVFoundation
import Foundation
import Testing
@testable import TrailIOSSimulatorTools
import TrailRuntime

@Suite("Microphone audio")
struct MicrophoneAudioTests {
    @Test("A mono WAV preserves its first and last samples across a decode boundary")
    func file() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let values = [Int16(8192)] + Array(repeating: Int16(0), count: 4095) + [-8192]
        try writeWAV(values, to: url)
        let pcm = try await MicrophoneAudio.file(path: url.path)
        #expect(pcm == values.withUnsafeBytes { Data($0) })
    }

    @Test("A missing file is reported as invalid input")
    func missingFile() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        await #expect(throws: TrailError(code: .invalidArgument, message: "Choose a readable audio file on the Mac.")) {
            try await MicrophoneAudio.file(path: url.path)
        }
    }

    @Test("Speech with only whitespace is rejected before opening the synthesizer")
    func emptySpeech() async {
        await #expect(throws: TrailError(code: .invalidArgument, message: "Enter the text to speak.")) {
            try await MicrophoneAudio.speech(text: " \n ", voice: nil, language: nil)
        }
    }

    @Test("Cancellation precedes opening a file")
    func cancelledFile() async {
        let task = Task<Void, any Error> {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await MicrophoneAudio.file(path: "")
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test("A cancelled Mac microphone selection stops before checking access or preparing input")
    func cancelledHost() async {
        let task = Task<Void, any Error> {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await MicrophoneAudio.prepareHost()
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test("Resampling 24 kHz audio produces the complete 48 kHz interval")
    func resample() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let input = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2400))
        input.frameLength = input.frameCapacity
        let samples = try #require(input.floatChannelData)
        samples[0].initialize(repeating: 0.5, count: 2400)
        var renderer = MicrophonePCMRenderer()
        try renderer.append(input)
        let output = try renderer.finish()
        #expect(output.count == 4800 * MemoryLayout<Int16>.size)
        let midpoint = output.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4800, as: Int16.self) }
        #expect((16_368...16_400).contains(midpoint))
    }

    @Test("An empty source cannot start injection")
    func emptySource() {
        var renderer = MicrophonePCMRenderer()
        #expect(throws: TrailError(code: .invalidArgument, message: "The microphone source contains no audio.")) {
            try renderer.finish()
        }
    }

    private func writeWAV(_ values: [Int16], to url: URL) throws {
        let format = try #require(AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: true
        ))
        let file = try AVAudioFile(
            forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true
        )
        let input = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(values.count)))
        input.frameLength = input.frameCapacity
        let samples = try #require(input.int16ChannelData)
        for (index, sample) in values.enumerated() { samples[0][index] = sample }
        try file.write(from: input)
        file.close()
    }
}
