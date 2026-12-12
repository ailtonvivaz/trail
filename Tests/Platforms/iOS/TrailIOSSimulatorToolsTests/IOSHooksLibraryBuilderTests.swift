import Foundation
import Synchronization
import Testing
import TrailIOSSimulator
import TrailRuntime
@testable import TrailIOSSimulatorTools

@Suite("iOS hooks library builder")
struct IOSHooksLibraryBuilderTests {
    @Test("Builds once from the hook sources, signs, publishes, and serves the cache after")
    func buildsOnceThenServesCache() async throws {
        let root = try temporaryRoot("cache")
        defer { try? FileManager.default.removeItem(at: root) }
        let sources = try writeSources(in: root)
        let executor = FakeToolchain()
        let builder = IOSHooksLibraryBuilder(
            sourceDirectory: sources,
            cacheDirectory: root.appendingPathComponent("cache"),
            xcrunPath: "/usr/bin/xcrun",
            commandExecutor: executor
        )

        let first = try await builder.library()
        let second = try await builder.library()

        #expect(first == second)
        #expect(first.lastPathComponent == "TrailHooks.dylib")
        #expect(FileManager.default.fileExists(atPath: first.path))
        #expect(executor.compileCount == 1)
        #expect(executor.signCount == 1)
        let compile = try #require(executor.commands.first { $0.arguments.contains("clang") })
        #expect(compile.arguments.contains("-dynamiclib"))
        #expect(compile.arguments.contains("-mios-simulator-version-min=17.0"))
        #expect(compile.arguments.contains(sources.appendingPathComponent("TrailHooks.m").path))
        #expect(compile.arguments.contains(sources.appendingPathComponent("TrailMicrophoneEngine.m").path))
        // Nothing staged is left next to the published entry.
        let entries = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("cache").path)
        #expect(entries.count == 1 && !entries[0].hasPrefix("."))
    }

    @Test("A changed hook source is a new build")
    func sourceChangeRebuilds() async throws {
        let root = try temporaryRoot("rebuild")
        defer { try? FileManager.default.removeItem(at: root) }
        let sources = try writeSources(in: root)
        let executor = FakeToolchain()
        let builder = IOSHooksLibraryBuilder(
            sourceDirectory: sources,
            cacheDirectory: root.appendingPathComponent("cache"),
            commandExecutor: executor
        )
        let first = try await builder.library()
        try Data("// changed".utf8).write(to: sources.appendingPathComponent("TrailHooks.m"))
        let second = try await builder.library()
        #expect(first != second)
        #expect(executor.compileCount == 2)
    }

    @Test("A failed compile is an unavailable capability, and nothing is published")
    func failedCompile() async throws {
        let root = try temporaryRoot("fail")
        defer { try? FileManager.default.removeItem(at: root) }
        let sources = try writeSources(in: root)
        let executor = FakeToolchain(compileFails: true)
        let builder = IOSHooksLibraryBuilder(
            sourceDirectory: sources,
            cacheDirectory: root.appendingPathComponent("cache"),
            commandExecutor: executor
        )
        await #expect(throws: TrailError.self) { try await builder.library() }
        let entries = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("cache").path)
        #expect(entries.isEmpty)
    }

    @Test("Discovery needs the sources and the toolchain, without building")
    func canProvide() throws {
        let root = try temporaryRoot("provide")
        defer { try? FileManager.default.removeItem(at: root) }
        let executor = FakeToolchain()
        let missing = IOSHooksLibraryBuilder(
            sourceDirectory: root.appendingPathComponent("absent"),
            cacheDirectory: root,
            commandExecutor: executor
        )
        #expect(missing.canProvide() == false)
        let present = IOSHooksLibraryBuilder(
            sourceDirectory: try writeSources(in: root),
            cacheDirectory: root,
            commandExecutor: executor
        )
        #expect(present.canProvide())
        #expect(executor.commands.isEmpty)
    }

    @Test("Builds the real hooks from ios with this Mac's Simulator SDK", .timeLimit(.minutes(3)))
    func buildsRealHooks() async throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("ios/TrailHooks", isDirectory: true)
        let root = try temporaryRoot("real")
        defer { try? FileManager.default.removeItem(at: root) }
        let builder = IOSHooksLibraryBuilder(
            sourceDirectory: sources,
            cacheDirectory: root,
            commandExecutor: SubprocessCommandExecutor()
        )
        try #require(builder.canProvide())
        let library = try await builder.library()
        let header = try FileHandle(forReadingFrom: library).read(upToCount: 4) ?? Data()
        // Mach-O 64-bit little endian.
        #expect(header == Data([0xCF, 0xFA, 0xED, 0xFE]))
    }

    @Test("Host liveness accepts only a live pid whose executable is in that Simulator")
    func hostLiveness() {
        let me = Int(ProcessInfo.processInfo.processIdentifier)
        #expect(IOSSimulatorHostProcess.isAlive(me, nativeIdentifier: "00000000-0000-0000-0000-000000000000") == false)
        #expect(IOSSimulatorHostProcess.isAlive(0, nativeIdentifier: "x") == false)
        #expect(IOSSimulatorHostProcess.isAlive(Int(Int32.max), nativeIdentifier: "x") == false)
        // This test process's own path contains its own folder name: a stand-in for the UDID.
        let ownFolder = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
            .deletingLastPathComponent().lastPathComponent
        #expect(IOSSimulatorHostProcess.isAlive(me, nativeIdentifier: ownFolder))
    }

    private func temporaryRoot(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-hooks-builder-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func writeSources(in root: URL) throws -> URL {
        let sources = root.appendingPathComponent("TrailHooks", isDirectory: true)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        for name in IOSHooksLibraryBuilder.sourceFiles + ["TrailHooksGate.h"] {
            try Data("// \(name)".utf8).write(to: sources.appendingPathComponent(name))
        }
        return sources
    }
}

