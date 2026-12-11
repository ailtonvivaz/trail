import Foundation
import Testing
@testable import TrailInstallation

struct TrailInstallationTests {
    private let home = URL(fileURLWithPath: "/Users/someone", isDirectory: true)

    @Test("The generated version matches the product version file")
    func generatedVersionMatchesSource() throws {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let version = try String(contentsOf: package.appendingPathComponent("VERSION"), encoding: .utf8)
        #expect(TrailProductVersion.current.description == version.trimmingCharacters(in: .newlines))
    }

    @Test("Product versions compare numerically and unknown versions sort first")
    func productVersionOrdering() throws {
        #expect(TrailProductVersion("dev") < TrailProductVersion("0.0.0"))
        #expect(TrailProductVersion("1.9.9") < TrailProductVersion("1.10.0"))
        #expect(TrailProductVersion("1.10.0") < TrailProductVersion("2.0.0"))
        let version = TrailProductVersion("1.10.0")
        let encoded = try JSONEncoder().encode(version)
        #expect(String(decoding: encoded, as: UTF8.self) == "\"1.10.0\"")
        #expect(try JSONDecoder().decode(TrailProductVersion.self, from: encoded) == version)
    }

    @Test("Product roots retain their on-disk layout")
    func productRoots() {
        let paths = TrailPaths(dataHome: home)
        let roots = [
            (paths.runtime, "runtime"), (paths.cache, "cache"), (paths.logs, "logs"),
            (paths.captures, "captures"), (paths.networkTraffic, "network-traffic"),
            (paths.certificateAuthority, "ca"), (paths.sessions, "sessions"),
            (paths.diagnostics, "diagnostics"),
        ]
        for (root, name) in roots {
            #expect(root == home.appendingPathComponent(name, isDirectory: true))
        }
    }

    @Test("The override always wins, in release and in development")
    func overrideWins() {
        for development in [false, true] {
            let resolved = TrailDataHome.resolve(
                environment: ["TRAIL_HOME": "/tmp-not/trail-x"],
                homeDirectory: home,
                daemonExecutable: URL(fileURLWithPath: "/a/traild"),
                development: development
            )
            #expect(resolved.path == "/tmp-not/trail-x")
        }
    }

    @Test("A release build shares one folder whichever traild it runs")
    func releaseSharesOneFolder() {
        let first = TrailDataHome.resolve(
            environment: [:], homeDirectory: home,
            daemonExecutable: URL(fileURLWithPath: "/Applications/Trail.app/Contents/MacOS/traild"),
            development: false
        )
        let second = TrailDataHome.resolve(
            environment: [:], homeDirectory: home,
            daemonExecutable: URL(fileURLWithPath: "/elsewhere/traild"),
            development: false
        )
        #expect(first == second)
        #if os(macOS)
        #expect(first.path == "/Users/someone/Library/Application Support/Trail")
        #endif
    }

    @Test("Development builds from different places get folders of their own, stable across runs")
    func developmentFolderPerBuild() {
        let worktreeA = URL(fileURLWithPath: "/w/a/Executables/.build/debug/traild")
        let worktreeB = URL(fileURLWithPath: "/w/b/Executables/.build/debug/traild")
        let a = TrailDataHome.resolve(environment: [:], homeDirectory: home, daemonExecutable: worktreeA, development: true)
        let b = TrailDataHome.resolve(environment: [:], homeDirectory: home, daemonExecutable: worktreeB, development: true)
        let aAgain = TrailDataHome.resolve(environment: [:], homeDirectory: home, daemonExecutable: worktreeA, development: true)

        #expect(a != b)
        #expect(a == aAgain)
        // The release folder plus `-dev`: `Trail-dev` on the Mac, `trail-dev` under XDG on Linux.
        let release = TrailDataHome.resolve(environment: [:], homeDirectory: home, daemonExecutable: worktreeA, development: false)
        #expect(a.deletingLastPathComponent().lastPathComponent == release.lastPathComponent + "-dev")
        #expect(TrailDataHome.developmentKey(for: worktreeA).count == 16)
    }

    @Test("A client and the daemon it starts land in the same development folder")
    func clientAndDaemonAgree() {
        let client = URL(fileURLWithPath: "/w/a/Trail.app/Contents/MacOS/Trail")
        let daemon = TrailDaemonExecutable.resolve(configured: nil, clientExecutable: client)
        #expect(daemon?.path == "/w/a/Trail.app/Contents/MacOS/traild")
        let fromClient = TrailDataHome.resolve(environment: [:], homeDirectory: home, daemonExecutable: daemon, development: true)
        let fromDaemon = TrailDataHome.resolve(
            environment: [:], homeDirectory: home,
            daemonExecutable: URL(fileURLWithPath: "/w/a/Trail.app/Contents/MacOS/traild"), development: true
        )
        #expect(fromClient == fromDaemon)
    }

