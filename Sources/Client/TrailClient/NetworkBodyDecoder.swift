import Foundation

#if canImport(Compression)
    import Compression
#endif

/// A retained body after its `Content-Encoding` was undone.
///
/// The daemon keeps the bytes exactly as they crossed the wire (the reference's sha256 and
/// byte count describe them), so a gzip response is a few hundred opaque bytes. This is the
/// readable view of those bytes; the raw ones stay on `NetworkBodyReadResult.data`.
public struct NetworkDecodedBody: Sendable, Hashable {
    /// The bytes after every supported encoding was undone (the raw bytes when none applied).
    public let data: Data
    /// The encodings that were undone, in the order they were undone (outermost first).
    public let decodedEncodings: [String]
    /// The first encoding that could not be undone (unsupported, or the platform has no
    /// decoder); `data` is then still encoded with it.
    public let undecodedEncoding: String?
    /// True when the stream ended early (a truncated capture) or hit the size cap; `data`
    /// holds everything decoded up to that point.
    public let incomplete: Bool
}

public enum NetworkBodyDecoder {
    /// Upper bound for a decoded body, so a hostile or corrupt stream cannot exhaust memory.
    public static let maximumDecodedBytes = 64 * 1024 * 1024

    /// Undoes the `Content-Encoding` list (`gzip`, `deflate`, `br`) from the outermost layer in.
    public static func decode(_ data: Data, contentEncoding: String?) -> NetworkDecodedBody {
        let encodings = (contentEncoding ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty && $0 != "identity" }
        var current = data
        var undone: [String] = []
        var incomplete = false
        // Encodings are listed in the order they were applied; undo them last to first.
        for encoding in encodings.reversed() {
            guard let result = inflate(current, encoding: encoding) else {
                return NetworkDecodedBody(
                    data: current,
                    decodedEncodings: undone,
                    undecodedEncoding: encoding,
                    incomplete: incomplete
                )
            }
            current = result.data
            incomplete = incomplete || result.incomplete
            undone.append(encoding)
        }
        return NetworkDecodedBody(
            data: current,
            decodedEncodings: undone,
            undecodedEncoding: nil,
            incomplete: incomplete
        )
    }

    private static func inflate(_ data: Data, encoding: String) -> (data: Data, incomplete: Bool)? {
        #if canImport(Compression)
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
        #else
            return nil
        #endif
    }

    /// Length of the RFC 1950 header when `data` starts with one, else 0 (raw deflate).
    static func zlibHeaderLength(_ data: Data) -> Int {
        guard data.count >= 2 else { return 0 }
        let first = Int(data[data.startIndex]), second = Int(data[data.startIndex + 1])
        let isZlib = first & 0x0F == 8 && (first << 8 | second) % 31 == 0
        return isZlib ? 2 : 0
    }

    /// Offset of the deflate stream inside a gzip member (RFC 1952), nil when not gzip.
    static func gzipPayloadOffset(_ data: Data) -> Int? {
        let bytes = [UInt8](data.prefix(4096))
        guard bytes.count >= 10, bytes[0] == 0x1F, bytes[1] == 0x8B, bytes[2] == 8 else { return nil }
        let flags = bytes[3]
        var offset = 10
        if flags & 0x04 != 0 {
            guard bytes.count >= offset + 2 else { return nil }
            offset += 2 + Int(bytes[offset]) + Int(bytes[offset + 1]) << 8
        }
        for flag in [UInt8(0x08), UInt8(0x10)] where flags & flag != 0 {
            guard let end = bytes[min(offset, bytes.count)...].firstIndex(of: 0) else { return nil }
            offset = end + 1
        }
        if flags & 0x02 != 0 { offset += 2 }
        return offset <= bytes.count ? offset : nil
    }

    #if canImport(Compression)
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
    #endif
}

extension NetworkBodyReadResult {
    /// The body with its `Content-Encoding` undone; `data` keeps the raw captured bytes.
    public func decodedBody() -> NetworkDecodedBody {
        NetworkBodyDecoder.decode(data, contentEncoding: reference.contentEncoding)
    }
}
