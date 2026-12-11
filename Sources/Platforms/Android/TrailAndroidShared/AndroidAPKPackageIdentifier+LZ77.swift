#if !canImport(Compression) && canImport(LZ77)
    import Foundation
    import LZ77

    extension AndroidAPKPackageIdentifier {
        /// Raw deflate (ZIP method 8) with swift-png's inflater: `.ios` is deflate without the zlib
        /// header or checksum, as ZIP stores it.
        static func inflate(_ payload: Data, expectedSize: Int) throws -> Data {
            guard expectedSize > 0 else { throw ReadError.inflateFailed }
            var inflator = LZ77.Inflator(format: .ios)
            do {
                guard try inflator.push(Array(payload)[...]) == nil else { throw ReadError.inflateFailed }
            } catch let error as ReadError {
                throw error
            } catch {
                AndroidLog.device.debug("apk_manifest_inflate_failed error=\(error: error)")
                throw ReadError.inflateFailed
            }
            let output = inflator.pull()
            guard output.count == expectedSize else { throw ReadError.inflateFailed }
            return Data(output)
        }
    }
#endif
