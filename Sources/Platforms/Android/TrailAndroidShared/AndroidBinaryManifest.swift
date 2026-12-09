import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// What Trail reads from an APK's compiled `AndroidManifest.xml` (Android binary XML). `dumpsys`
/// prints `DEBUGGABLE` but never `<profileable>`, so a profile build is only told by its manifest.
/// The file comes from an installed app and is untrusted: every read is bounds-checked and a
/// malformed file answers nil, never traps.
enum AndroidBinaryManifest {
    /// What the manifest says about the build; nil when it cannot be read.
    struct Facts: Equatable {
        /// `<profileable android:shell="true">` (Android 10+): a profiler may attach from the
        /// shell. `enabled="false"` turns it off.
        let profileableByShell: Bool
        /// `<manifest android:compileSdkVersion>` (AGP 3.x+), else `platformBuildVersionCode`.
        let compileSdkVersion: Int?
    }

    static func facts(_ data: Data) -> Facts? {
        guard let document = AXMLDocument(data: data) else { return nil }
        let manifest = document.elements.first { $0.name == "manifest" }
        let compileSdk = manifest.flatMap { $0.integers["compileSdkVersion"] ?? $0.integers["platformBuildVersionCode"] }
        var profileable = false
        if let element = document.elements.first(where: { $0.name == "profileable" }), element.booleans["enabled"] != false {
            profileable = element.booleans["shell"] == true
        }
        return Facts(profileableByShell: profileable, compileSdkVersion: compileSdk)
    }

    static func isProfileableByShell(_ data: Data) -> Bool? { facts(data)?.profileableByShell }
}

/// The start elements of an Android binary XML file, with their boolean attributes.
struct AXMLDocument {
    struct Element {
        let name: String
        let booleans: [String: Bool]
        let integers: [String: Int]
    }

    private static let xmlChunk: UInt16 = 0x0003
    private static let stringPoolChunk: UInt16 = 0x0001
    private static let startElementChunk: UInt16 = 0x0102
    private static let booleanType: UInt8 = 0x12
    private static let decimalType: UInt8 = 0x10
    private static let hexadecimalType: UInt8 = 0x11
    private static let maximumChunks = 100_000
    private static let maximumAttributes = 256

    let elements: [Element]

    init?(data: Data) {
        let bytes = AXMLBytes(data: data)
        guard bytes.uint16(at: 0) == Self.xmlChunk,
              let headerSize = bytes.uint16(at: 2),
              let fileSize = bytes.uint32(at: 4).map(Int.init),
              fileSize <= data.count
        else { return nil }
        var pool: AXMLStringPool?
        var elements: [Element] = []
        var offset = Int(headerSize)
        var chunks = 0
        while offset < fileSize, chunks < Self.maximumChunks {
            chunks += 1
            guard let type = bytes.uint16(at: offset),
                  let chunkHeaderSize = bytes.uint16(at: offset + 2).map(Int.init),
                  let chunkSize = bytes.uint32(at: offset + 4).map(Int.init),
                  chunkSize >= 8, chunkHeaderSize <= chunkSize,
                  bytes.contains(offset: offset, length: chunkSize)
            else { return nil }
            switch type {
            case Self.stringPoolChunk:
                // One pool per document; a second one is malformed.
                guard pool == nil,
                      let parsed = AXMLStringPool(
                          bytes: bytes, chunk: offset, headerSize: chunkHeaderSize, size: chunkSize,
                          decodeBudget: data.count
                      )
                else { return nil }
                pool = parsed
            case Self.startElementChunk:
                guard let pool else { return nil }
                if let element = Self.element(bytes, chunk: offset, headerSize: chunkHeaderSize, size: chunkSize, pool: pool) {
                    elements.append(element)
                }
            default:
                break
            }
            let (next, overflow) = offset.addingReportingOverflow(chunkSize)
            guard !overflow else { return nil }
            offset = next
        }
        self.elements = elements
    }

    private static func element(
        _ bytes: AXMLBytes, chunk: Int, headerSize: Int, size: Int, pool: AXMLStringPool
    ) -> Element? {
        let body = chunk + headerSize
        let end = chunk + size
        guard let nameIndex = bytes.uint32(at: body + 4).map(Int.init),
              let name = pool.string(nameIndex),
              let attributeStart = bytes.uint16(at: body + 8).map(Int.init),
              let attributeSize = bytes.uint16(at: body + 10).map(Int.init), attributeSize >= 20,
              let attributeCount = bytes.uint16(at: body + 12).map(Int.init),
              attributeCount <= Self.maximumAttributes
        else { return nil }
        var booleans: [String: Bool] = [:]
        var integers: [String: Int] = [:]
        for index in 0..<attributeCount {
            let attribute = body + attributeStart + index * attributeSize
            // Attributes live inside their element's chunk.
            guard attribute + 20 <= end,
                  let attributeName = bytes.uint32(at: attribute + 4).map(Int.init),
                  let dataType = bytes.uint8(at: attribute + 15),
                  let value = bytes.uint32(at: attribute + 16)
            else { return nil }
            switch dataType {
            case booleanType:
                if let key = pool.string(attributeName) { booleans[key] = value != 0 }
            case decimalType, hexadecimalType:
                if let key = pool.string(attributeName) { integers[key] = Int(Int32(bitPattern: value)) }
            default:
                break
            }
        }
        return Element(name: name, booleans: booleans, integers: integers)
    }
}

