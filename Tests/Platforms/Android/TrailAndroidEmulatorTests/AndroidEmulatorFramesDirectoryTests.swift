import Foundation
import Testing
@testable import TrailAndroidEmulator

@Suite("Android Emulator frames directory")
struct AndroidEmulatorFramesDirectoryTests {
    private let data = URL(fileURLWithPath: "/home/user/.local/share/trail-dev/abc", isDirectory: true)
    private let cache = URL(fileURLWithPath: "/home/user/.local/share/trail-dev/abc/cache", isDirectory: true)

    @Test("The Mac keeps frames in Trail's cache")
    func mac() {
        let url = AndroidEmulatorFramesDirectory.resolve(
            dataDirectory: data, cacheDirectory: cache, host: .appleSilicon, environment: [:]
        )
        #expect(url.path == "/home/user/.local/share/trail-dev/abc/cache/emulator-frames")
    }

    @Test("Linux keeps frames in the runtime directory the Emulator allows, one folder per data directory")
    func linuxRuntimeDirectory() {
        let url = AndroidEmulatorFramesDirectory.resolve(
            dataDirectory: data, cacheDirectory: cache, host: .linuxX64,
            environment: ["XDG_RUNTIME_DIR": "/run/user/1000", "USER": "user"]
        )
        #expect(url.path.hasPrefix("/run/user/1000/avd/running/trail-frames-"))
        let other = AndroidEmulatorFramesDirectory.resolve(
            dataDirectory: URL(fileURLWithPath: "/home/user/.local/share/trail-dev/def", isDirectory: true),
            cacheDirectory: cache, host: .linuxX64,
            environment: ["XDG_RUNTIME_DIR": "/run/user/1000"]
        )
        #expect(other != url)
    }

    @Test("Without a runtime directory Linux uses the Emulator's own temporary folder")
    func linuxWithoutRuntimeDirectory() {
        let url = AndroidEmulatorFramesDirectory.resolve(
            dataDirectory: data, cacheDirectory: cache, host: .linuxX64, environment: ["USER": "user"]
        )
        #expect(url.path.hasPrefix("/tmp/android-user/trail-frames-"))
    }

    @Test("Without USER Linux names the folder after the account, not a fixed word")
    func linuxWithoutUser() {
        let url = AndroidEmulatorFramesDirectory.resolve(
            dataDirectory: data, cacheDirectory: cache, host: .linuxX64, environment: [:]
        )
        #expect(!url.path.hasPrefix("/tmp/android-unknown/"))
        #expect(url.path.hasPrefix("/tmp/android-"))
    }

    @Test("The frames folder is created private to the user")
    func preparesPrivateFolder() throws {
        let root = try temporaryRoot()
        defer { removeRoot(root) }
        let folder = root.appendingPathComponent("frames", isDirectory: true)
        try AndroidEmulatorFramesDirectory.preparePrivate(folder)
        let mode = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o700)
    }

    @Test("A frames folder others can write in is refused")
    func refusesSharedFolder() throws {
        let root = try temporaryRoot()
        defer { removeRoot(root) }
        let folder = root.appendingPathComponent("frames", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: folder.path)
        #expect(throws: (any Error).self) { try AndroidEmulatorFramesDirectory.preparePrivate(folder) }
    }

    @Test("A link in place of the frames folder is refused")
    func refusesLinkedFolder() throws {
        let root = try temporaryRoot()
        defer { removeRoot(root) }
        let target = root.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let folder = root.appendingPathComponent("frames", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: target)
        #expect(throws: (any Error).self) { try AndroidEmulatorFramesDirectory.preparePrivate(folder) }
    }

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-frames-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        return root
    }

    private func removeRoot(_ root: URL) {
        do {
            try FileManager.default.removeItem(at: root)
        } catch {
            Issue.record("Test folder not removed: \(error)")
        }
    }
}
