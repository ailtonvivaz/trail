import Foundation
import Testing

@testable import TrailAndroidEmulator

@Suite("Android platform setup license store")
struct AndroidPlatformSetupLicenseStoreTests {
    private let sdkHash = "24333f8a63b6825ea9c5514f83c2829b004d1fee"
    private let armHash = "859f317696f67ef3d7f30a50a5560e7834b43903"

    private func write(_ text: String, id: String, in sdk: URL) throws {
        let dir = sdk.appendingPathComponent("licenses", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try text.write(to: dir.appendingPathComponent(id), atomically: true, encoding: .utf8)
    }

    private func read(_ id: String, in sdk: URL) throws -> String {
        try String(contentsOf: sdk.appendingPathComponent("licenses/\(id)"), encoding: .utf8)
    }

    @Test func acceptCreatesFileAndIsAccepted() throws {
        let sdk = makeSetupTempDirectory()
        defer { try? FileManager.default.removeItem(at: sdk) }
        let store = AndroidLicenseStore()
        #expect(!store.isAccepted("android-sdk-license", sdkRoot: sdk))
        try store.accept(["android-sdk-license", "android-sdk-arm-dbt-license"], sdkRoot: sdk)
        #expect(store.isAccepted("android-sdk-license", sdkRoot: sdk))
        #expect(store.isAccepted("android-sdk-arm-dbt-license", sdkRoot: sdk))
        #expect(try read("android-sdk-arm-dbt-license", in: sdk) == armHash + "\n")
    }

    @Test func appendKeepsForeignHashLine() throws {
        let sdk = makeSetupTempDirectory()
        defer { try? FileManager.default.removeItem(at: sdk) }
        try write("\nfffffffffffffffffffffffffffffffffffffff0", id: "android-sdk-license", in: sdk)
        try AndroidLicenseStore().accept(["android-sdk-license"], sdkRoot: sdk)
        #expect(
            try read("android-sdk-license", in: sdk)
                == "\nfffffffffffffffffffffffffffffffffffffff0\n\(sdkHash)\n")
    }

    @Test func acceptIsIdempotent() throws {
        let sdk = makeSetupTempDirectory()
        defer { try? FileManager.default.removeItem(at: sdk) }
        try write("  \(sdkHash)  \n", id: "android-sdk-license", in: sdk)
        let before = try read("android-sdk-license", in: sdk)
        try AndroidLicenseStore().accept(["android-sdk-license"], sdkRoot: sdk)
        #expect(try read("android-sdk-license", in: sdk) == before)
        #expect(AndroidLicenseStore().isAccepted("android-sdk-license", sdkRoot: sdk))
    }

    @Test func foreignHashAloneIsNotAccepted() throws {
        let sdk = makeSetupTempDirectory()
        defer { try? FileManager.default.removeItem(at: sdk) }
        try write("fffffffffffffffffffffffffffffffffffffff0\n", id: "android-sdk-license", in: sdk)
        #expect(!AndroidLicenseStore().isAccepted("android-sdk-license", sdkRoot: sdk))
    }

    @Test func previewLicenseIsUnsupportedAndWritesNothing() throws {
        let sdk = makeSetupTempDirectory()
        defer { try? FileManager.default.removeItem(at: sdk) }
        #expect(throws: AndroidLicenseError.unsupported(id: "android-sdk-preview-license")) {
            try AndroidLicenseStore().accept(
                ["android-sdk-license", "android-sdk-preview-license"], sdkRoot: sdk)
        }
        #expect(!FileManager.default.fileExists(atPath: sdk.appendingPathComponent("licenses").path))
    }
}
