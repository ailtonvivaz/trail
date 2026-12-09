import Foundation

/// A property-list value, including the `UID` type that `PropertyListSerialization` hides.
///
/// `NSKeyedArchiver` graphs reference objects by `UID`, so the remote accessibility codec needs its own binary
/// plist reader and writer (`bplist00`). Only what the service sends and accepts is covered.
enum BinaryPlistValue: Equatable, Sendable {
    case null
    case bool(Bool)
    /// Integers keep the raw 64 bits.
    case integer(Int64)
    case real(Double)
    case string(String)
    case data(Data)
    case array([BinaryPlistValue])
    case dictionary([BinaryPlistEntry])
    case uid(UInt64)

    var string: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    /// Dictionary lookup by string key.
    subscript(key: String) -> BinaryPlistValue? {
        guard case .dictionary(let entries) = self else { return nil }
        return entries.first { $0.key == key }?.value
    }
}

/// One dictionary entry; plist dictionaries here always have string keys.
struct BinaryPlistEntry: Equatable, Sendable {
    let key: String
    let value: BinaryPlistValue
}

enum BinaryPlistError: Error, Equatable, Sendable {
    case notBinaryPlist
    case truncated
    case malformed(String)
    case unsupported(UInt8)
    case tooDeep
    /// The references expand into more objects than the file can hold without sharing a container (a DAG
    /// whose shared arrays would cost exponential time and memory to expand).
    case tooLarge
}

enum BinaryPlist {
    private static let header = Data("bplist00".utf8)
    private static let maxDepth = 200
    private static let maxObjects = 4_000_000

    // MARK: Reading

    static func decode(_ data: Data) throws -> BinaryPlistValue {
        let bytes = [UInt8](data)
        guard bytes.count >= header.count + 32, Array(bytes[0..<8]) == [UInt8](header) else {
            throw BinaryPlistError.notBinaryPlist
        }
        let trailer = bytes.count - 32
        let offsetSize = Int(bytes[trailer + 6])
        let refSize = Int(bytes[trailer + 7])
        let count = try readBigEndian(bytes, at: trailer + 8, size: 8)
        let top = try readBigEndian(bytes, at: trailer + 16, size: 8)
        let tableOffset = try readBigEndian(bytes, at: trailer + 24, size: 8)
        guard (1...8).contains(offsetSize), (1...8).contains(refSize), count > 0, count <= maxObjects,
            top < count, tableOffset >= 8, tableOffset <= trailer
        else { throw BinaryPlistError.malformed("trailer") }
        // `count` is bounded by `maxObjects` and `offsetSize` by 8, but the table check still uses reported
        // overflow so the bounds do not silently depend on those constants.
        let (tableSize, tableOverflow) = count.multipliedReportingOverflow(by: offsetSize)
        let (tableEnd, tableEndOverflow) = tableOffset.addingReportingOverflow(tableSize)
        guard !tableOverflow, !tableEndOverflow, tableEnd <= trailer else {
            throw BinaryPlistError.malformed("trailer")
        }
        var reader = Reader(
            bytes: bytes, offsetSize: offsetSize, refSize: refSize, count: count, tableOffset: tableOffset,
            trailerOffset: trailer, maxVisits: bytes.count + 1)
        return try reader.object(top, depth: 0)
    }

    private struct Reader {
        let bytes: [UInt8]
        let offsetSize: Int
        let refSize: Int
        let count: Int
        let tableOffset: Int
        let trailerOffset: Int
        /// Bound on the objects the walk expands. Writers share leaves (strings, numbers, UIDs) but never
        /// containers, so an honest file expands to at most one object per reference slot (≥ 1 byte each) plus
        /// the top: `bytes.count + 1`. Depth alone does not bound the work: arrays referencing the next level
        /// twice expand to 2^depth objects without ever passing `maxDepth`.
        let maxVisits: Int
        var visits = 0

