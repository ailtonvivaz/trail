#if canImport(Compression)
    import Compression
    import Foundation

    extension NetworkBodyDecoder {
        /// One `Content-Encoding` layer undone with Apple's Compression; nil when the encoding is
        /// unknown or the bytes are not that encoding.
        static func inflateLayer(_ data: Data, encoding: String) -> (data: Data, incomplete: Bool)? {
            switch encoding {
            case "gzip", "x-gzip":
                guard let offset = gzipPayloadOffset(data) else { return nil }
                return run(Data(data.dropFirst(offset)), algorithm: COMPRESSION_ZLIB)
            case "deflate":
                // HTTP "deflate" is zlib-wrapped (RFC 1950), but servers also send raw deflate.
                return run(Data(data.dropFirst(zlibHeaderLength(data))), algorithm: COMPRESSION_ZLIB)
            case "br":
                return run(data, algorithm: COMPRESSION_BROTLI)
            default:
                return nil
            }
        }

        private static func run(
            _ input: Data,
            algorithm: compression_algorithm
        ) -> (data: Data, incomplete: Bool)? {
            guard !input.isEmpty else { return (Data(), false) }
            let chunk = 64 * 1024
            let destination = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
            defer { destination.deallocate() }
            let streamPointer = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
            defer { streamPointer.deallocate() }
            guard compression_stream_init(streamPointer, COMPRESSION_STREAM_DECODE, algorithm)
                == COMPRESSION_STATUS_OK
            else { return nil }
            defer { compression_stream_destroy(streamPointer) }

            var output = Data()
            var incomplete = false
            input.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                let base = raw.bindMemory(to: UInt8.self).baseAddress!
                streamPointer.pointee.src_ptr = base
                streamPointer.pointee.src_size = input.count
                while true {
                    streamPointer.pointee.dst_ptr = destination
                    streamPointer.pointee.dst_size = chunk
                    let status = compression_stream_process(
                        streamPointer,
                        Int32(COMPRESSION_STREAM_FINALIZE.rawValue)
                    )
                    let produced = chunk - streamPointer.pointee.dst_size
                    output.append(destination, count: produced)
                    if output.count >= maximumDecodedBytes {
                        incomplete = true
                        return
                    }
                    if status == COMPRESSION_STATUS_END { return }
                    if status == COMPRESSION_STATUS_ERROR {
                        incomplete = true
                        return
                    }
                    // OK with no input left and no output: a truncated stream.
                    if produced == 0, streamPointer.pointee.src_size == 0 {
                        incomplete = true
                        return
                    }
                }
            }
            // Nothing decoded from a non-empty stream means the bytes are not this encoding.
            if output.isEmpty && incomplete { return nil }
            return (output, incomplete)
        }
    }
#endif
