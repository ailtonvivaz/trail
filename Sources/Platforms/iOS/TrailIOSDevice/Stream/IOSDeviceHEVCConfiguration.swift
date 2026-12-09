import CoreMedia
import Foundation
import TrailRuntime

/// What a decoder needs to start on a physical iPhone's HEVC stream: the `hvcC` record built by
/// CoreMedia from the stream's VPS/SPS/PPS (NAL unit header length 4, the AVCC framing the access
/// units use), and the size of the encoded picture.
///
/// The device encodes a picture padded to the encoder's block size (1216x2656 decoded); the screen's own
/// geometry (1206x2622) comes from lockdown (`IOSDeviceDisplayGeometry`), and the padding is at the right and
/// bottom.
struct IOSDeviceHEVCConfiguration: Sendable, Hashable {
    /// The `hvcC` (HEVCDecoderConfigurationRecord) payload of the configuration chunk.
    let hvcC: Data
    /// Visible picture size in pixels, conformance window applied.
    let visiblePixels: IOSDevicePixelSize

    init(hvcC: Data, visiblePixels: IOSDevicePixelSize) {
        self.hvcC = hvcC
        self.visiblePixels = visiblePixels
    }

    /// `visiblePixels` is the size the sender computed from the SPS conformance window; without it the
    /// clean aperture CoreMedia derived from the SPS is used, then the coded dimensions.
    init(vps: Data, sps: Data, pps: Data, visiblePixels: IOSDevicePixelSize? = nil) throws {
        let sets = [[UInt8](vps), [UInt8](sps), [UInt8](pps)]
        guard sets.allSatisfy({ !$0.isEmpty }) else {
            throw Self.invalid("An HEVC parameter set is empty.")
        }
        let blob = sets.flatMap { $0 }
        var offsets: [Int] = []
        var next = 0
        for set in sets {
            offsets.append(next)
            next += set.count
        }
        let sizes = sets.map(\.count)

        var format: CMFormatDescription?
        let status = blob.withUnsafeBufferPointer { buffer -> OSStatus in
            guard let base = buffer.baseAddress else { return kCMFormatDescriptionError_InvalidParameter }
            let pointers = offsets.map { base + $0 }
            return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: pointers.count,
                parameterSetPointers: pointers,
                parameterSetSizes: sizes,
                nalUnitHeaderLength: 4,
                extensions: nil,
                formatDescriptionOut: &format
            )
        }
        guard status == noErr, let format else {
            throw Self.invalid("CoreMedia rejected the HEVC parameter sets (status \(status)).")
        }

        let atoms = CMFormatDescriptionGetExtension(
            format,
            extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms
        ) as? [String: Any]
        guard let hvcC = atoms?["hvcC"] as? Data, !hvcC.isEmpty else {
            throw Self.invalid("CoreMedia produced no hvcC record for the HEVC parameter sets.")
        }

        let size: IOSDevicePixelSize
        if let visiblePixels, visiblePixels.width > 0, visiblePixels.height > 0 {
            size = visiblePixels
        } else {
            let aperture = CMVideoFormatDescriptionGetCleanAperture(format, originIsAtTopLeft: true)
            if aperture.width >= 1, aperture.height >= 1 {
                size = IOSDevicePixelSize(width: Int(aperture.width.rounded()), height: Int(aperture.height.rounded()))
            } else {
                let dimensions = CMVideoFormatDescriptionGetDimensions(format)
                size = IOSDevicePixelSize(width: Int(dimensions.width), height: Int(dimensions.height))
            }
        }
        guard size.width > 0, size.height > 0 else {
            throw Self.invalid("The HEVC parameter sets describe an empty picture.")
        }
        self.init(hvcC: hvcC, visiblePixels: size)
    }

    private static func invalid(_ message: String) -> TrailError {
        TrailError(code: .hostTransportUnavailable, message: message, retryable: true)
    }
}
