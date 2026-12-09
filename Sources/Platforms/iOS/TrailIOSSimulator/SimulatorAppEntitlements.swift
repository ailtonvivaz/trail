import Foundation
import MachO

/// What a Simulator app's executable says about its build: Debug or Release, and the link domains
/// it declares. The Simulator does not keep entitlements in the code signature (an ad-hoc
/// signature carries none); Xcode embeds them in the executable's `__TEXT,__entitlements` section.
struct SimulatorAppEntitlements: Equatable {
    /// A Debug build. Xcode never puts `get-task-allow` in a Simulator app's entitlements, so the
    /// executable tells: an Xcode 16+ Debug build (`ENABLE_DEBUG_DYLIB`, on by default) is a stub
    /// that links `@rpath/<Executable>.debug.dylib`. The link is read, never the file: installing
    /// over an app merges the bundles, so a Release build installed over a Debug one keeps the old
    /// `.debug.dylib` on disk. Debug when linked or `get-task-allow`; Release otherwise (a Debug
    /// build made with `ENABLE_DEBUG_DYLIB=NO` reads as Release); nil when unreadable.
    let debuggable: Bool?
    /// The hosts of `com.apple.developer.associated-domains` declared as `applinks:`.
    let linkDomains: [String]

    static let unknown = SimulatorAppEntitlements(debuggable: nil, linkDomains: [])

    init(debuggable: Bool?, linkDomains: [String]) {
        self.debuggable = debuggable
        self.linkDomains = linkDomains
    }

    init(propertyList: [String: Any]) {
        debuggable = propertyList["get-task-allow"] as? Bool ?? false
        let domains = propertyList["com.apple.developer.associated-domains"] as? [String] ?? []
        var hosts: [String] = []
        for entry in domains where entry.hasPrefix("applinks:") {
            // "applinks:example.com?mode=developer": the host only, each one once.
            guard let host = entry.dropFirst("applinks:".count).split(separator: "?").first.map(String.init),
                  !host.isEmpty, !hosts.contains(host)
            else { continue }
            hosts.append(host)
        }
        linkDomains = hosts
    }

    /// Reads the bundle's executable; `.unknown` when it cannot be read (logged).
    static func read(bundle bundleURL: URL) -> SimulatorAppEntitlements {
        let info = NSDictionary(contentsOf: bundleURL.appendingPathComponent("Info.plist")) as? [String: Any]
        guard let executable = info?["CFBundleExecutable"] as? String else {
            IOSSimulatorLog.runtime.debug("Entitlements skipped: no executable in \(bundleURL.path, privacy: .private)")
            return .unknown
        }
        let url = bundleURL.appendingPathComponent(executable)
        do {
            let data = try Data(contentsOf: url, options: .alwaysMapped)
            guard MachOReader.isMachO(data) else {
                IOSSimulatorLog.runtime.debug("Executable is not a 64-bit Mach-O: \(url.path, privacy: .private)")
                return .unknown
            }
            let linksDebugDylib = MachOReader.linkedLibraries(in: data)
                .contains { $0.hasSuffix("/\(executable).debug.dylib") }
            var declared = SimulatorAppEntitlements(debuggable: false, linkDomains: [])
            if let section = MachOReader.section(segment: "__TEXT", section: "__entitlements", in: data) {
                if let plist = try PropertyListSerialization.propertyList(from: section, format: nil) as? [String: Any] {
                    declared = SimulatorAppEntitlements(propertyList: plist)
                } else {
                    IOSSimulatorLog.runtime.debug("Entitlements section is not a dictionary in \(url.path, privacy: .private)")
                }
            }
            return SimulatorAppEntitlements(
                debuggable: linksDebugDylib || declared.debuggable == true,
                linkDomains: declared.linkDomains
            )
        } catch {
            IOSSimulatorLog.runtime.debug(
                "Entitlements unreadable in \(url.path, privacy: .private): \(error: error)"
            )
            return .unknown
        }
    }
}

