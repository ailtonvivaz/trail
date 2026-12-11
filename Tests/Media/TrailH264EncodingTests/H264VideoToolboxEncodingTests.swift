#if canImport(VideoToolbox)
    import CoreMedia
    import CoreVideo
    import Foundation
    import Synchronization
    import Testing
    import TrailRuntime
    import VideoToolbox
    @testable import TrailH264Encoding

    @Suite("H.264 VideoToolbox encoding (shared by iOS Simulator and Android Emulator)")
    struct H264VideoToolboxEncodingTests {
        @Test("LLRC uses High profile and falls back explicitly to compatible H.264")
        func lowLatencyProfileAndFallback() throws {
            let attempts = Mutex<[H264RateControlMode]>([])
            let fallbackCount = Mutex(0)

            let selected = try H264SessionSelector.make(
                attempt: { mode in
                    attempts.withLock { $0.append(mode) }
                    if mode == .lowLatency {
                        throw FakeH264SelectionError.configurationRejected
                    }
                    return mode
                },
                onFallback: { _ in
                    fallbackCount.withLock { $0 += 1 }
                }
            )

            #expect(selected == .compatible)
            #expect(attempts.withLock { $0 } == [.lowLatency, .compatible])
            #expect(fallbackCount.withLock { $0 } == 1)
            #expect(CFEqual(
                H264RateControlMode.lowLatency.profileLevel,
                kVTProfileLevel_H264_High_AutoLevel
            ))
            #expect(CFEqual(
                H264RateControlMode.compatible.profileLevel,
                kVTProfileLevel_H264_Main_AutoLevel
            ))

            let lowLatencySpecification =
                H264RateControlMode.lowLatency.encoderSpecification as NSDictionary
            let compatibleSpecification =
                H264RateControlMode.compatible.encoderSpecification as NSDictionary
            #expect(
                lowLatencySpecification[
                    kVTVideoEncoderSpecification_EnableLowLatencyRateControl
                ] as? Bool == true
            )
            #expect(
                compatibleSpecification[
                    kVTVideoEncoderSpecification_EnableLowLatencyRateControl
                ] == nil
            )
        }

        @Test("Derives encoded frame duration from the configured frame rate")
        func configuredFrameDuration() {
            let configuration = H264EncoderConfiguration(targetFrameRate: 24)

            #expect(CMTimeCompare(
                configuration.frameDuration,
                CMTime(value: 1, timescale: 24)
            ) == 0)
        }

        @Test("Builds a bounded Main-profile AVCDecoderConfigurationRecord from SPS and PPS")
        func avcCRecord() throws {
            let sps = Data([0x67, 0x4D, 0x00, 0x1F, 0xAC])
            let pps = Data([0x68, 0xEE, 0x3C])

            let configuration = try H264AVCCBuilder.decoderConfiguration(
                parameterSets: [sps, pps],
                nalUnitHeaderLength: 4
            )

            #expect(configuration == Data([
                0x01, 0x4D, 0x00, 0x1F, 0xFF, 0xE1,
                0x00, 0x05, 0x67, 0x4D, 0x00, 0x1F, 0xAC,
                0x01, 0x00, 0x03, 0x68, 0xEE, 0x3C,
            ]))
            #expect(throws: TrailError.self) {
                try H264AVCCBuilder.decoderConfiguration(
                    parameterSets: [sps],
                    nalUnitHeaderLength: 4
                )
            }
            #expect(throws: TrailError.self) {
                try H264AVCCBuilder.decoderConfiguration(
                    parameterSets: [Data([0x67, 0x64, 0x00, 0x1F, 0xAC]), pps],
                    nalUnitHeaderLength: 4
                )
            }
        }

        @Test("Extracts the complete High-profile avcC sample-description atom")
        func completeHighProfileAVCCAtom() throws {
            let atom = Self.highProfileAVCCAtom()
            let description = try Self.h264Description(avcC: atom)

            let configuration = try H264AVCCBuilder.decoderConfiguration(from: description)

            #expect(configuration == atom)
            #expect(configuration.suffix(4) == Data([0xFD, 0xF8, 0xF8, 0x00]))
        }

        @Test("Rejects a truncated High-profile avcC sample-description atom")
        func truncatedHighProfileAVCCAtom() throws {
            let atom = Data(Self.highProfileAVCCAtom().dropLast())
            let description = try Self.h264Description(avcC: atom)

            #expect(throws: TrailError.self) {
                try H264AVCCBuilder.decoderConfiguration(from: description)
            }
        }

        @Test("Classifies AVCC access units by their actual NAL types")
        func avccIDRClassification() {
            let idr = Data([0, 0, 0, 2, 0x65, 0x80])
            let delta = Data([0, 0, 0, 2, 0x41, 0x80])
            let seiThenIDR = Data([
                0, 0, 0, 2, 0x06, 0x01,
                0, 0, 0, 2, 0x65, 0x80,
            ])

            #expect(H264AVCCAccessUnit.containsIDR(idr, nalUnitHeaderLength: 4))
            #expect(!H264AVCCAccessUnit.containsIDR(delta, nalUnitHeaderLength: 4))
            #expect(H264AVCCAccessUnit.containsIDR(seiThenIDR, nalUnitHeaderLength: 4))
            #expect(!H264AVCCAccessUnit.containsIDR(Data([0, 0, 0, 8, 0x65]), nalUnitHeaderLength: 4))
        }

        @Test("Removes a synchronously rejected pending frame exactly once")
        func synchronousPendingRejection() throws {
            let mediaQueue = DispatchQueue(label: "h264-pending-rejection-test")
            let context = VideoToolboxCallbackContext(mediaQueue: mediaQueue)
            let results = Mutex<[Result<H264CompressionOutcome, TrailError>]>([])
            let token = try context.register(epochRawValue: 1) { result in
                results.withLock { $0.append(result) }
            }.get()
            let rejection = TrailError(
                code: .hostTransportUnavailable,
                message: "Simulated synchronous rejection."
            )

            #expect(context.pendingCount == 1)
            #expect(context.resolve(token, with: .failure(rejection)))
            #expect(!context.resolve(token, with: .failure(rejection)))
            mediaQueue.sync {}

            #expect(context.pendingCount == 0)
            #expect(results.withLock { $0.count } == 1)
            let result = try #require(results.withLock { $0.first })
            #expect(throws: TrailError.self) {
                try result.get()
            }
        }

        @Test("Invalidation fails all pending frames once and ignores late callbacks")
        func pendingInvalidationExactlyOnce() throws {
            let mediaQueue = DispatchQueue(label: "h264-pending-invalidation-test")
            let context = VideoToolboxCallbackContext(mediaQueue: mediaQueue)
            let results = Mutex<[Result<H264CompressionOutcome, TrailError>]>([])
            let firstToken = try context.register(epochRawValue: 1) { result in
                results.withLock { $0.append(result) }
            }.get()
            _ = try context.register(epochRawValue: 1) { result in
                results.withLock { $0.append(result) }
            }.get()
            let cancellation = TrailError(
                code: .cancelled,
                message: "Simulated invalidation."
            )

            #expect(context.failAll(with: cancellation) == 2)
            #expect(context.isClosed)
            #expect(context.pendingCount == 0)
            #expect(!context.resolve(firstToken, with: .failure(cancellation)))
            #expect(context.failAll(with: cancellation) == 0)
            #expect(throws: TrailError.self) {
                try context.register(epochRawValue: 1) { _ in }.get()
            }
            mediaQueue.sync {}

            #expect(results.withLock { $0.count } == 2)
            let codes = results.withLock { results in
                results.compactMap { result -> TrailErrorCode? in
                    guard case let .failure(error) = result else { return nil }
                    return error.code
                }
            }
            #expect(codes == [.cancelled, .cancelled])
        }

        @Test("Encode duration and payload materialization are counted once and fenced by epoch")
        func encodedCopyMetricsAreEpochFenced() throws {
            let mediaQueue = DispatchQueue(label: "h264-metrics-test")
            let clock = H264TestClock(now: 100)
            let metricsRecorder = ScreenStreamProducerMetricsRecorder()
            let firstEpoch = try ScreenStreamEpoch(rawValue: 1)
            let secondEpoch = try ScreenStreamEpoch(rawValue: 2)
            metricsRecorder.beginEpoch(firstEpoch)
            let context = VideoToolboxCallbackContext(
                mediaQueue: mediaQueue,
                metricsRecorder: metricsRecorder,
                clock: clock
            )
            let completions = Mutex(0)
            let token = try context.register(epochRawValue: firstEpoch.rawValue) { _ in
                completions.withLock { $0 += 1 }
            }.get()
            clock.advance(by: 25)
            #expect(context.resolve(token, with: .success(.encoded(.init(
                isKeyframe: false,
                decoderConfiguration: nil,
                payload: Data([1])
            )))))
            #expect(!context.resolve(token, with: .success(.encoded(.init(
                isKeyframe: false,
                decoderConfiguration: nil,
                payload: Data([1])
            )))))
            mediaQueue.sync {}

            let payload = Data([0, 0, 0, 2, 0x41, 0x80])
            let blockBuffer = try Self.blockBuffer(containing: payload)
            let materialized = try H264SampleReader.materializePayload(
                from: blockBuffer,
                byteCount: payload.count,
                epochRawValue: firstEpoch.rawValue,
                metricsRecorder: metricsRecorder
            ).get()

            let firstStatistics = metricsRecorder.snapshot(epoch: firstEpoch)
            #expect(completions.withLock { $0 } == 1)
            #expect(firstStatistics.encodeNanoseconds.sampleCount == 1)
            #expect(firstStatistics.encodeNanoseconds.totalNanoseconds == 25)
            #expect(firstStatistics.encodedPayloadMaterializationCount == 1)
            #expect(firstStatistics.encodedPayloadMaterializedByteCount == UInt64(payload.count))
            #expect(materialized == payload)

            metricsRecorder.beginEpoch(secondEpoch)
            _ = try H264SampleReader.materializePayload(
                from: blockBuffer,
                byteCount: payload.count,
                epochRawValue: firstEpoch.rawValue,
                metricsRecorder: metricsRecorder
            ).get()
            let staleToken = try context.register(epochRawValue: firstEpoch.rawValue) { _ in }.get()
            clock.advance(by: 10)
            #expect(context.resolve(staleToken, with: .success(.encoded(.init(
                isKeyframe: false,
                decoderConfiguration: nil,
                payload: payload
            )))))
            mediaQueue.sync {}

            let secondStatistics = metricsRecorder.snapshot(epoch: secondEpoch)
            #expect(secondStatistics.encodeNanoseconds.sampleCount == 0)
            #expect(secondStatistics.encodedPayloadMaterializationCount == 0)
        }

        private static func highProfileAVCCAtom() -> Data {
            Data([
                0x01, 0x64, 0x00, 0x1F, 0xFF, 0xE1,
                0x00, 0x05, 0x67, 0x64, 0x00, 0x1F, 0xAC,
                0x01, 0x00, 0x03, 0x68, 0xEE, 0x3C,
                0xFD, 0xF8, 0xF8, 0x00,
            ])
        }

        private static func h264Description(avcC: Data) throws -> CMVideoFormatDescription {
            let atoms: [String: Any] = ["avcC": avcC]
            let extensions: [CFString: Any] = [
                kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms:
                    atoms as CFDictionary,
            ]
            var description: CMVideoFormatDescription?
            let status = CMVideoFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                codecType: kCMVideoCodecType_H264,
                width: 2,
                height: 2,
                extensions: extensions as CFDictionary,
                formatDescriptionOut: &description
            )
            #expect(status == noErr)
            return try #require(description)
        }

        private static func blockBuffer(containing data: Data) throws -> CMBlockBuffer {
            var blockBuffer: CMBlockBuffer?
            let createStatus = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: data.count,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: data.count,
                flags: 0,
                blockBufferOut: &blockBuffer
            )
            #expect(createStatus == noErr)
            let value = try #require(blockBuffer)
            let replaceStatus = data.withUnsafeBytes { bytes in
                guard let baseAddress = bytes.baseAddress else {
                    return kCMBlockBufferBadPointerParameterErr
                }
                return CMBlockBufferReplaceDataBytes(
                    with: baseAddress,
                    blockBuffer: value,
                    offsetIntoDestination: 0,
                    dataLength: data.count
                )
            }
            #expect(replaceStatus == noErr)
            return value
        }
    }

    private enum FakeH264SelectionError: Error {
        case configurationRejected
    }

    private final class H264TestClock: RuntimeClock, Sendable {
        private let value: Mutex<UInt64>

        init(now: UInt64) {
            value = Mutex(now)
        }

        func now() -> UInt64 {
            value.withLock { $0 }
        }

        func sleep(untilMonotonicNanoseconds deadline: UInt64) async throws {
            value.withLock { $0 = max($0, deadline) }
        }

        func advance(by nanoseconds: UInt64) {
            value.withLock { current in
                let result = current.addingReportingOverflow(nanoseconds)
                current = result.overflow ? .max : result.partialValue
            }
        }
    }
#endif
