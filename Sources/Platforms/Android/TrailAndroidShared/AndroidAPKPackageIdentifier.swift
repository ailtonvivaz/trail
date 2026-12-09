#if canImport(Compression)
    import Compression
#endif
import Foundation

/// Reads the package name out of an APK's binary `AndroidManifest.xml`, on the host, with no
/// build-tools: `adb install` reports no package, and aapt2/apkanalyzer are not a Trail
/// requirement. The APK is a ZIP; the manifest is Android binary XML (AXML) whose root
/// `<manifest package="...">` attribute is the application identifier.
enum AndroidAPKPackageIdentifier {
    enum ReadError: Error, Equatable {
        case notAZip
        case manifestMissing
        case unsupportedCompression(UInt16)
        case inflateFailed
        case malformedManifest
    }

    private static let manifestEntryName = "AndroidManifest.xml"
    private static let manifestSizeLimit = 16 * 1_024 * 1_024

    static func read(from apkURL: URL) throws -> String {
        let archive = try Data(contentsOf: apkURL, options: .mappedIfSafe)
        return try packageName(inManifest: try manifestData(in: archive))
    }

    // MARK: ZIP

    static func manifestData(in archive: Data) throws -> Data {
        let bytes = archive
        guard let endRecord = endOfCentralDirectory(in: bytes) else { throw ReadError.notAZip }
        let directoryOffset = Int(try u32(bytes, endRecord + 16))
        let directoryEnd = endRecord
        var cursor = directoryOffset
        while cursor + 46 <= directoryEnd, try u32(bytes, cursor) == 0x0201_4b50 {
            let method = try u16(bytes, cursor + 10)
            let compressedSize = Int(try u32(bytes, cursor + 20))
            let uncompressedSize = Int(try u32(bytes, cursor + 24))
            let nameLength = Int(try u16(bytes, cursor + 28))
            let extraLength = Int(try u16(bytes, cursor + 30))
            let commentLength = Int(try u16(bytes, cursor + 32))
            let localHeader = Int(try u32(bytes, cursor + 42))
            guard cursor + 46 + nameLength <= bytes.count else { throw ReadError.notAZip }
            let name = String(
                decoding: bytes[(cursor + 46)..<(cursor + 46 + nameLength)],
                as: UTF8.self
            )
            if name == manifestEntryName {
                guard uncompressedSize <= manifestSizeLimit else { throw ReadError.malformedManifest }
                guard try u32(bytes, localHeader) == 0x0403_4b50 else { throw ReadError.notAZip }
                let dataStart = localHeader + 30
                    + Int(try u16(bytes, localHeader + 26))
                    + Int(try u16(bytes, localHeader + 28))
                guard dataStart + compressedSize <= bytes.count else { throw ReadError.notAZip }
                let payload = bytes[dataStart..<(dataStart + compressedSize)]
                switch method {
                case 0:
                    return Data(payload)
                case 8:
                    return try inflate(Data(payload), expectedSize: uncompressedSize)
                default:
                    throw ReadError.unsupportedCompression(method)
                }
            }
            cursor += 46 + nameLength + extraLength + commentLength
        }
        throw ReadError.manifestMissing
    }

    private static func endOfCentralDirectory(in bytes: Data) -> Int? {
        guard bytes.count >= 22 else { return nil }
        let lowest = max(0, bytes.count - 22 - 65_535)
        var index = bytes.count - 22
        while index >= lowest {
            if (try? u32(bytes, index)) == 0x0605_4b50 {
                return index
            }
            index -= 1
        }
        return nil
    }

    private static func inflate(_ payload: Data, expectedSize: Int) throws -> Data {
        guard expectedSize > 0 else { throw ReadError.inflateFailed }
        #if !canImport(Compression)
            // Apple's Compression decodes raw deflate; off the Mac there is no inflater yet, so a
            // deflated manifest is reported as unsupported (stored ones still read).
            throw ReadError.unsupportedCompression(8)
        #else
        var output = [UInt8](repeating: 0, count: expectedSize)
        let written = payload.withUnsafeBytes { source -> Int in
            guard let base = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_decode_buffer(
                &output, expectedSize, base, payload.count, nil, COMPRESSION_ZLIB
            )
        }
        guard written == expectedSize else { throw ReadError.inflateFailed }
        return Data(output)
        #endif
    }

    // MARK: AXML

