import Foundation

/// One block of interleaved PCM from a source that hands over raw samples (iOS Simulator tap, Android capture).
package struct ScreenAudioPCMBlock: Sendable {
    package enum SampleFormat: Sendable, Equatable {
        case float32
        case int16

        package var bytesPerSample: Int {
            switch self {
            case .float32: 4
            case .int16: 2
            }
        }
    }

    package let samples: Data
    package let format: SampleFormat
    package let sampleRate: Int
    package let channels: Int
    /// Host uptime of the block's first sample (`ScreenAudioHostTime`).
    package let hostNanoseconds: UInt64

    package init(samples: Data, format: SampleFormat, sampleRate: Int, channels: Int, hostNanoseconds: UInt64) {
        self.samples = samples
        self.format = format
        self.sampleRate = sampleRate
        self.channels = channels
        self.hostNanoseconds = hostNanoseconds
    }

    var frameCount: Int {
        let frameBytes = format.bytesPerSample * max(channels, 1)
        return samples.count / frameBytes
    }
}

/// One AAC-ELD access unit from a source that already encodes (the iPhone), written without decoding.
package struct ScreenAudioEncodedUnit: Sendable {
    package let payload: Data
    /// The stream's AudioSpecificConfig (S3a: `f8e65000`, 48 kHz stereo).
    package let audioSpecificConfig: Data
    package let sampleRate: Int
    package let channels: Int
    package let framesPerPacket: Int
    /// Host uptime of the unit's first sample (`ScreenAudioHostTime`).
    package let hostNanoseconds: UInt64

    package init(
        payload: Data,
        audioSpecificConfig: Data,
        sampleRate: Int = 48_000,
        channels: Int = 2,
        framesPerPacket: Int = 480,
        hostNanoseconds: UInt64
    ) {
        self.payload = payload
        self.audioSpecificConfig = audioSpecificConfig
        self.sampleRate = sampleRate
        self.channels = channels
        self.framesPerPacket = framesPerPacket
        self.hostNanoseconds = hostNanoseconds
    }
}
