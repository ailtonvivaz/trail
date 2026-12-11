import Foundation
import TrailRuntime

/// Joins a video's recorded segments into one MP4 without decoding or re-encoding: the access units
/// are copied as they were recorded, on the video's own clock (every segment already counts from the
/// video's start), the last one lasting up to the video's end. Only for segments of one codec,
/// picture size and decoder configuration; anything
/// that changes the picture needs the re-encoding exporter. Implemented per host
/// (`EncodedVideoRemuxer+Libavformat`, `+Unavailable`).
package enum EncodedVideoRemuxer {
    package struct Result: Sendable, Hashable {
        package let width: Int
        package let height: Int
        package let frames: UInt64
        package let byteCount: UInt64
    }
}