/// Reads a 64-bit Mach-O file, thin or universal (the arm64 slice first): one section's bytes and
/// the libraries it links. The file belongs to an installed app, so it is untrusted: every read
/// is bounds-checked, every offset sum is overflow-checked, and a malformed file only answers
/// nil or nothing (never traps).
enum MachOReader {
    private static let maximumSlices = 16
    private static let maximumLoadCommands = 4_096
    private static let loadDylibCommands: Set<UInt32> = [
        UInt32(LC_LOAD_DYLIB), UInt32(LC_LOAD_WEAK_DYLIB), UInt32(LC_REEXPORT_DYLIB), UInt32(LC_LAZY_LOAD_DYLIB),
    ]

    static func isMachO(_ data: Data) -> Bool { !images(in: data).isEmpty }

    static func section(segment: String, section: String, in data: Data) -> Data? {
        for image in images(in: data) {
            if let found = thinSection(segment: segment, section: section, in: image) { return found }
        }
        return nil
    }

    /// The install names of the libraries the first image links (`LC_LOAD_DYLIB` and kin).
    static func linkedLibraries(in data: Data) -> [String] {
        guard let image = images(in: data).first else { return [] }
        var names: [String] = []
        forEachCommand(in: image) { command, offset, size in
            guard loadDylibCommands.contains(command),
                  let nameOffset = image.littleEndianUInt32(at: offset + 8).map(Int.init),
                  nameOffset < size,
                  let name = image.fixedString(at: offset + nameOffset, length: size - nameOffset)
            else { return }
            names.append(name)
        }
        return names
    }

    /// Each thin 64-bit image of the file, arm64 first.
    private static func images(in data: Data) -> [ByteReader] {
        let bytes = ByteReader(data: data)
        guard let magic = bytes.bigEndianUInt32(at: 0) else { return [] }
        guard magic == FAT_MAGIC || magic == FAT_MAGIC_64 else {
            return bytes.littleEndianUInt32(at: 0) == MH_MAGIC_64 ? [bytes] : []
        }
        guard let rawCount = bytes.bigEndianUInt32(at: 4) else { return [] }
        let count = min(Int(rawCount), maximumSlices)
        let entrySize = magic == FAT_MAGIC_64 ? 32 : 20
        var slices: [(cpu: UInt32, image: ByteReader)] = []
        for index in 0..<count {
            let base = 8 + index * entrySize
            guard let cpu = bytes.bigEndianUInt32(at: base) else { break }
            let offset: Int?
            let size: Int?
            if magic == FAT_MAGIC_64 {
                offset = bytes.bigEndianUInt64(at: base + 8).flatMap { Int(exactly: $0) }
                size = bytes.bigEndianUInt64(at: base + 16).flatMap { Int(exactly: $0) }
            } else {
                offset = bytes.bigEndianUInt32(at: base + 8).map { Int($0) }
                size = bytes.bigEndianUInt32(at: base + 12).map { Int($0) }
            }
            guard let offset, let size, bytes.contains(offset: offset, length: size) else { continue }
            let image = ByteReader(data: data, base: offset, length: size)
            guard image.littleEndianUInt32(at: 0) == MH_MAGIC_64 else { continue }
            slices.append((cpu, image))
        }
        let arm64 = UInt32(bitPattern: CPU_TYPE_ARM64)
        return slices.sorted { lhs, _ in lhs.cpu == arm64 }.map(\.image)
    }

    /// Visits each load command with its offset and size; stops at the first malformed one.
    private static func forEachCommand(in image: ByteReader, _ visit: (UInt32, Int, Int) -> Void) {
        guard let rawCommandCount = image.littleEndianUInt32(at: 16) else { return }
        var offset = MemoryLayout<mach_header_64>.size
        for _ in 0..<min(Int(rawCommandCount), maximumLoadCommands) {
            guard let command = image.littleEndianUInt32(at: offset),
                  let rawSize = image.littleEndianUInt32(at: offset + 4)
            else { return }
            let commandSize = Int(rawSize)
            guard commandSize >= 8, image.contains(offset: offset, length: commandSize) else { return }
            visit(command, offset, commandSize)
            let (next, overflow) = offset.addingReportingOverflow(commandSize)
            guard !overflow else { return }
            offset = next
        }
    }

