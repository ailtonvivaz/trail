import Foundation

/// Reads the target platform of a Mach-O executable from its first bytes (`LC_BUILD_VERSION`), to refuse an
/// iOS Simulator build before uploading it to a device. Thin or fat, little-endian 64-bit (the only arm64 shape).
public enum MachOPlatform {
    public enum Platform: UInt32, Sendable, Hashable {
        case macOS = 1
        case iOS = 2
        case tvOS = 3
        case watchOS = 4
        case bridgeOS = 5
        case macCatalyst = 6
        case iOSSimulator = 7
        case tvOSSimulator = 8
        case watchOSSimulator = 9
        case visionOS = 11
        case visionOSSimulator = 12

        public var isSimulator: Bool {
            switch self {
            case .iOSSimulator, .tvOSSimulator, .watchOSSimulator, .visionOSSimulator: true
            default: false
            }
        }
    }

    private static let magic64: UInt32 = 0xFEED_FACF
    private static let fatMagic: UInt32 = 0xCAFE_BABE // big-endian on disk
    private static let lcBuildVersion: UInt32 = 0x32

    /// Every platform the slices declare (a fat file can hold several). Empty when `header` is not a Mach-O
    /// this reader understands or no slice has `LC_BUILD_VERSION`.
    public static func platforms(inHeader header: Data) -> [UInt32] {
        guard header.count >= 8 else { return [] }
        if bigEndian32(header, 0) == fatMagic {
            let count = Int(bigEndian32(header, 4))
            guard count > 0, count < 16 else { return [] }
            var result: [UInt32] = []
            for index in 0 ..< count {
                let entry = 8 + index * 20
                guard header.count >= entry + 20 else { break }
                let offset = Int(bigEndian32(header, entry + 8))
                guard offset < header.count else { continue }
                result += slicePlatforms(header, base: offset)
            }
            return result
        }
        return slicePlatforms(header, base: 0)
    }

    /// True when every slice that declares a platform is a simulator one.
    public static func isSimulatorOnly(header: Data) -> Bool {
        let found = platforms(inHeader: header).compactMap(Platform.init(rawValue:))
        return !found.isEmpty && found.allSatisfy(\.isSimulator)
    }

    private static func slicePlatforms(_ data: Data, base: Int) -> [UInt32] {
        guard data.count >= base + 32, littleEndian32(data, base) == magic64 else { return [] }
        let commandCount = Int(littleEndian32(data, base + 16))
        var cursor = base + 32
        var result: [UInt32] = []
        for _ in 0 ..< min(commandCount, 512) {
            guard data.count >= cursor + 8 else { break }
            let command = littleEndian32(data, cursor)
            let size = Int(littleEndian32(data, cursor + 4))
            guard size >= 8 else { break }
            if command == lcBuildVersion, data.count >= cursor + 12 {
                result.append(littleEndian32(data, cursor + 8))
            }
            cursor += size
        }
        return result
    }

    private static func littleEndian32(_ data: Data, _ offset: Int) -> UInt32 {
        let start = data.startIndex + offset
        return UInt32(data[start]) | UInt32(data[start + 1]) << 8 | UInt32(data[start + 2]) << 16
            | UInt32(data[start + 3]) << 24
    }

    private static func bigEndian32(_ data: Data, _ offset: Int) -> UInt32 {
        let start = data.startIndex + offset
        return UInt32(data[start]) << 24 | UInt32(data[start + 1]) << 16 | UInt32(data[start + 2]) << 8
            | UInt32(data[start + 3])
    }
}
