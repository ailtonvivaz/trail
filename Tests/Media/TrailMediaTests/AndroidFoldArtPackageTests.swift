import Foundation
import Testing
@testable import TrailMedia

/// The Android fold's art as the daemon serves it: one file, the same bytes for the same art, and
/// nothing a malformed file can write outside the folder it is unpacked in.
@Suite("Android fold art package")
struct AndroidFoldArtPackageTests {
    @Test("Every fold is served by the daemon: Apple's asset for the Duo, the packed art for an Android fold")
    func servedFormats() {
        #expect(FoldDeviceModel.iPhoneDuo.servedFormat == .usdz)
        #expect(FoldDeviceModel.pixelFold.servedFormat == .androidFoldArt)
        #expect(FoldDeviceModel.pixel9ProFold.servedFormat == .androidFoldArt)
        #expect(FoldDeviceModel.pixel10ProFold.servedFormat == .androidFoldArt)
    }

    @Test("Packing the skin's art and unpacking it gives back the same files, and the same art packs the same bytes")
    func roundTrip() throws {
        let spec = AndroidFoldModelSpec.pixel10ProFold
        let skin = try Self.temporaryDirectory()
        let out = try Self.temporaryDirectory()
        defer { Self.remove(skin, out) }
        for (index, path) in AndroidFoldArtPackage.artPaths(of: spec).enumerated() {
            let url = skin.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: UInt8(index + 1), count: 1_000 + index).write(to: url)
        }

        let package = try AndroidFoldArtPackage.pack(spec: spec, skinDirectory: skin)
        #expect(try AndroidFoldArtPackage.pack(spec: spec, skinDirectory: skin) == package)
        let file = out.appendingPathComponent("art.androidFoldArt")
        try package.write(to: file)
        let unpacked = out.appendingPathComponent("skin", isDirectory: true)
        try AndroidFoldArtPackage.unpack(file, spec: spec, into: unpacked)
        for path in AndroidFoldArtPackage.artPaths(of: spec) {
            #expect(
                try Data(contentsOf: unpacked.appendingPathComponent(path))
                    == Data(contentsOf: skin.appendingPathComponent(path))
            )
        }
    }

    @Test("A skin without the spec's art does not pack")
    func missingArt() throws {
        let skin = try Self.temporaryDirectory()
        defer { Self.remove(skin) }
        #expect(throws: AndroidFoldArtPackage.PackageError.self) {
            try AndroidFoldArtPackage.pack(spec: .pixelFold, skinDirectory: skin)
        }
    }

    @Test("A malformed package is refused: bad magic, truncated, trailing bytes, a path that leaves the folder")
    func malformed() throws {
        let good = try AndroidFoldArtPackage.encode([("closed/back.webp", Data([1, 2, 3]))])
        #expect(try AndroidFoldArtPackage.decode(good).map(\.path) == ["closed/back.webp"])
        #expect(throws: AndroidFoldArtPackage.PackageError.self) {
            try AndroidFoldArtPackage.decode(Data("NOTTRAIL".utf8) + good.dropFirst(8))
        }
        #expect(throws: AndroidFoldArtPackage.PackageError.self) {
            try AndroidFoldArtPackage.decode(good.dropLast())
        }
        #expect(throws: AndroidFoldArtPackage.PackageError.self) {
            try AndroidFoldArtPackage.decode(good + Data([0]))
        }
        for path in ["../escape.png", "/etc/passwd", "a//b.png", "a/../../b.png", ""] {
            #expect(throws: AndroidFoldArtPackage.PackageError.self) {
                try AndroidFoldArtPackage.encode([(path, Data([1]))])
            }
            #expect(!AndroidFoldArtPackage.isSafe(path))
        }
    }

    @Test("A package without every art the spec names is refused on unpacking")
    func unpackNeedsEveryArt() throws {
        let spec = AndroidFoldModelSpec.pixel9ProFold
        let out = try Self.temporaryDirectory()
        defer { Self.remove(out) }
        let file = out.appendingPathComponent("art.androidFoldArt")
        try AndroidFoldArtPackage.encode([(spec.cover.art, Data([1]))]).write(to: file)
        #expect(throws: AndroidFoldArtPackage.PackageError.artMissing(spec.inner.art)) {
            try AndroidFoldArtPackage.unpack(file, spec: spec, into: out.appendingPathComponent("skin"))
        }
    }

    private static func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("AndroidFoldArtPackageTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func remove(_ urls: URL...) {
        for url in urls {
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                Issue.record("Could not remove a test folder: \(error)")
            }
        }
    }
}
