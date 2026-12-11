import Foundation
import Testing
@testable import TrailClient

@Suite("Network body decoding")
struct NetworkBodyDecoderTests {
    // gzip (mtime 0) and zlib encodings of "hello trail".
    private static let plain = Data("hello trail".utf8)
    private static let gzip = Data(base64Encoded: "H4sIAAAAAAAC/8tIzcnJVygpSszMAQBJhVWFCwAAAA==")!
    private static let zlib = Data(base64Encoded: "eJzLSM3JyVcoKUrMzAEAGdcEUQ==")!

    @Test("no Content-Encoding leaves the bytes untouched")
    func identity() {
        let decoded = NetworkBodyDecoder.decode(Self.plain, contentEncoding: nil)
        #expect(decoded.data == Self.plain)
        #expect(decoded.decodedEncodings.isEmpty && decoded.undecodedEncoding == nil)
        #expect(NetworkBodyDecoder.decode(Self.plain, contentEncoding: "identity").data == Self.plain)
    }

    #if canImport(Compression) || os(Linux)
        @Test("gzip is decoded and reported")
        func gzipBody() {
            let decoded = NetworkBodyDecoder.decode(Self.gzip, contentEncoding: "gzip")
            #expect(decoded.data == Self.plain)
            #expect(decoded.decodedEncodings == ["gzip"])
            #expect(!decoded.incomplete)
        }

        @Test("deflate accepts the zlib wrapper and raw deflate")
        func deflateBody() {
            #expect(NetworkBodyDecoder.decode(Self.zlib, contentEncoding: "deflate").data == Self.plain)
            let raw = Data(Self.zlib.dropFirst(2).dropLast(4))
            #expect(NetworkBodyDecoder.decode(raw, contentEncoding: "deflate").data == Self.plain)
        }

        @Test("a truncated gzip stream returns what it could decode and says incomplete")
        func truncated() {
            let cut = Data(Self.gzip.prefix(Self.gzip.count - 12))
            let decoded = NetworkBodyDecoder.decode(cut, contentEncoding: "gzip")
            #expect(decoded.incomplete || decoded.undecodedEncoding == "gzip")
        }
    #endif

    @Test("an encoding without a decoder is named and the bytes stay as captured")
    func unsupported() {
        let decoded = NetworkBodyDecoder.decode(Self.plain, contentEncoding: "zstd")
        #expect(decoded.data == Self.plain)
        #expect(decoded.undecodedEncoding == "zstd")
    }

    @Test("gzip header parsing skips the optional fields")
    func gzipOffset() {
        #expect(NetworkBodyDecoder.gzipPayloadOffset(Self.gzip) == 10)
        #expect(NetworkBodyDecoder.gzipPayloadOffset(Self.plain) == nil)
    }
}