    private static func thinSection(segment: String, section: String, in image: ByteReader) -> Data? {
        let segmentHeaderSize = MemoryLayout<segment_command_64>.size
        let sectionHeaderSize = MemoryLayout<section_64>.size
        var found: Data?
        var done = false
        forEachCommand(in: image) { command, offset, commandSize in
            guard !done, command == LC_SEGMENT_64,
                  commandSize >= segmentHeaderSize,
                  image.fixedString(at: offset + 8, length: 16) == segment,
                  let rawSectionCount = image.littleEndianUInt32(at: offset + 64)
            else { return }
            let sectionCount = Int(rawSectionCount)
            // The sections live inside this command; a count that does not fit is malformed.
            guard sectionCount <= (commandSize - segmentHeaderSize) / sectionHeaderSize else {
                done = true
                return
            }
            for index in 0..<sectionCount {
                let sectionOffset = offset + segmentHeaderSize + index * sectionHeaderSize
                guard image.fixedString(at: sectionOffset, length: 16) == section else { continue }
                done = true
                guard let rawSize = image.littleEndianUInt64(at: sectionOffset + 40),
                      let size = Int(exactly: rawSize),
                      let rawFileOffset = image.littleEndianUInt32(at: sectionOffset + 48)
                else { return }
                found = image.slice(offset: Int(rawFileOffset), length: size)
                return
            }
        }
        return found
    }
}

/// Bounds-checked reads inside `base ..< base + length` of a file; any read outside answers nil.
private struct ByteReader {
    let data: Data
    let base: Int
    let length: Int

    init(data: Data, base: Int = 0, length: Int? = nil) {
        self.data = data
        self.base = base
        self.length = length ?? data.count
    }

    /// Whether `offset ..< offset + length` lies inside this reader's range (and the file).
    func contains(offset: Int, length count: Int) -> Bool {
        guard offset >= 0, count >= 0 else { return false }
        let (end, overflow) = offset.addingReportingOverflow(count)
        guard !overflow, end <= length else { return false }
        let (absoluteEnd, absoluteOverflow) = base.addingReportingOverflow(end)
        return !absoluteOverflow && absoluteEnd <= data.count
    }

    func slice(offset: Int, length count: Int) -> Data? {
        guard contains(offset: offset, length: count) else { return nil }
        let start = data.startIndex + base + offset
        return data.subdata(in: start..<(start + count))
    }

    private func bytes(at offset: Int, count: Int) -> Data.SubSequence? {
        guard contains(offset: offset, length: count) else { return nil }
        let start = data.startIndex + base + offset
        return data[start..<(start + count)]
    }

    func littleEndianUInt32(at offset: Int) -> UInt32? {
        bytes(at: offset, count: 4)?.reversed().reduce(0) { $0 << 8 | UInt32($1) }
    }

    func littleEndianUInt64(at offset: Int) -> UInt64? {
        bytes(at: offset, count: 8)?.reversed().reduce(0) { $0 << 8 | UInt64($1) }
    }

    func bigEndianUInt32(at offset: Int) -> UInt32? {
        bytes(at: offset, count: 4)?.reduce(0) { $0 << 8 | UInt32($1) }
    }

    func bigEndianUInt64(at offset: Int) -> UInt64? {
        bytes(at: offset, count: 8)?.reduce(0) { $0 << 8 | UInt64($1) }
    }

    func fixedString(at offset: Int, length count: Int) -> String? {
        guard let field = bytes(at: offset, count: count) else { return nil }
        return String(decoding: field.prefix { $0 != 0 }, as: UTF8.self)
    }
}
