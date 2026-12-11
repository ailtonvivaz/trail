#if !canImport(Compression) && !canImport(LZ77)
    import Foundation

    extension NetworkBodyDecoder {
        /// No decoder on this platform: every encoding stays as captured and is named.
        static func inflateLayer(_ data: Data, encoding: String) -> (data: Data, incomplete: Bool)? {
            nil
        }
    }
#endif
