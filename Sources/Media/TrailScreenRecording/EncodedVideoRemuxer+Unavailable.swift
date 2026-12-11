#if !os(Linux)
    import Foundation
    import TrailRuntime

    /// Hosts without libavformat: the Mac exports by re-encoding with AVFoundation instead, and the
    /// others have no MP4 writer yet.
    extension EncodedVideoRemuxer {
        package static func concatenate(_: [URL], endNanoseconds _: UInt64, to _: URL) throws -> Result {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Joining video segments without re-encoding is not available on this host.",
                details: [.init(key: "capability", value: "screenVideoExport")]
            )
        }
    }
#endif