        mutating func object(_ index: Int, depth: Int) throws -> BinaryPlistValue {
            guard depth <= BinaryPlist.maxDepth else { throw BinaryPlistError.tooDeep }
            visits += 1
            guard visits <= maxVisits else { throw BinaryPlistError.tooLarge }
            guard index >= 0, index < count else { throw BinaryPlistError.malformed("object reference") }
            let offset = try readBigEndian(bytes, at: tableOffset + index * offsetSize, size: offsetSize)  // index < count, table validated
            guard offset >= 8, offset < trailerOffset else { throw BinaryPlistError.malformed("object offset") }
            let marker = bytes[offset]
            let high = marker >> 4
            let low = Int(marker & 0x0F)
            switch high {
            case 0x0:
                switch marker {
                case 0x00: return .null
                case 0x08: return .bool(false)
                case 0x09: return .bool(true)
                default: throw BinaryPlistError.unsupported(marker)
                }
            case 0x1:
                let size = 1 << low
                guard size <= 16 else { throw BinaryPlistError.malformed("integer size") }
                try require(offset + 1 + size)
                // 16-byte integers are rare; the low 8 bytes hold the value that matters here.
                let start = size == 16 ? offset + 9 : offset + 1
                return .integer(Int64(bitPattern: UInt64(try readBigEndian64(bytes, at: start, size: min(size, 8)))))
            case 0x2:
                let size = 1 << low
                try require(offset + 1 + size)
                if size == 4 {
                    let bits = UInt32(try readBigEndian(bytes, at: offset + 1, size: 4))
                    return .real(Double(Float(bitPattern: bits)))
                }
                if size == 8 {
                    return .real(Double(bitPattern: try readBigEndian64(bytes, at: offset + 1, size: 8)))
                }
                throw BinaryPlistError.unsupported(marker)
            case 0x3:
                // Date: kept as its raw seconds so nothing is lost.
                try require(offset + 9)
                return .real(Double(bitPattern: try readBigEndian64(bytes, at: offset + 1, size: 8)))
            case 0x4:
                let (length, start) = try lengthAndStart(offset: offset, low: low)
                try require(start, count: length)
                return .data(Data(bytes[start..<start + length]))
            case 0x5:
                let (length, start) = try lengthAndStart(offset: offset, low: low)
                try require(start, count: length)
                return .string(String(decoding: bytes[start..<start + length], as: UTF8.self))
            case 0x6:
                let (length, start) = try lengthAndStart(offset: offset, low: low)
                try require(start, count: length, unit: 2)
                var units: [UInt16] = []
                units.reserveCapacity(length)
                for unit in 0..<length {
                    units.append(UInt16(bytes[start + unit * 2]) << 8 | UInt16(bytes[start + unit * 2 + 1]))
                }
                return .string(String(decoding: units, as: UTF16.self))
            case 0x8:
                let size = low + 1
                try require(offset + 1 + size)
                return .uid(try readBigEndian64(bytes, at: offset + 1, size: min(size, 8)))
            case 0xA, 0xC:
                let (length, start) = try lengthAndStart(offset: offset, low: low)
                try require(start, count: length, unit: refSize)
                var items: [BinaryPlistValue] = []
                items.reserveCapacity(length)
                for item in 0..<length {
                    let ref = try readBigEndian(bytes, at: start + item * refSize, size: refSize)
                    items.append(try object(ref, depth: depth + 1))
                }
                return .array(items)
            case 0xD:
                let (length, start) = try lengthAndStart(offset: offset, low: low)
                try require(start, count: length, unit: refSize * 2)
                var entries: [BinaryPlistEntry] = []
                entries.reserveCapacity(length)
                for item in 0..<length {
                    let keyRef = try readBigEndian(bytes, at: start + item * refSize, size: refSize)
                    let valueRef = try readBigEndian(bytes, at: start + (length + item) * refSize, size: refSize)
                    guard case .string(let key) = try object(keyRef, depth: depth + 1) else {
                        throw BinaryPlistError.malformed("dictionary key")
                    }
                    entries.append(BinaryPlistEntry(key: key, value: try object(valueRef, depth: depth + 1)))
                }
                return .dictionary(entries)
            default:
                throw BinaryPlistError.unsupported(marker)
            }
        }

        private func require(_ end: Int) throws {
            guard end <= trailerOffset else { throw BinaryPlistError.truncated }
        }

        /// Requires `count * unit` bytes starting at `start` to fit before the trailer. `count` comes from the
        /// device, so every step reports overflow instead of trapping (a trap would take the daemon down).
        private func require(_ start: Int, count: Int, unit: Int = 1) throws {
            let (span, spanOverflow) = count.multipliedReportingOverflow(by: unit)
            let (end, endOverflow) = start.addingReportingOverflow(span)
            guard !spanOverflow, !endOverflow else { throw BinaryPlistError.truncated }
            try require(end)
        }

        /// Length from the marker nibble, or from the integer object that follows when the nibble is 0xF.
        private func lengthAndStart(offset: Int, low: Int) throws -> (Int, Int) {
            guard low == 0x0F else { return (low, offset + 1) }
            try require(offset + 2)
            let intMarker = bytes[offset + 1]
            guard intMarker >> 4 == 0x1 else { throw BinaryPlistError.malformed("length marker") }
            let size = 1 << Int(intMarker & 0x0F)
            guard size <= 8 else { throw BinaryPlistError.malformed("length size") }
            try require(offset + 2 + size)
            let length = try readBigEndian(bytes, at: offset + 2, size: size)
            return (length, offset + 2 + size)
        }
    }

    private static func readBigEndian(_ bytes: [UInt8], at offset: Int, size: Int) throws -> Int {
        let value = try readBigEndian64(bytes, at: offset, size: size)
        guard value <= UInt64(Int.max) else { throw BinaryPlistError.malformed("value out of range") }
        return Int(value)
    }

    private static func readBigEndian64(_ bytes: [UInt8], at offset: Int, size: Int) throws -> UInt64 {
        guard offset >= 0, size >= 1, size <= 8, offset + size <= bytes.count else { throw BinaryPlistError.truncated }
        var value: UInt64 = 0
        for index in 0..<size { value = value << 8 | UInt64(bytes[offset + index]) }
        return value
    }

