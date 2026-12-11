#if canImport(Compression)
    import Compression
    import Foundation

    extension AndroidAPKPackageIdentifier {
        /// Raw deflate (ZIP method 8) with Apple's Compression.
        static func inflate(_ payload: Data, expectedSize: Int) throws -> Data {
            guard expectedSize > 0 else { throw ReadError.inflateFailed }
            var output = [UInt8](repeating: 0, count: expectedSize)
            let written = payload.withUnsafeBytes { source -> Int in
                guard let base = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(
                    &output, expectedSize, base, payload.count, nil, COMPRESSION_ZLIB
                )
            }
            guard written == expectedSize else { throw ReadError.inflateFailed }
            return Data(output)
        }
    }
#endif