    @Test("A configured traild beats the one beside the client")
    func configuredExecutableWins() {
        let resolved = TrailDaemonExecutable.resolve(
            configured: URL(fileURLWithPath: "/custom/traild"),
            clientExecutable: URL(fileURLWithPath: "/w/a/trail")
        )
        #expect(resolved?.path == "/custom/traild")
    }

    @Test("The daemon is found beside the installed command when invoked through a link")
    func resolvesDaemonThroughLinks() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("trail-links-\(UUID().uuidString)")
        let installation = root.appendingPathComponent("installation")
        try files.createDirectory(at: installation, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let command = installation.appendingPathComponent("trail")
        try Data().write(to: command)
        let direct = root.appendingPathComponent("direct")
        let chain = root.appendingPathComponent("chain")
        let relative = root.appendingPathComponent("relative")
        try files.createSymbolicLink(at: direct, withDestinationURL: command)
        try files.createSymbolicLink(at: chain, withDestinationURL: direct)
        try files.createSymbolicLink(atPath: relative.path, withDestinationPath: "installation/trail")

        for link in [direct, chain, relative] {
            let daemon = TrailDaemonExecutable.resolve(configured: nil, clientExecutable: link)
            #expect(daemon?.path == installation.appendingPathComponent("traild").path)
        }
    }

    #if os(macOS)
    @Test("A Mach-O binary is known by its UUID")
    func machOHasUUID() throws {
        // A universal system binary and this test process's own thin one.
        let universal = try #require(TrailBuildIdentity.of(executableAt: URL(fileURLWithPath: "/usr/bin/true")))
        #expect(universal.hasPrefix("uuid:"))
        #expect(universal.count == "uuid:".count + 32)
        let current = try #require(TrailBuildIdentity.current)
        #expect(current.hasPrefix("uuid:"))
        #expect(current != universal)
    }
    #endif

    @Test("The identity covers the library: changing only it changes the identity")
    func identityCoversLibrary() throws {
        let root = try Self.makeInstallation(layout: .bin, libraryBytes: "lib-one")
        defer { try? FileManager.default.removeItem(at: root.url) }
        let first = try #require(TrailBuildIdentity.of(executableAt: root.executable))
        #expect(first == TrailBuildIdentity.of(executableAt: root.executable))
        #expect(first.contains("|"))

        try Data("lib-two-longer".utf8).write(to: root.library)
        let second = try #require(TrailBuildIdentity.of(executableAt: root.executable))
        #expect(second != first)
        #expect(second.hasPrefix(first.components(separatedBy: "|")[0] + "|"))
    }

    @Test("An executable with no library is known by its own identity")
    func identityWithoutLibrary() throws {
        let root = try Self.makeInstallation(layout: .none, libraryBytes: "")
        defer { try? FileManager.default.removeItem(at: root.url) }
        let alone = try #require(TrailBuildIdentity.fileIdentity(at: root.executable))
        #expect(TrailBuildIdentity.of(executableAt: root.executable) == alone)
        #expect(!alone.contains("|"))
    }

    @Test("The app layout finds the framework and its resources in Contents")
    func appLayout() throws {
        let root = try Self.makeInstallation(layout: .app, libraryBytes: "lib")
        defer { try? FileManager.default.removeItem(at: root.url) }
        #expect(TrailKitLibrary.beside(executable: root.executable)?.path == root.library.standardizedFileURL.path)
        let resources = TrailInstallationLayout.resourcesDirectory(for: root.executable)
        #expect(resources?.lastPathComponent == "Resources")
        #expect(resources?.deletingLastPathComponent().lastPathComponent == "Contents")
    }

