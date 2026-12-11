import Foundation
import Testing
import TrailAndroidShared

@testable import TrailAndroidEmulator

#if os(macOS)
    private let hostClearsQuarantine = true
#else
    private let hostClearsQuarantine = false
#endif

/// Fakes the host processes the setup uses; the host's extractor (`bsdtar`, or Info-ZIP `unzip` / `tar`
/// on a Linux without bsdtar, as `AndroidArchiveExtraction` picks) is delegated to
/// `onExtract(archive, directory)`, and `bsdtarResult` stands for that extractor's result.
final class SetupFakeExecutor: AndroidCommandExecuting, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [AndroidCommand] = []
    var onExtract: @Sendable (_ archive: String, _ directory: String) throws -> Void = { _, _ in }
    var bsdtarResult: AndroidCommandResult?

    var commands: [AndroidCommand] { lock.withLock { recorded } }

    func run(_ command: AndroidCommand, timeoutNanoseconds: UInt64) async throws -> AndroidCommandResult {
        lock.withLock { recorded.append(command) }
        let ok = AndroidCommandResult(termination: .exited(0), standardOutput: "", standardError: "")
        let args = command.arguments
        let paths: (archive: String, directory: String)
        switch command.executable {
        case "/usr/bin/bsdtar", "/usr/bin/tar": paths = (args[1], args[3])  // -xf/-xzf <archive> -C <dir>
        case "/usr/bin/unzip": paths = (args[2], args[4])  // -q -o <archive> -d <dir>
        default: return ok
        }
        if let bsdtarResult { return bsdtarResult }
        try onExtract(paths.archive, paths.directory)
        return ok
    }
}

func makeSetupTempDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("trail-setup-test-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Suite("Android platform setup installer")
struct AndroidPlatformSetupInstallerTests {
    private func makeZip(in root: URL) -> URL {
        let zip = root.appendingPathComponent("pkg.zip")
        FileManager.default.createFile(atPath: zip.path, contents: Data([1]))
        return zip
    }

    private func populate(_ directory: String, top: String, marker: String, sourceProperties: Bool = true) throws {
        let folder = URL(fileURLWithPath: directory).appendingPathComponent(top, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if sourceProperties {
            try "Pkg.Revision=37.0.1\n".write(
                to: folder.appendingPathComponent("source.properties"), atomically: true, encoding: .utf8)
        }
        try marker.write(to: folder.appendingPathComponent("marker"), atomically: true, encoding: .utf8)
    }

    @Test func installsSystemImageIntoNestedPath() async throws {
        let sdk = makeSetupTempDirectory()
        defer { try? FileManager.default.removeItem(at: sdk) }
        let zip = makeZip(in: sdk)
        let executor = SetupFakeExecutor()
        executor.onExtract = { _, directory in try populate(directory, top: "arm64-v8a", marker: "new") }

        let installed = try await AndroidPackageInstaller(executor: executor).install(
            zip: zip, package: "system-images;android-36;google_apis;arm64-v8a", sdkRoot: sdk)

        let expected = sdk.appendingPathComponent("system-images/android-36/google_apis/arm64-v8a")
        #expect(installed.standardizedFileURL == expected.standardizedFileURL)
        #expect(FileManager.default.fileExists(atPath: expected.appendingPathComponent("source.properties").path))
        #expect(!FileManager.default.fileExists(atPath: zip.path))
        #expect(!FileManager.default.fileExists(atPath: sdk.appendingPathComponent(".temp/x-system-images_android-36_google_apis_arm64-v8a").path))
    }

    @Test func replacesExistingDestinationAndRemovesOld() async throws {
        let sdk = makeSetupTempDirectory()
        defer { try? FileManager.default.removeItem(at: sdk) }
        let old = sdk.appendingPathComponent("platform-tools", isDirectory: true)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try "old".write(to: old.appendingPathComponent("marker"), atomically: true, encoding: .utf8)
        try "stale".write(to: old.appendingPathComponent("stale-only"), atomically: true, encoding: .utf8)
        let executor = SetupFakeExecutor()
        executor.onExtract = { _, directory in try populate(directory, top: "platform-tools", marker: "new") }

        try await AndroidPackageInstaller(executor: executor).install(
            zip: makeZip(in: sdk), package: "platform-tools", sdkRoot: sdk)

        #expect(try String(contentsOf: old.appendingPathComponent("marker"), encoding: .utf8) == "new")
        #expect(!FileManager.default.fileExists(atPath: old.appendingPathComponent("stale-only").path))
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: sdk.appendingPathComponent(".temp").path)) ?? []
        #expect(leftovers.isEmpty)
    }

    @Test func missingSourcePropertiesIsIntegrityAndLeavesSDKUntouched() async throws {
        let sdk = makeSetupTempDirectory()
        defer { try? FileManager.default.removeItem(at: sdk) }
        let old = sdk.appendingPathComponent("emulator", isDirectory: true)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try "old".write(to: old.appendingPathComponent("marker"), atomically: true, encoding: .utf8)
        let executor = SetupFakeExecutor()
        executor.onExtract = { _, directory in
            try populate(directory, top: "emulator", marker: "new", sourceProperties: false)
        }

        await #expect {
            try await AndroidPackageInstaller(executor: executor).install(
                zip: makeZip(in: sdk), package: "emulator", sdkRoot: sdk)
        } throws: { error in
            (error as? AndroidPackageInstallError)?.failureClassName == "integrity"
        }
        #expect(try String(contentsOf: old.appendingPathComponent("marker"), encoding: .utf8) == "old")
    }

    @Test func bsdtarFailureIsToolAndLeavesSDKUntouched() async throws {
        let sdk = makeSetupTempDirectory()
        defer { try? FileManager.default.removeItem(at: sdk) }
        let old = sdk.appendingPathComponent("platform-tools", isDirectory: true)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try "old".write(to: old.appendingPathComponent("marker"), atomically: true, encoding: .utf8)
        let executor = SetupFakeExecutor()
        executor.bsdtarResult = AndroidCommandResult(
            termination: .exited(1), standardOutput: "", standardError: "bsdtar: Error")
        let zip = makeZip(in: sdk)

        await #expect {
            try await AndroidPackageInstaller(executor: executor).install(
                zip: zip, package: "platform-tools", sdkRoot: sdk)
        } throws: { error in
            (error as? AndroidPackageInstallError)?.failureClassName == "tool"
        }
        #expect(try String(contentsOf: old.appendingPathComponent("marker"), encoding: .utf8) == "old")
        #expect(!FileManager.default.fileExists(atPath: zip.path))
    }

    @Test func bsdtarOutOfSpaceIsDisk() async throws {
        let sdk = makeSetupTempDirectory()
        defer { try? FileManager.default.removeItem(at: sdk) }
        let executor = SetupFakeExecutor()
        executor.bsdtarResult = AndroidCommandResult(
            termination: .exited(1), standardOutput: "", standardError: "Write failed: No space left on device")
        await #expect {
            try await AndroidPackageInstaller(executor: executor).install(
                zip: makeZip(in: sdk), package: "platform-tools", sdkRoot: sdk)
        } throws: { error in
            (error as? AndroidPackageInstallError)?.failureClassName == "disk"
        }
    }

    @Test func removesAppleDoubleFiles() async throws {
        let sdk = makeSetupTempDirectory()
        defer { try? FileManager.default.removeItem(at: sdk) }
        let executor = SetupFakeExecutor()
        executor.onExtract = { _, directory in
            try populate(directory, top: "emulator", marker: "new")
            let top = URL(fileURLWithPath: directory).appendingPathComponent("emulator")
            try Data([0]).write(to: top.appendingPathComponent("._marker"))
            try FileManager.default.createDirectory(
                at: top.appendingPathComponent("lib"), withIntermediateDirectories: true)
            try Data([0]).write(to: top.appendingPathComponent("lib/._x"))
        }

        try await AndroidPackageInstaller(executor: executor).install(
            zip: makeZip(in: sdk), package: "emulator", sdkRoot: sdk)

        let emulator = sdk.appendingPathComponent("emulator")
        #expect(FileManager.default.fileExists(atPath: emulator.appendingPathComponent("marker").path))
        #expect(!FileManager.default.fileExists(atPath: emulator.appendingPathComponent("._marker").path))
        #expect(!FileManager.default.fileExists(atPath: emulator.appendingPathComponent("lib/._x").path))
        // The Mac also clears the quarantine and checks the signature; other hosts have neither.
        if hostClearsQuarantine {
            let executables = executor.commands.map(\.executable)
            #expect(executables.contains("/usr/bin/xattr"))
            #expect(executables.contains("/usr/bin/codesign"))
        }
    }

    @Test func parsesSourceProperties() {
        let properties = AndroidSourceProperties(
            parsing: "# c\nPkg.Revision=7\nPkg.Dependencies=emulator#35.4.9\n\n")
        #expect(properties.revision == "7")
        #expect(properties.dependencies == [.init(path: "emulator", revision: "35.4.9")])
    }

    @Test func rejectsTraversalInPackagePath() {
        #expect(throws: AndroidPackageInstallError.self) {
            try AndroidPackageInstaller.destination(
                forPackage: "system-images;..;x", sdkRoot: URL(fileURLWithPath: "/tmp/sdk"))
        }
    }
}