    static func packageName(inManifest manifest: Data) throws -> String {
        let bytes = manifest
        guard bytes.count >= 8, try u16(bytes, 0) == 0x0003 else { throw ReadError.malformedManifest }
        var strings: [String] = []
        var cursor = Int(try u16(bytes, 2))
        while cursor + 8 <= bytes.count {
            let type = try u16(bytes, cursor)
            let size = Int(try u32(bytes, cursor + 4))
            guard size >= 8, cursor + size <= bytes.count else { throw ReadError.malformedManifest }
            switch type {
            case 0x0001:
                strings = try stringPool(bytes, chunk: cursor, size: size)
            case 0x0102:
                // The first element is the root `<manifest>`; its `package` attribute is the answer.
                let nameIndex = Int(try u32(bytes, cursor + 20))
                guard strings.indices.contains(nameIndex), strings[nameIndex] == "manifest" else {
                    throw ReadError.malformedManifest
                }
                let attributeStart = Int(try u16(bytes, cursor + 24))
                let attributeSize = Int(try u16(bytes, cursor + 26))
                let attributeCount = Int(try u16(bytes, cursor + 28))
                guard attributeSize >= 20 else { throw ReadError.malformedManifest }
                for index in 0..<attributeCount {
                    let attribute = cursor + 16 + attributeStart + index * attributeSize
                    guard attribute + 20 <= bytes.count else { throw ReadError.malformedManifest }
                    let attributeName = Int(try u32(bytes, attribute + 4))
                    guard strings.indices.contains(attributeName),
                          strings[attributeName] == "package"
                    else { continue }
                    let raw = try u32(bytes, attribute + 8)
                    let valueIndex = raw != 0xFFFF_FFFF
                        ? Int(raw)
                        : Int(try u32(bytes, attribute + 16))
                    guard strings.indices.contains(valueIndex), !strings[valueIndex].isEmpty else {
                        throw ReadError.malformedManifest
                    }
                    return strings[valueIndex]
                }
                throw ReadError.malformedManifest
            default:
                break
            }
            cursor += size
        }
        throw ReadError.malformedManifest
    }

    private static func stringPool(_ bytes: Data, chunk: Int, size: Int) throws -> [String] {
        let count = Int(try u32(bytes, chunk + 8))
        let flags = try u32(bytes, chunk + 16)
        let stringsStart = Int(try u32(bytes, chunk + 20))
        let headerSize = Int(try u16(bytes, chunk + 2))
        let isUTF8 = flags & 0x100 != 0
        guard count >= 0, count < 1_000_000, chunk + headerSize + count * 4 <= bytes.count else {
            throw ReadError.malformedManifest
        }
        var result: [String] = []
        result.reserveCapacity(count)
        let chunkEnd = chunk + size
        for index in 0..<count {
            let offset = Int(try u32(bytes, chunk + headerSize + index * 4))
            var cursor = chunk + stringsStart + offset
            guard cursor >= chunk, cursor < chunkEnd else { throw ReadError.malformedManifest }
            if isUTF8 {
                // characters (1-2 bytes), then bytes (1-2 bytes), then the UTF-8 payload.
                let characters = try byte(bytes, cursor, limit: chunkEnd)
                cursor += characters & 0x80 != 0 ? 2 : 1
                var byteLength = Int(try byte(bytes, cursor, limit: chunkEnd))
                if byteLength & 0x80 != 0 {
                    byteLength = ((byteLength & 0x7F) << 8)
                        | Int(try byte(bytes, cursor + 1, limit: chunkEnd))
                    cursor += 2
                } else {
                    cursor += 1
                }
                guard cursor + byteLength <= chunkEnd else { throw ReadError.malformedManifest }
                result.append(String(decoding: bytes[cursor..<(cursor + byteLength)], as: UTF8.self))
            } else {
                var length = Int(try u16(bytes, cursor))
                cursor += 2
                if length & 0x8000 != 0 {
                    length = ((length & 0x7FFF) << 16) | Int(try u16(bytes, cursor))
                    cursor += 2
                }
                guard cursor + length * 2 <= chunkEnd else { throw ReadError.malformedManifest }
                var units: [UInt16] = []
                units.reserveCapacity(length)
                for unit in 0..<length { units.append(try u16(bytes, cursor + unit * 2)) }
                result.append(String(decoding: units, as: UTF16.self))
            }
        }
        return result
    }

    // MARK: Little-endian reads

    /// One byte, refused when it lies outside the buffer or past `limit` (a chunk's end): the
    /// manifest is untrusted input and an index trap would take the daemon down.
    private static func byte(_ bytes: Data, _ offset: Int, limit: Int) throws -> UInt8 {
        guard offset >= 0, offset < limit, offset < bytes.count else {
            throw ReadError.malformedManifest
        }
        return bytes[offset]
    }

    private static func u16(_ bytes: Data, _ offset: Int) throws -> UInt16 {
        guard offset >= 0, offset + 2 <= bytes.count else { throw ReadError.notAZip }
        return UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    private static func u32(_ bytes: Data, _ offset: Int) throws -> UInt32 {
        guard offset >= 0, offset + 4 <= bytes.count else { throw ReadError.notAZip }
        return UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8
            | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
    }
}