/// An Android binary XML string pool, decoded lazily: only the strings an element names, each one
/// once, and never more bytes in total than the file holds (many offsets may point at one huge
/// string; decoding them all would multiply it).
private final class AXMLStringPool {
    private static let utf8Flag: UInt32 = 1 << 8
    private static let maximumStrings = 65_536

    private let bytes: AXMLBytes
    private let offsetsStart: Int
    private let count: Int
    private let stringsStart: Int
    private let end: Int
    private let utf8: Bool
    private var cache: [Int: String] = [:]
    private var decodeBudget: Int

    init?(bytes: AXMLBytes, chunk: Int, headerSize: Int, size: Int, decodeBudget: Int) {
        guard headerSize >= 28,
              let count = bytes.uint32(at: chunk + 8).map(Int.init), count <= Self.maximumStrings,
              let flags = bytes.uint32(at: chunk + 16),
              let stringsStart = bytes.uint32(at: chunk + 20).map(Int.init)
        else { return nil }
        let offsetsStart = chunk + headerSize
        let end = chunk + size
        // The offset table and the string data both live inside this chunk.
        guard offsetsStart + count * 4 <= end, chunk + stringsStart <= end else { return nil }
        self.bytes = bytes
        self.offsetsStart = offsetsStart
        self.count = count
        self.stringsStart = chunk + stringsStart
        self.end = end
        self.utf8 = flags & Self.utf8Flag != 0
        self.decodeBudget = decodeBudget
    }

    func string(_ index: Int) -> String? {
        guard index >= 0, index < count else { return nil }
        if let cached = cache[index] { return cached }
        guard let relative = bytes.uint32(at: offsetsStart + index * 4).map(Int.init) else { return nil }
        let start = stringsStart + relative
        guard start < end else { return nil }
        let window = AXMLBytes(data: bytes.data, limit: end)
        guard let decoded = utf8 ? window.utf8String(at: start) : window.utf16String(at: start) else { return nil }
        decodeBudget -= decoded.utf8.count
        guard decodeBudget >= 0 else { return nil }
        cache[index] = decoded
        return decoded
    }
}

/// Bounds-checked little-endian reads; any read outside the data answers nil.
private struct AXMLBytes {
    let data: Data
    /// Reads never pass this offset (the end of a chunk, or of the file).
    let limit: Int

    init(data: Data, limit: Int? = nil) {
        self.data = data
        self.limit = min(limit ?? data.count, data.count)
    }

    func contains(offset: Int, length: Int) -> Bool {
        guard offset >= 0, length >= 0 else { return false }
        let (end, overflow) = offset.addingReportingOverflow(length)
        return !overflow && end <= limit
    }

    private func bytes(at offset: Int, count: Int) -> Data.SubSequence? {
        guard contains(offset: offset, length: count) else { return nil }
        let start = data.startIndex + offset
        return data[start..<(start + count)]
    }

    func uint8(at offset: Int) -> UInt8? { bytes(at: offset, count: 1)?.first }

    func uint16(at offset: Int) -> UInt16? {
        bytes(at: offset, count: 2)?.reversed().reduce(0) { $0 << 8 | UInt16($1) }
    }

    func uint32(at offset: Int) -> UInt32? {
        bytes(at: offset, count: 4)?.reversed().reduce(0) { $0 << 8 | UInt32($1) }
    }

    /// UTF-16: a length in code units (one u16, or two when the high bit is set), then the units.
    func utf16String(at offset: Int) -> String? {
        guard var length = uint16(at: offset).map(Int.init) else { return nil }
        var start = offset + 2
        if length & 0x8000 != 0 {
            guard let low = uint16(at: offset + 2) else { return nil }
            length = ((length & 0x7FFF) << 16) | Int(low)
            start += 2
        }
        guard let raw = bytes(at: start, count: length * 2) else { return nil }
        let units = stride(from: raw.startIndex, to: raw.endIndex, by: 2).map {
            UInt16(raw[$0]) | UInt16(raw[$0 + 1]) << 8
        }
        return String(decoding: units, as: UTF16.self)
    }

    /// UTF-8: the UTF-16 length, then the byte length (each one byte, or two with the high bit).
    func utf8String(at offset: Int) -> String? {
        var cursor = offset
        func length() -> Int? {
            guard let first = uint8(at: cursor).map(Int.init) else { return nil }
            cursor += 1
            guard first & 0x80 != 0 else { return first }
            guard let second = uint8(at: cursor).map(Int.init) else { return nil }
            cursor += 1
            return ((first & 0x7F) << 8) | second
        }
        guard length() != nil, let count = length(), let raw = bytes(at: cursor, count: count) else { return nil }
        return String(decoding: raw, as: UTF8.self)
    }
}