/// xcrun answers the SDK queries; clang writes its `-o` file; codesign succeeds.
private final class FakeToolchain: SimulatorCommandExecuting, Sendable {
    private let state = Mutex<[SimulatorCommand]>([])
    private let compileFails: Bool

    init(compileFails: Bool = false) { self.compileFails = compileFails }

    var commands: [SimulatorCommand] { state.withLock { $0 } }
    var compileCount: Int { commands.filter { $0.arguments.contains("clang") }.count }
    var signCount: Int { commands.filter { $0.executable.hasSuffix("codesign") }.count }

    func run(_ command: SimulatorCommand, timeoutNanoseconds _: UInt64) async throws -> SimulatorCommandResult {
        state.withLock { $0.append(command) }
        if command.arguments.contains("--show-sdk-path") { return ok("/SDKs/iPhoneSimulator.sdk\n") }
        if command.arguments.contains("--show-sdk-build-version") { return ok("24B91\n") }
        if command.arguments.contains("clang") {
            if compileFails {
                return SimulatorCommandResult(termination: .exited(1), standardOutput: "", standardError: "error")
            }
            if let index = command.arguments.firstIndex(of: "-o") {
                try Data("dylib".utf8).write(to: URL(fileURLWithPath: command.arguments[index + 1]))
            }
        }
        return ok("")
    }

    func start(_: SimulatorCommand) -> any SimulatorRunningCommand { FinishedCommand() }

    private func ok(_ output: String) -> SimulatorCommandResult {
        SimulatorCommandResult(termination: .exited(0), standardOutput: output, standardError: "")
    }
}

private struct FinishedCommand: SimulatorRunningCommand {
    func wait() async throws -> SimulatorCommandResult {
        SimulatorCommandResult(termination: .exited(0), standardOutput: "", standardError: "")
    }

    func terminate() async -> SimulatorCommandResult? { nil }
}