    // MARK: Writing

    static func encode(_ root: BinaryPlistValue) -> Data {
        var writer = Writer()
        let top = writer.add(root)
        return writer.finish(top: top)
    }

    private struct Writer {
        var body: [UInt8] = [UInt8](BinaryPlist.header)
        var offsets: [Int] = []
        var refSize = 1

        /// Objects are numbered in pre-order. Two passes: flatten into an ordered list (so the reference width is
        /// known), then write each object. The root is always object 0.
        mutating func add(_ value: BinaryPlistValue) -> Int {
            var flat: [BinaryPlistValue] = []
            var refs: [[Int]] = []
            flatten(value, into: &flat, refs: &refs)
            let refSize = flat.count < 256 ? 1 : (flat.count < 65536 ? 2 : 4)
            for (index, item) in flat.enumerated() {
                offsets.append(body.count)
                write(item, refs: refs[index], refSize: refSize)
            }
            self.refSize = refSize
            return 0
        }

        private func flatten(_ value: BinaryPlistValue, into flat: inout [BinaryPlistValue], refs: inout [[Int]]) {
            let index = flat.count
            flat.append(value)
            refs.append([])
            switch value {
            case .array(let items):
                var children: [Int] = []
                for item in items {
                    children.append(flat.count)
                    flatten(item, into: &flat, refs: &refs)
                }
                refs[index] = children
            case .dictionary(let entries):
                var keys: [Int] = []
                var values: [Int] = []
                for entry in entries {
                    keys.append(flat.count)
                    flatten(.string(entry.key), into: &flat, refs: &refs)
                    values.append(flat.count)
                    flatten(entry.value, into: &flat, refs: &refs)
                }
                refs[index] = keys + values
            default:
                break
            }
        }

        private mutating func write(_ value: BinaryPlistValue, refs: [Int], refSize: Int) {
            switch value {
            case .null: body.append(0x00)
            case .bool(let flag): body.append(flag ? 0x09 : 0x08)
            case .integer(let number): writeInteger(number)
            case .real(let number):
                body.append(0x23)
                appendBigEndian(number.bitPattern, size: 8)
            case .string(let text):
                if text.utf8.allSatisfy({ $0 < 0x80 }) {
                    writeMarker(0x50, length: text.utf8.count)
                    body.append(contentsOf: text.utf8)
                } else {
                    let units = Array(text.utf16)
                    writeMarker(0x60, length: units.count)
                    for unit in units { appendBigEndian(UInt64(unit), size: 2) }
                }
            case .data(let data):
                writeMarker(0x40, length: data.count)
                body.append(contentsOf: data)
            case .uid(let number):
                let size = number < 0x100 ? 1 : (number < 0x10000 ? 2 : (number < 0x1_0000_0000 ? 4 : 8))
                body.append(0x80 | UInt8(size - 1))
                appendBigEndian(number, size: size)
            case .array(let items):
                writeMarker(0xA0, length: items.count)
                for ref in refs { appendBigEndian(UInt64(ref), size: refSize) }
            case .dictionary(let entries):
                writeMarker(0xD0, length: entries.count)
                for ref in refs { appendBigEndian(UInt64(ref), size: refSize) }
            }
        }

        private mutating func writeInteger(_ number: Int64) {
            if number >= 0 && number < 0x100 {
                body.append(0x10)
                appendBigEndian(UInt64(number), size: 1)
            } else if number >= 0 && number < 0x10000 {
                body.append(0x11)
                appendBigEndian(UInt64(number), size: 2)
            } else if number >= 0 && number < 0x1_0000_0000 {
                body.append(0x12)
                appendBigEndian(UInt64(number), size: 4)
            } else {
                body.append(0x13)
                appendBigEndian(UInt64(bitPattern: number), size: 8)
            }
        }

        private mutating func writeMarker(_ base: UInt8, length: Int) {
            if length < 15 {
                body.append(base | UInt8(length))
            } else {
                body.append(base | 0x0F)
                writeInteger(Int64(length))
            }
        }

        private mutating func appendBigEndian(_ value: UInt64, size: Int) {
            for shift in stride(from: (size - 1) * 8, through: 0, by: -8) {
                body.append(UInt8((value >> UInt64(shift)) & 0xFF))
            }
        }

        mutating func finish(top: Int) -> Data {
            let tableOffset = body.count
            let offsetSize = tableOffset < 256 ? 1 : (tableOffset < 65536 ? 2 : (tableOffset < 1 << 32 ? 4 : 8))
            for offset in offsets { appendBigEndian(UInt64(offset), size: offsetSize) }
            body.append(contentsOf: [UInt8](repeating: 0, count: 6))
            body.append(UInt8(offsetSize))
            body.append(UInt8(refSize))
            appendBigEndian(UInt64(offsets.count), size: 8)
            appendBigEndian(UInt64(top), size: 8)
            appendBigEndian(UInt64(tableOffset), size: 8)
            return Data(body)
        }
    }
}
