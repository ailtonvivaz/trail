#if !canImport(Compression) && canImport(LZ77)
    import Foundation
    import LZ77
    import TrailLogging

    extension NetworkBodyDecoder {
        private static let inflateLogger = TrailLogger(.client, "network-body")

        /// One `Content-Encoding` layer undone with swift-png's inflaters (gzip and deflate); nil
        /// when the encoding has no decoder here (`br`) or the bytes are not that encoding.
        static func inflateLayer(_ data: Data, encoding: String) -> (data: Data, incomplete: Bool)? {
            switch encoding {
            case "gzip", "x-gzip":
                guard gzipPayloadOffset(data) != nil else { return nil }
                var inflator = Gzip.Inflator()
                return run(data, encoding: encoding, push: { try inflator.push($0) }, pull: { inflator.pull() })
            case "deflate":
                // HTTP "deflate" is zlib-wrapped (RFC 1950), but servers also send raw deflate.
                var inflator = LZ77.Inflator(format: zlibHeaderLength(data) > 0 ? .zlib : .ios)
                return run(data, encoding: encoding, push: { try inflator.push($0) }, pull: { inflator.pull() })
            default:
                return nil
            }
        }

        /// Feeds `input` in chunks and drains the output after each one, stopping at the size cap.
        /// `push` returns nil once the stream ended; input used up before that is a truncated capture.
        private static func run(
            _ input: Data,
            encoding: String,
            push: (ArraySlice<UInt8>) throws -> Void?,
            pull: () -> [UInt8]
        ) -> (data: Data, incomplete: Bool)? {
            guard !input.isEmpty else { return (Data(), false) }
            let bytes = [UInt8](input)
            let chunk = 64 * 1024
            var output = Data()
            var start = 0
            while start < bytes.count {
                let end = min(start + chunk, bytes.count)
                let ended: Bool
                do {
                    ended = try push(bytes[start..<end]) == nil
                } catch {
                    inflateLogger.debug(
                        "network_body_inflate_failed encoding=\(encoding, privacy: .private) decoded=\(output.count, privacy: .public) \(error: error)"
                    )
                    // Nothing decoded means the bytes are not this encoding.
                    output.append(contentsOf: pull())
                    return output.isEmpty ? nil : (output, true)
                }
                output.append(contentsOf: pull())
                if output.count >= maximumDecodedBytes { return (output, true) }
                if ended { return (output, false) }
                start = end
            }
            return (output, true)
        }
    }
#endif
