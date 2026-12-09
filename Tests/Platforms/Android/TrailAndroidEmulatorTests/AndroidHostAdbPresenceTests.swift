import Foundation
import Testing
import TrailAndroidShared

@testable import TrailAndroidEmulator

@Suite("Android host adb presence")
struct AndroidHostAdbPresenceTests {
    private struct FakeExecutor: AndroidCommandExecuting {
        let exit: Int32?
        func run(_ command: AndroidCommand, timeoutNanoseconds: UInt64) async throws -> AndroidCommandResult {
            guard let exit else {
                throw AndroidCommandExecutionError.timedOut(
                    AndroidCommandExecutionDiagnostic(code: "t", executable: command.executable, message: "t"))
            }
            return AndroidCommandResult(termination: .exited(exit), standardOutput: "", standardError: "")
        }
    }

    private func layout(revision: String?) throws -> (root: URL, env: AndroidHostEnvironment) {
        let root = makeSetupTempDirectory()
        let folder = root.appendingPathComponent(revision == nil ? "bin" : "platform-tools", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let adb = folder.appendingPathComponent("adb")
        try "#!/bin/sh\n".write(to: adb, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: adb.path)
        if let revision {
            try "Pkg.Revision=\(revision)\n"
                .write(to: folder.appendingPathComponent("source.properties"), atomically: true, encoding: .utf8)
        }
        let env = AndroidHostEnvironment(
            variables: ["PATH": folder.path, "HOME": root.appendingPathComponent("home").path], platform: .posix,
            packageManagerDirectories: [])
        return (root, env)
    }

    @Test("A real platform-tools folder is present without running adb")
    func revisioned() async throws {
        let (root, env) = try layout(revision: "37.0.1")
        defer { try? FileManager.default.removeItem(at: root) }
        let presence = await AndroidPlatformSetupProvider.hostAdbPresence(
            environment: env, executor: FakeExecutor(exit: 1), health: AndroidLooseAdbHealth())
        guard case let .revisioned(path, revision) = presence else {
            Issue.record("expected revisioned, got \(presence)")
            return
        }
        #expect(revision == "37.0.1")
        #expect(path.hasSuffix("/adb"))
    }

    @Test("A loose adb counts only when `adb version` runs")
    func loose() async throws {
        let (root, env) = try layout(revision: nil)
        defer { try? FileManager.default.removeItem(at: root) }
        let works = await AndroidPlatformSetupProvider.hostAdbPresence(
            environment: env, executor: FakeExecutor(exit: 0), health: AndroidLooseAdbHealth())
        if case .loose = works {} else { Issue.record("expected loose, got \(works)") }
        #expect(await AndroidPlatformSetupProvider.hostAdbPresence(
            environment: env, executor: FakeExecutor(exit: 1), health: AndroidLooseAdbHealth()) == .none)
        #expect(await AndroidPlatformSetupProvider.hostAdbPresence(
            environment: env, executor: FakeExecutor(exit: nil), health: AndroidLooseAdbHealth()) == .none)
    }

    @Test("adb version runs once per binary and again after the file changes")
    func healthRemembered() async throws {
        let (root, env) = try layout(revision: nil)
        defer { try? FileManager.default.removeItem(at: root) }
        let counter = CountingExecutor()
        let health = AndroidLooseAdbHealth()
        for _ in 0..<3 {
            _ = await AndroidPlatformSetupProvider.hostAdbPresence(environment: env, executor: counter, health: health)
        }
        #expect(await counter.count == 1)

        let adb = root.appendingPathComponent("bin/adb")
        try "#!/bin/sh\necho changed\n".write(to: adb, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: adb.path)
        _ = await AndroidPlatformSetupProvider.hostAdbPresence(environment: env, executor: counter, health: health)
        #expect(await counter.count == 2)
    }

    private actor CountingExecutor: AndroidCommandExecuting {
        var count = 0
        func run(_ command: AndroidCommand, timeoutNanoseconds: UInt64) async throws -> AndroidCommandResult {
            count += 1
            return AndroidCommandResult(termination: .exited(0), standardOutput: "", standardError: "")
        }
    }

    @Test("Watch folders: PATH, package managers and the real folder of the adb in use")
    func watchFolders() throws {
        let root = makeSetupTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let real = root.appendingPathComponent("Caskroom/platform-tools", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try "#!/bin/sh\n".write(to: real.appendingPathComponent("adb"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: real.appendingPathComponent("adb").path)
        try "Pkg.Revision=37.0.1\n".write(to: real.appendingPathComponent("source.properties"), atomically: true, encoding: .utf8)
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("adb"), withDestinationURL: real.appendingPathComponent("adb"))
        let env = AndroidHostEnvironment(
            variables: ["PATH": "\(bin.path):relative:\(bin.path)", "HOME": root.path], platform: .posix,
            packageManagerDirectories: ["/opt/homebrew/bin"])

        let folders = AndroidPlatformSetupProvider.hostAdbWatchFolders(environment: env).map(\.path)

        #expect(folders == [bin.path, "/opt/homebrew/bin", real.resolvingSymlinksInPath().path])
    }
}
