import Foundation
import Testing
@testable import TrailMirror

@Suite("H.264 stream decoding")
struct H264StreamTests {
    @Test("Parses bounded AVCDecoderConfigurationRecord")
    func parsesAVCC() throws {
        let data = Data([
            1, 100, 0, 31, 0xff, 0xe1,
            0, 4, 0x67, 0x64, 0, 0x1f,
            1, 0, 2, 0x68, 0xee,
        ])
        let configuration = try H264AVCCConfiguration(data: data)

        #expect(configuration.nalUnitHeaderLength == 4)
        #expect(configuration.parameterSets.count == 2)
        #expect(configuration.parameterSets[0].first.map { $0 & 0x1f } == 7)
        #expect(configuration.parameterSets[1].first.map { $0 & 0x1f } == 8)
    }

    @Test("Rejects truncated and malformed AVCC")
    func rejectsMalformedAVCC() {
        #expect(throws: H264ConfigurationError.self) {
            _ = try H264AVCCConfiguration(data: Data([1, 100, 0]))
        }
        #expect(throws: H264ConfigurationError.self) {
            _ = try H264AVCCConfiguration(data: Data([1, 100, 0, 31, 0xff, 0xe1, 0, 9]))
        }
    }

    @Test("Decoder gate requires config and keyframe for each epoch")
    func epochAndKeyframeGate() {
        var gate = H264DecodeGate()

        #expect(gate.receive(kind: .delta, epoch: 1) == .dropUntilKeyframe)
        #expect(gate.receive(kind: .configuration, epoch: 1) == .configure)
        #expect(gate.receive(kind: .delta, epoch: 1) == .dropUntilKeyframe)
        #expect(gate.receive(kind: .keyframe, epoch: 1) == .renderKeyframe)
        #expect(gate.receive(kind: .delta, epoch: 1) == .renderDelta)
        #expect(gate.receive(kind: .keyframe, epoch: 2) == .dropUntilKeyframe)
        #expect(gate.receive(kind: .configuration, epoch: 2) == .configure)
        #expect(gate.receive(kind: .keyframe, epoch: 2) == .renderKeyframe)
    }

    @Test("Backpressure rejection forces another synchronization point")
    func backpressureResynchronizes() {
        var gate = H264DecodeGate()
        _ = gate.receive(kind: .configuration, epoch: 1)
        _ = gate.receive(kind: .keyframe, epoch: 1)

        gate.renderRejected()

        #expect(gate.receive(kind: .delta, epoch: 1) == .dropUntilKeyframe)
        #expect(gate.receive(kind: .keyframe, epoch: 1) == .renderKeyframe)
    }

    @Test("AVCC payload validator enforces every declared NAL boundary")
    func validatesNALBoundaries() {
        #expect(VideoSampleBufferAssembler.containsOnlyBoundedNALUnits(
            Data([0, 0, 0, 2, 0x65, 0x80, 0, 0, 0, 1, 0x41]),
            headerLength: 4
        ))
        #expect(!VideoSampleBufferAssembler.containsOnlyBoundedNALUnits(
            Data([0, 0, 0, 5, 0x65]),
            headerLength: 4
        ))
    }
}
