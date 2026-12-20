#if canImport(AVFoundation)
@preconcurrency import AVFoundation
import Foundation
import Synchronization
import TrailRuntime
import TrailVideoTiming

/// Measures the sound of a source that already encodes (the iPhone's AAC-ELD): decodes each unit to
/// PCM only to tell sound from silence; the file keeps the stream's own bytes. A unit that cannot be
/// decoded counts as sound.
package final class EncodedSoundMeter: Sendable {
    /// Safety invariant: the converter and its formats are only used under `state`'s lock.
    private struct Converter: @unchecked Sendable {
        let converter: AVAudioConverter
        let input: AVAudioFormat
        let output: AVAudioFormat
        let audioSpecificConfig: Data
    }

    private struct State: Sendable {
        var converter: Converter?
        var failed = false
    }

    private let stillness: ScreenVideoStillness
    private let state = Mutex(State())

    package init(stillness: ScreenVideoStillness) {
        self.stillness = stillness
    }

    /// Measures `unit`, whose first frame is at `startNanoseconds` on the video's clock.
    package func measure(_ unit: ScreenAudioEncodedUnit, startNanoseconds: UInt64) {
        let unitDuration = UInt64(max(unit.framesPerPacket, 1)) * 1_000_000_000 / UInt64(max(unit.sampleRate, 1))
        let measured = state.withLock { state -> Bool in
            guard !state.failed else { return false }
            let converter: Converter
            do {
                converter = try Self.converter(for: unit, current: state.converter)
            } catch {
                state.failed = true
                MediaLog.recording.debug("Encoded sound cannot be measured; it counts as sound; cause=\(error: error)")
                return false
            }
            state.converter = converter
            do {
                guard let samples = try Self.decode(unit, with: converter) else { return true }
                let channels = Int(samples.format.channelCount)
                guard let data = samples.floatChannelData?[0] else { return false }
                stillness.measureSound(
                    UnsafeBufferPointer(start: data, count: Int(samples.frameLength) * channels),
                    channels: channels,
                    sampleRate: unit.sampleRate,
                    startNanoseconds: startNanoseconds
                )
                return true
            } catch {
                // The next unit starts on a fresh decoder.
                state.converter = nil
                MediaLog.recording.debug("A sound unit did not decode; it counts as sound; cause=\(error: error)")
                return false
            }
        }
        if !measured {
            stillness.soundUnknown(startNanoseconds ..< startNanoseconds.saturatingAdd(unitDuration))
        }
    }

    private static func converter(for unit: ScreenAudioEncodedUnit, current: Converter?) throws -> Converter {
        if let current, current.audioSpecificConfig == unit.audioSpecificConfig,
           Int(current.input.sampleRate) == unit.sampleRate, Int(current.input.channelCount) == unit.channels {
            return current
        }
        var description = AudioStreamBasicDescription(
            mSampleRate: Float64(unit.sampleRate),
            mFormatID: kAudioFormatMPEG4AAC_ELD,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(unit.framesPerPacket),
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(unit.channels),
            mBitsPerChannel: 0,
            mReserved: 0
        )
        guard let input = AVAudioFormat(streamDescription: &description),
              let output = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: Double(unit.sampleRate),
                  channels: AVAudioChannelCount(unit.channels),
                  interleaved: true
              ),
              let converter = AVAudioConverter(from: input, to: output)
        else {
            throw TrailError(code: .hostTransportUnavailable, message: "The sound decoder could not be created.")
        }
        converter.magicCookie = unit.audioSpecificConfig
        return Converter(
            converter: converter, input: input, output: output, audioSpecificConfig: unit.audioSpecificConfig
        )
    }

    /// The unit's PCM, or nil while the decoder still primes.
    private static func decode(_ unit: ScreenAudioEncodedUnit, with converter: Converter) throws -> AVAudioPCMBuffer? {
        let compressed = AVAudioCompressedBuffer(
            format: converter.input, packetCapacity: 1, maximumPacketSize: unit.payload.count
        )
        unit.payload.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            compressed.data.copyMemory(from: base, byteCount: bytes.count)
        }
        compressed.byteLength = UInt32(unit.payload.count)
        compressed.packetCount = 1
        compressed.packetDescriptions?[0] = AudioStreamPacketDescription(
            mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(unit.payload.count)
        )
        guard let samples = AVAudioPCMBuffer(
            pcmFormat: converter.output, frameCapacity: AVAudioFrameCount(max(unit.framesPerPacket, 1))
        ) else {
            throw TrailError(code: .hostTransportUnavailable, message: "The sound decoder had no room for a unit.")
        }
        // The converter asks for input synchronously, inside `convert`: one unit, then no more for now.
        var supplied = false
        var conversionError: NSError?
        let status = converter.converter.convert(to: samples, error: &conversionError) { _, inputStatus in
            let first = !supplied
            supplied = true
            inputStatus.pointee = first ? .haveData : .noDataNow
            return first ? compressed : nil
        }
        switch status {
        case .haveData, .inputRanDry:
            return samples.frameLength > 0 ? samples : nil
        case .endOfStream:
            return nil
        case .error:
            throw conversionError ?? TrailError(code: .hostTransportUnavailable, message: "A sound unit did not decode.")
        @unknown default:
            throw TrailError(code: .hostTransportUnavailable, message: "A sound unit did not decode.")
        }
    }
}
#endif
