import Foundation
import Testing

@testable import TrailAndroidShared

/// adb layouts on a temp disk: Homebrew cask (symlink into the Caskroom), loose binary, SDK.
@Suite("Android adb installation and resolution")
struct AndroidAdbInstallationTests {
    private func makeRoot() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-adb-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    private func writeAdb(in folder: URL, revision: String?) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let adb = folder.appendingPathComponent("adb")
        try "#!/bin/sh\n".write(to: adb, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: adb.path)
        if let revision {
            try "Pkg.UserSrc=false\nPkg.Revision=\(revision)\n"
                .write(to: folder.appendingPathComponent("source.properties"), atomically: true, encoding: .utf8)
        }
        return adb
    }

    private func environment(path: String, home: URL) -> AndroidHostEnvironment {
        AndroidHostEnvironment(variables: ["PATH": path, "HOME": home.path], platform: .posix)
    }

    @Test("Cask layout: a symlink into a platform-tools folder with source.properties is revisioned")
    func caskLayout() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let real = try writeAdb(in: root.appendingPathComponent("Caskroom/37.0.1/platform-tools"), revision: "37.0.1")
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let link = bin.appendingPathComponent("adb")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        let installation = AndroidAdbInstallation.inspect(executablePath: link.path)

        #expect(installation.revision == "37.0.1")
    }

    @Test("A loose adb (no source.properties) and a missing one are loose")
    func looseAdb() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let adb = try writeAdb(in: root.appendingPathComponent("tools"), revision: nil)

        #expect(AndroidAdbInstallation.inspect(executablePath: adb.path) == .loose)
        #expect(AndroidAdbInstallation.inspect(executablePath: root.path + "/nowhere/adb") == .loose)
    }

    @Test("A source.properties of another package does not make the folder platform-tools")
    func otherPackage() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let adb = try writeAdb(in: root.appendingPathComponent("x"), revision: nil)
        try "Pkg.Path=emulator\nPkg.Revision=35.4.9\n"
            .write(to: root.appendingPathComponent("x/source.properties"), atomically: true, encoding: .utf8)

        #expect(AndroidAdbInstallation.inspect(executablePath: adb.path) == .loose)
    }

    @Test("An adb in a real folder beats a loose one that comes first on the PATH")
    func revisionedBeatsLoose() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let loose = try writeAdb(in: root.appendingPathComponent("loose"), revision: nil)
        let sdkAdb = try writeAdb(in: root.appendingPathComponent("home/Library/Android/sdk/platform-tools"), revision: "37.0.1")

        let resolved = try AndroidHostToolResolver().resolve(
            .adb,
            environment: environment(path: loose.deletingLastPathComponent().path, home: root.appendingPathComponent("home")))

        #expect(resolved.executablePath == sdkAdb.path)
        #expect(resolved.source == .knownLocation)
    }

    @Test("A loose adb alone is used")
    func looseAlone() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let loose = try writeAdb(in: root.appendingPathComponent("loose"), revision: nil)

        let resolved = try AndroidHostToolResolver().resolve(
            .adb,
            environment: environment(path: loose.deletingLastPathComponent().path, home: root.appendingPathComponent("home")))

        #expect(resolved.executablePath == loose.path)
        #expect(resolved.source == .path(index: 0))
    }

    @Test("Without a real folder anywhere, the first loose adb wins in PATH order")
    func firstLooseWins() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try writeAdb(in: root.appendingPathComponent("a"), revision: nil)
        let second = try writeAdb(in: root.appendingPathComponent("b"), revision: nil)
        let path = "\(first.deletingLastPathComponent().path):\(second.deletingLastPathComponent().path)"

        let resolved = try AndroidHostToolResolver().resolve(
            .adb, environment: environment(path: path, home: root.appendingPathComponent("home")))

        #expect(resolved.executablePath == first.path)
    }

    @Test("ANDROID_HOME stays explicit: a loose-free SDK there wins over everything")
    func androidHomeKeepsPlace() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let sdkAdb = try writeAdb(in: root.appendingPathComponent("sdk/platform-tools"), revision: nil)
        let other = try writeAdb(in: root.appendingPathComponent("other"), revision: "36.0.0")
        let env = AndroidHostEnvironment(
            variables: ["ANDROID_HOME": root.appendingPathComponent("sdk").path,
                        "PATH": other.deletingLastPathComponent().path],
            platform: .posix)

        let resolved = try AndroidHostToolResolver().resolve(.adb, environment: env)

        #expect(resolved.executablePath == sdkAdb.path)
        #expect(resolved.source == .androidHome)
    }

    @Test("Package-manager folders are a fallback after the PATH, for adb only")
    func packageManagerFallback() throws {
        let resolver = AndroidHostToolResolver(
            fileSystem: ExecutablePathsFileSystem(paths: ["/opt/homebrew/bin/adb", "/opt/homebrew/bin/emulator"]))
        let env = AndroidHostEnvironment(variables: ["PATH": "/usr/bin:/bin"], platform: .posix)

        let adb = try resolver.resolve(.adb, environment: env)

        #expect(adb.executablePath == "/opt/homebrew/bin/adb")
        #expect(adb.source == .packageManager(index: 0))
        #expect(throws: AndroidHostToolResolutionError.self) {
            try resolver.resolve(.emulator, environment: env)
        }
    }
}

private struct ExecutablePathsFileSystem: AndroidHostToolFileSystem {
    let paths: Set<String>

    func isExecutableFile(atPath path: String, platform: AndroidHostPlatform) -> Bool {
        paths.contains(path)
    }
}
