import Foundation
import Synchronization
import Testing
import TrailIOSSimulator
@testable import TrailIOSSimulatorTools

@Suite("Trail Microphone driver")
struct TrailMicrophoneDriverTests {
    @Test("The manifest matches what the administrator step computes with shasum and sort")
    func manifestMatchesShell() throws {
        let bundle = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-microphone-\(UUID().uuidString)/TrailMicrophone.driver", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: bundle.deletingLastPathComponent()) }
        for (path, contents) in [
            "Contents/Info.plist": "plist",
            "Contents/MacOS/TrailMicrophone": "binary",
            "Contents/Resources/TrailSourceVersion": "abc",
            "Contents/_CodeSignature/CodeResources": "signature",
        ] {
            let file = bundle.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: file)
        }

        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "cd \"$1\" && /usr/bin/find . -type f -exec /usr/bin/shasum -a 256 {} + | LC_ALL=C /usr/bin/sort -k2", "sh", bundle.path]
        let output = Pipe()
        shell.standardOutput = output
        try shell.run()
        shell.waitUntilExit()
        let expected = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .newlines)

        #expect(try TrailMicrophoneDriver.manifest(of: bundle) == expected)
    }

    @Test("A link inside the bundle is refused")
    func refusesLinks() throws {
        let bundle = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-microphone-\(UUID().uuidString)/TrailMicrophone.driver", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: bundle.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: bundle.appendingPathComponent("link"), withDestinationURL: URL(fileURLWithPath: "/etc/hosts")
        )
        #expect(throws: (any Error).self) { try TrailMicrophoneDriver.manifest(of: bundle) }
    }

    @Test("Shell and AppleScript quoting keep paths and text literal")
    func quoting() {
        #expect(TrailMicrophoneDriver.quoted("/a b/it's") == "'/a b/it'\\''s'")
        #expect(TrailMicrophoneDriver.appleScriptString(#"say "hi" \ ok"#) == #""say \"hi\" \\ ok""#)
    }

    @Test("A shipped driver installs as signed, without compiling")
    func installsShippedDriver() async throws {
        let rig = try DriverRig()
        let checked = Mutex<[String]>([])
        let driver = rig.driver(verifySignature: { bundle in checked.withLock { $0.append(bundle.lastPathComponent) } })

        #expect(await driver.status() == .missing)
        let status = try await driver.install()

        #expect(checked.withLock { $0 } == ["TrailMicrophone.driver"])
        #expect(!rig.executor.commands.contains { $0.arguments.contains("clang") })
        let script = try #require(rig.executor.commands.first { $0.executable == "/usr/bin/osascript" })
        #expect(script.arguments.joined().contains("ditto --noqtn"))
        #expect(script.arguments.joined().contains("chmod -R u=rwX,go=rX"))
        #expect(script.arguments.joined().contains("chmod 755"))
        // `launchctl kickstart` is refused under System Integrity Protection.
        #expect(script.arguments.joined().contains("/usr/bin/killall coreaudiod"))
        #expect(!script.arguments.joined().contains("kickstart"))
        // The fake administrator step does not copy, so put the shipped driver where it would land.
        try FileManager.default.copyItem(at: rig.shipped, to: rig.installed)
        #expect(status == .missing)
        #expect(await driver.status() == .installed)
    }

    @Test("A shipped driver with a bad signature is never installed")
    func refusesBadSignature() async throws {
        let rig = try DriverRig()
        let driver = rig.driver(verifySignature: { _ in throw CocoaError(.fileReadCorruptFile) })

        await #expect(throws: (any Error).self) { try await driver.install() }
        #expect(!rig.executor.commands.contains { $0.executable == "/usr/bin/osascript" })
    }

    @Test("An installed driver of another version is outdated")
    func outdatedAgainstShipped() async throws {
        let rig = try DriverRig()
        try FileManager.default.copyItem(at: rig.shipped, to: rig.installed)
        try Data("older".utf8).write(to: rig.installed.appendingPathComponent("Contents/Resources/TrailSourceVersion"))
        #expect(await rig.driver(verifySignature: { _ in }).status() == .outdated)
    }

    @Test("An unsigned bundle fails the signature check")
    func unsignedFailsCheck() throws {
        let rig = try DriverRig()
        #expect(throws: (any Error).self) { try TrailMicrophoneDriver.verifySignature(of: rig.shipped) }
    }
}

private struct DriverRig {
    let root: URL
    let shipped: URL
    let installed: URL
    let executor = RecordingExecutor()

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("trail-microphone-\(UUID().uuidString)")
        shipped = root.appendingPathComponent("app/TrailMicrophone.driver", isDirectory: true)
        installed = root.appendingPathComponent("HAL/TrailMicrophone.driver", isDirectory: true)
        for (path, contents) in [
            "Contents/Info.plist": "<plist/>",
            "Contents/MacOS/TrailMicrophone": "binary",
            "Contents/Resources/TrailSourceVersion": "shipped-version",
        ] {
            let file = shipped.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: file)
        }
        try FileManager.default.createDirectory(at: installed.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    func driver(verifySignature: @escaping @Sendable (URL) throws -> Void) -> TrailMicrophoneDriver {
        let installed = installed
        return TrailMicrophoneDriver(
            sourceDirectory: root.appendingPathComponent("no-sources"),
            prebuiltBundle: shipped,
            cacheDirectory: root.appendingPathComponent("cache"),
            installDirectory: installed.deletingLastPathComponent(),
            commandExecutor: executor,
            findDevice: { FileManager.default.fileExists(atPath: installed.path) ? 7 : nil },
            verifySignature: verifySignature,
            sleep: { _ in }
        )
    }
}

private final class RecordingExecutor: SimulatorCommandExecuting, Sendable {
    private let state = Mutex<[SimulatorCommand]>([])
    var commands: [SimulatorCommand] { state.withLock { $0 } }

    func run(_ command: SimulatorCommand, timeoutNanoseconds _: UInt64) async throws -> SimulatorCommandResult {
        state.withLock { $0.append(command) }
        return SimulatorCommandResult(termination: .exited(0), standardOutput: "", standardError: "")
    }

    func start(_: SimulatorCommand) -> any SimulatorRunningCommand { Finished() }

    private struct Finished: SimulatorRunningCommand {
        func wait() async throws -> SimulatorCommandResult {
            SimulatorCommandResult(termination: .exited(0), standardOutput: "", standardError: "")
        }

        func terminate() async -> SimulatorCommandResult? { nil }
    }
}
