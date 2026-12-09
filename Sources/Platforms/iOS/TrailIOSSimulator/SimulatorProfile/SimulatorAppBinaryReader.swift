import Foundation

/// What an app's own Mach-O says about it, read straight from the file: the entitlements a
/// Simulator build embeds in `__TEXT,__entitlements` (it is not code signed, so `codesign` sees
/// none), and the frameworks it links.
///
/// Thin or universal 64-bit; a universal binary is read from its arm64 slice (the first otherwise).
struct SimulatorAppBinary: Sendable, Equatable {
    var entitlementsXML: String?
    var linkedLibraries: [String]

    static let headerReadLimit = 4 * 1_024 * 1_024

    static func read(at url: URL) -> SimulatorAppBinary? {
        guard let handle = FileHandle(forReadingAtPath: url.path) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 4_096), head.count >= 32 else { return nil }

        var sliceOffset = 0
        switch head.uint32(at: 0, bigEndian: false) {
        case 0xFEED_FACF:
            break
        case 0xBEBA_FECA: // FAT_MAGIC, big-endian on disk
            let count = Int(head.uint32(at: 4, bigEndian: true))
            var chosen: Int?
            for index in 0 ..< min(count, 16) {
                let base = 8 + index * 20
                guard base + 20 <= head.count else { break }
                let cpuType = head.uint32(at: base, bigEndian: true)
                let offset = Int(head.uint32(at: base + 8, bigEndian: true))
                if chosen == nil { chosen = offset }
                if cpuType == 0x0100_000C { chosen = offset; break } // CPU_TYPE_ARM64
            }
            guard let chosen else { return nil }
            sliceOffset = chosen
        default:
            return nil
        }

        do {
            try handle.seek(toOffset: UInt64(sliceOffset))
        } catch {
            return nil
        }
        guard let header = try? handle.read(upToCount: headerReadLimit),
              header.count >= 32,
              header.uint32(at: 0, bigEndian: false) == 0xFEED_FACF
        else { return nil }

        let commandCount = Int(header.uint32(at: 16, bigEndian: false))
        var cursor = 32
        var libraries: [String] = []
        var entitlementsRange: (offset: Int, size: Int)?
        for _ in 0 ..< commandCount {
            guard cursor + 8 <= header.count else { break }
            let command = header.uint32(at: cursor, bigEndian: false)
            let size = Int(header.uint32(at: cursor + 4, bigEndian: false))
            guard size >= 8, cursor + size <= header.count else { break }
            switch command {
            case 0xC, 0x8000_0018, 0x8000_001F, 0x8000_0023:
                // LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB, LC_LOAD_UPWARD_DYLIB
                let nameOffset = Int(header.uint32(at: cursor + 8, bigEndian: false))
                if nameOffset < size,
                   let name = header.cString(from: cursor + nameOffset, limit: cursor + size)
                {
                    libraries.append(name)
                }
            case 0x19: // LC_SEGMENT_64
                let segment = header.fixedString(at: cursor + 8, length: 16)
                let sections = Int(header.uint32(at: cursor + 64, bigEndian: false))
                guard segment == "__TEXT" else { break }
                for index in 0 ..< sections {
                    let base = cursor + 72 + index * 80
                    guard base + 80 <= cursor + size else { break }
                    guard header.fixedString(at: base, length: 16) == "__entitlements" else { continue }
                    let sectionSize = Int(header.uint64(at: base + 40))
                    let fileOffset = Int(header.uint32(at: base + 48, bigEndian: false))
                    entitlementsRange = (fileOffset, sectionSize)
                }
            default:
                break
            }
            cursor += size
        }

        var entitlements: String?
        if let range = entitlementsRange, range.size > 0, range.size <= 1_024 * 1_024 {
            do {
                try handle.seek(toOffset: UInt64(sliceOffset + range.offset))
                if let data = try handle.read(upToCount: range.size) {
                    entitlements = String(data: data, encoding: .utf8)
                }
            } catch {
                entitlements = nil
            }
        }
        return SimulatorAppBinary(entitlementsXML: entitlements, linkedLibraries: libraries)
    }
}

private extension Data {
    func uint32(at offset: Int, bigEndian: Bool) -> UInt32 {
        guard offset >= 0, offset + 4 <= count else { return 0 }
        var value: UInt32 = 0
        for index in 0 ..< 4 {
            let byte = UInt32(self[startIndex + offset + index])
            value |= bigEndian ? byte << (8 * (3 - index)) : byte << (8 * index)
        }
        return value
    }

    func uint64(at offset: Int) -> UInt64 {
        UInt64(uint32(at: offset, bigEndian: false)) | (UInt64(uint32(at: offset + 4, bigEndian: false)) << 32)
    }

    func fixedString(at offset: Int, length: Int) -> String {
        guard offset >= 0, offset + length <= count else { return "" }
        let bytes = self[(startIndex + offset) ..< (startIndex + offset + length)].prefix { $0 != 0 }
        return String(decoding: bytes, as: UTF8.self)
    }

    func cString(from offset: Int, limit: Int) -> String? {
        guard offset >= 0, offset < Swift.min(limit, count) else { return nil }
        let bytes = self[(startIndex + offset) ..< (startIndex + Swift.min(limit, count))].prefix { $0 != 0 }
        return String(decoding: bytes, as: UTF8.self)
    }
}