    @Test("The CLI-only layout keeps resources in bin and the library in lib")
    func binLayout() throws {
        let root = try Self.makeInstallation(layout: .bin, libraryBytes: "lib")
        defer { try? FileManager.default.removeItem(at: root.url) }
        #expect(TrailKitLibrary.beside(executable: root.executable)?.path == root.library.standardizedFileURL.path)
        #expect(TrailInstallationLayout.resourcesDirectory(for: root.executable)?.path
            == root.executable.deletingLastPathComponent().resolvingSymlinksInPath().path)
    }

    @Test("The SwiftPM build layout finds the library beside the executable, as dyld does")
    func swiftPMBuildLayout() throws {
        let root = try Self.makeInstallation(layout: .build, libraryBytes: "lib")
        defer { try? FileManager.default.removeItem(at: root.url) }
        #expect(TrailKitLibrary.beside(executable: root.executable)?.path == root.library.standardizedFileURL.path)
        #expect(TrailBuildIdentity.of(executableAt: root.executable)?.contains("|") == true)
    }

    enum FakeLayout { case app, bin, build, none }

    /// A temp installation with a small fake executable and library (not Mach-O, so each is known
    /// by size and time); the library's content decides its identity.
    static func makeInstallation(layout: FakeLayout, libraryBytes: String) throws -> (url: URL, executable: URL, library: URL) {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("trail-layout-\(UUID().uuidString)", isDirectory: true)
        let folder: URL
        let library: URL
        switch layout {
        case .app:
            folder = root.appendingPathComponent("Trail.app/Contents/MacOS", isDirectory: true)
            library = root.appendingPathComponent("Trail.app/Contents/Frameworks/TrailKit.framework/Versions/A/TrailKit")
        case .build:
            folder = root.appendingPathComponent("debug", isDirectory: true)
            library = root.appendingPathComponent("debug/libTrailKit.dylib")
        case .bin, .none:
            folder = root.appendingPathComponent("bin", isDirectory: true)
            library = root.appendingPathComponent("lib/libTrailKit.dylib")
        }
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let executable = folder.appendingPathComponent("traild")
        try Data("executable".utf8).write(to: executable)
        if layout != .none {
            try files.createDirectory(at: library.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(libraryBytes.utf8).write(to: library)
        }
        return (root, executable, library)
    }

    @Test("A file that is not Mach-O is known by its size and time; a missing one by nothing")
    func nonMachOFallsBack() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-identity-\(UUID().uuidString).txt")
        try Data("not a binary".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        #expect(TrailBuildIdentity.of(executableAt: file)?.hasPrefix("file:12-") == true)
        #expect(TrailBuildIdentity.of(executableAt: file.appendingPathExtension("gone")) == nil)
    }

    @Test("Every Trail meets in one owners folder, whatever its own data folder")
    func ownersFolderIsShared() {
        let plain = TrailDeviceOwnersDirectory.resolve(environment: [:], homeDirectory: home)
        let isolated = TrailDeviceOwnersDirectory.resolve(
            environment: ["TRAIL_HOME": "/Users/someone/.trail-x"],
            homeDirectory: home
        )
        #expect(plain == isolated)
        #if os(macOS)
        #expect(plain.path == "/Users/someone/Library/Application Support/Trail-devices")
        #endif
        let overridden = TrailDeviceOwnersDirectory.resolve(
            environment: ["TRAIL_DEVICE_OWNERS_DIR": "/elsewhere/owners"],
            homeDirectory: home
        )
        #expect(overridden.path == "/elsewhere/owners")
    }

    @Test("The shared iPhone list is one file per Mac, and an isolated TRAIL_HOME has none")
    func sharedIOSDeviceListFile() {
        let plain = TrailSharedIOSDeviceListFile.resolve(environment: [:], homeDirectory: home)
        #if os(macOS)
        #expect(plain?.path == "/Users/someone/Library/Application Support/Trail-shared/ios-devices.json")
        #endif
        #expect(plain?.lastPathComponent == "ios-devices.json")
        let isolated = TrailSharedIOSDeviceListFile.resolve(
            environment: ["TRAIL_HOME": "/Users/someone/.trail-x"],
            homeDirectory: home
        )
        #expect(isolated == nil)
    }

    @Test("The adb server record is one file per Mac, next to the owners folder, with an override")
    func adbServerRecordFile() {
        let plain = TrailADBServerRecordFile.resolve(environment: [:], homeDirectory: home)
        let isolated = TrailADBServerRecordFile.resolve(
            environment: ["TRAIL_HOME": "/Users/someone/.trail-x"],
            homeDirectory: home
        )
        #expect(plain == isolated)
        #if os(macOS)
        #expect(plain.path == "/Users/someone/Library/Application Support/Trail-adb-server.json")
        #endif
        let overridden = TrailADBServerRecordFile.resolve(
            environment: ["TRAIL_ADB_SERVER_RECORD": "/elsewhere/adb.json"],
            homeDirectory: home
        )
        #expect(overridden.path == "/elsewhere/adb.json")
    }
}
