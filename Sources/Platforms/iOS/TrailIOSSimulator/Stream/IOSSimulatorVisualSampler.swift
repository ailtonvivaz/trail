import Foundation
import IOSurface
import TrailRuntime

enum IOSSimulatorVisualSampler {
    static func sample(
        frame: IOSSimulatorFramebuffer,
        geometry: ScreenGeometry,
        epoch: ScreenStreamEpoch,
        sequence: UInt64
    ) throws -> PlatformVisualSample {
        guard IOSurfaceGetBytesPerElement(frame.surface) >= 4 else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iOS Simulator framebuffer is not a supported BGRA surface."
            )
        }
        var seed: UInt32 = 0
        guard IOSurfaceLock(frame.surface, .readOnly, &seed) == kIOReturnSuccess else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The iOS Simulator framebuffer could not be locked for visual sampling.",
                retryable: true
            )
        }
        defer { IOSurfaceUnlock(frame.surface, .readOnly, &seed) }
        let baseAddress = IOSurfaceGetBaseAddress(frame.surface)
        let bytes = baseAddress.assumingMemoryBound(to: UInt8.self)
        let rowBytes = IOSurfaceGetBytesPerRow(frame.surface)
        let sampleWidth = VisualObservationLimits.sampleWidth
        let sampleHeight = VisualObservationLimits.sampleHeight
        var output = [UInt8](repeating: 0, count: VisualObservationLimits.sampleByteCount)
        for sampleY in 0 ..< sampleHeight {
            let sourceY = min(
                frame.height - 1,
                ((sampleY * 2 + 1) * frame.height) / (sampleHeight * 2)
            )
            for sampleX in 0 ..< sampleWidth {
                let sourceX = min(
                    frame.width - 1,
                    ((sampleX * 2 + 1) * frame.width) / (sampleWidth * 2)
                )
                let offset = sourceY * rowBytes + sourceX * 4
                let blue = UInt16(bytes[offset])
                let green = UInt16(bytes[offset + 1])
                let red = UInt16(bytes[offset + 2])
                output[sampleY * sampleWidth + sampleX] = UInt8(
                    (54 * red + 183 * green + 19 * blue) >> 8
                )
            }
        }
        return try PlatformVisualSample(
            epoch: epoch,
            sequence: sequence,
            capturedAtMonotonicNanoseconds: frame.capturedAtMonotonicNanoseconds,
            geometry: geometry,
            luma: Data(output)
        )
    }
}
