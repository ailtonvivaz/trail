import Foundation
import Testing
@testable import TrailAndroidEmulator

@Suite("Android Emulator frame mapping")
struct AndroidEmulatorFrameMappingTests {
    @Test("The handle is the literal path, not percent-encoded, so a folder with a space works")
    func handleKeepsLiteralPath() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail mapping \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let mapping = try AndroidEmulatorFrameMapping(
            url: directory.appendingPathComponent("emulator-5554-1.frames", isDirectory: false),
            byteCount: 4_096
        )
        defer { mapping.remove() }
        #expect(mapping.handle == "file://" + mapping.url.path)
        #expect(mapping.handle.contains("trail mapping "))
        #expect(!mapping.handle.contains("%20"))
        #expect(FileManager.default.fileExists(atPath: String(mapping.handle.dropFirst("file://".count))))
    }
}
