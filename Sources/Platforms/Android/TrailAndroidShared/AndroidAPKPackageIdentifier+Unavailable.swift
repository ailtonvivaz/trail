#if !canImport(Compression) && !canImport(LZ77)
    import Foundation

    extension AndroidAPKPackageIdentifier {
        /// No inflater on this host: a deflated manifest is unsupported (stored ones still read).
        static func inflate(_ payload: Data, expectedSize: Int) throws -> Data {
            throw ReadError.unsupportedCompression(8)
        }
    }
#endif
