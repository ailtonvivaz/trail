#if canImport(Compression)
    import Compression
#else
    import LZ77
#endif
import Foundation
import Testing

@testable import TrailAndroidShared

@Suite("Android APK package identifier")
struct AndroidAPKPackageIdentifierTests {
    @Test("Reads the package from a stored and from a deflated manifest")
    func readsPackage() throws {
        for compress in [false, true] {
            let apk = try Self.writeAPK(package: "com.example.sample", compress: compress)
            defer { try? FileManager.default.removeItem(at: apk) }
            #expect(try AndroidAPKPackageIdentifier.read(from: apk) == "com.example.sample")
        }
    }

    @Test("Rejects a file that is not a ZIP and a ZIP without a manifest")
    func rejectsBadArchives() throws {
        let junk = FileManager.default.temporaryDirectory
            .appendingPathComponent("junk-\(UUID().uuidString).apk")
        try Data("not a zip".utf8).write(to: junk)
        defer { try? FileManager.default.removeItem(at: junk) }
        #expect(throws: AndroidAPKPackageIdentifier.ReadError.notAZip) {
            try AndroidAPKPackageIdentifier.read(from: junk)
        }
        let empty = Self.zip(entry: "other.txt", payload: Data("x".utf8), method: 0, uncompressed: 1)
        #expect(throws: AndroidAPKPackageIdentifier.ReadError.manifestMissing) {
            try AndroidAPKPackageIdentifier.manifestData(in: empty)
        }
    }

    @Test("A manifest truncated at any offset throws instead of trapping")
    func truncatedManifestThrows() throws {
        for utf8 in [false, true] {
            let manifest = Self.axml(package: "com.example.sample", utf8: utf8)
            #expect(try AndroidAPKPackageIdentifier.packageName(inManifest: manifest) == "com.example.sample")
            for length in 0..<manifest.count {
                let truncated = Data(manifest.prefix(length))
                #expect(throws: AndroidAPKPackageIdentifier.ReadError.self) {
                    try AndroidAPKPackageIdentifier.packageName(inManifest: truncated)
                }
            }
        }
    }

    @Test("A corrupted manifest or archive never traps, whatever byte is damaged")
    func corruptedInputNeverTraps() throws {
        for utf8 in [false, true] {
            let manifest = Self.axml(package: "com.example.sample", utf8: utf8)
            for index in 0..<manifest.count {
                for value: UInt8 in [0x00, 0x7F, 0x80, 0xFF] {
                    var damaged = manifest
                    damaged[index] = value
                    _ = try? AndroidAPKPackageIdentifier.packageName(inManifest: damaged)
                }
            }
        }
        let archive = Self.zip(
            entry: "AndroidManifest.xml",
            payload: Self.axml(package: "com.example.sample"),
            method: 0,
            uncompressed: Self.axml(package: "com.example.sample").count
        )
        for length in 0..<archive.count {
            #expect(throws: AndroidAPKPackageIdentifier.ReadError.self) {
                try AndroidAPKPackageIdentifier.manifestData(in: Data(archive.prefix(length)))
            }
        }
        for index in 0..<archive.count {
            var damaged = archive
            damaged[index] = 0xFF
            _ = try? AndroidAPKPackageIdentifier.manifestData(in: damaged)
        }
    }

    // MARK: fixtures

    static func writeAPK(package: String, compress: Bool) throws -> URL {
        let manifest = axml(package: package)
        let data: Data
        if compress {
            #if canImport(Compression)
                var output = [UInt8](repeating: 0, count: manifest.count + 64)
                let written = manifest.withUnsafeBytes { source in
                    compression_encode_buffer(
                        &output, output.count,
                        source.bindMemory(to: UInt8.self).baseAddress!, manifest.count,
                        nil, COMPRESSION_ZLIB
                    )
                }
                let deflated = Data(output.prefix(written))
            #else
                var deflator = LZ77.Deflator(format: .ios, level: 7)
                deflator.push(Array(manifest)[...], last: true)
                var deflated = Data()
                while let chunk = deflator.pull() { deflated.append(contentsOf: chunk) }
            #endif
            data = zip(
                entry: "AndroidManifest.xml",
                payload: deflated,
                method: 8,
                uncompressed: manifest.count
            )
        } else {
            data = zip(
                entry: "AndroidManifest.xml", payload: manifest, method: 0,
                uncompressed: manifest.count
            )
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("apk-\(UUID().uuidString).apk")
        try data.write(to: url)
        return url
    }

    static func zip(entry: String, payload: Data, method: UInt16, uncompressed: Int) -> Data {
        let name = Data(entry.utf8)
        var local = Data()
        local.le32(0x0403_4b50); local.le16(20); local.le16(0); local.le16(method)
        local.le16(0); local.le16(0); local.le32(0)
        local.le32(UInt32(payload.count)); local.le32(UInt32(uncompressed))
        local.le16(UInt16(name.count)); local.le16(0)
        local.append(name); local.append(payload)
        var central = Data()
        central.le32(0x0201_4b50); central.le16(20); central.le16(20); central.le16(0)
        central.le16(method); central.le16(0); central.le16(0); central.le32(0)
        central.le32(UInt32(payload.count)); central.le32(UInt32(uncompressed))
        central.le16(UInt16(name.count)); central.le16(0); central.le16(0)
        central.le16(0); central.le16(0); central.le32(0); central.le32(0)
        central.append(name)
        var end = Data()
        end.le32(0x0605_4b50); end.le16(0); end.le16(0); end.le16(1); end.le16(1)
        end.le32(UInt32(central.count)); end.le32(UInt32(local.count)); end.le16(0)
        return local + central + end
    }

    /// Binary XML: a UTF-16 string pool and a root `<manifest package="...">` element.
    static func axml(package: String, utf8: Bool = false) -> Data {
        let strings = ["manifest", "package", package]
        var pool = Data()
        var offsets: [UInt32] = []
        for string in strings {
            offsets.append(UInt32(pool.count))
            if utf8 {
                let bytes = Array(string.utf8)
                pool.append(UInt8(bytes.count)); pool.append(UInt8(bytes.count))
                pool.append(contentsOf: bytes); pool.append(0)
            } else {
                let units = Array(string.utf16)
                pool.le16(UInt16(units.count))
                for unit in units { pool.le16(unit) }
                pool.le16(0)
            }
        }
        while pool.count % 4 != 0 { pool.append(0) }
        let stringsStart = 28 + strings.count * 4
        var stringChunk = Data()
        stringChunk.le16(0x0001); stringChunk.le16(28)
        stringChunk.le32(UInt32(stringsStart + pool.count))
        stringChunk.le32(UInt32(strings.count)); stringChunk.le32(0); stringChunk.le32(utf8 ? 0x100 : 0)
        stringChunk.le32(UInt32(stringsStart)); stringChunk.le32(0)
        for offset in offsets { stringChunk.le32(offset) }
        stringChunk.append(pool)
        var element = Data()
        element.le16(0x0102); element.le16(16); element.le32(56)
        element.le32(1); element.le32(0xFFFF_FFFF)
        element.le32(0xFFFF_FFFF); element.le32(0)
        element.le16(20); element.le16(20); element.le16(1)
        element.le16(0); element.le16(0); element.le16(0)
        element.le32(0xFFFF_FFFF); element.le32(1); element.le32(2)
        element.le16(8); element.append(0); element.append(3); element.le32(2)
        var file = Data()
        file.le16(0x0003); file.le16(8)
        file.le32(UInt32(8 + stringChunk.count + element.count))
        return file + stringChunk + element
    }
}

private extension Data {
    mutating func le16(_ value: UInt16) {
        append(UInt8(value & 0xFF)); append(UInt8(value >> 8))
    }

    mutating func le32(_ value: UInt32) {
        for shift in stride(from: 0, to: 32, by: 8) { append(UInt8((value >> UInt32(shift)) & 0xFF)) }
    }
}
