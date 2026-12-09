import Foundation
import Synchronization
import Testing
import TrailRuntime

@testable import TrailIOSSimulator

/// The resident guest helper: one process answers many requests, a dead one is started
/// again, a silent one is ended so a late answer never pairs with the next request.
@Suite("Resident guest helper")
final class IOSSimulatorResidentGuestHelperTests: Sendable {
    /// Data directories the tests made; removed with the suite instance.
    private let folders = Mutex<[URL]>([])

    deinit {
        for folder in folders.withLock({ $0 }) {
            do {
                try FileManager.default.removeItem(at: folder)
            } catch {
                Issue.record("Could not remove the test folder: \(error)")
            }
        }
    }

    /// A tool that answers each line with `{"ok":true,"echo":<line>}`, or stays silent / dies.
    final class FakeProcess: IOSSimulatorResidentProcess, @unchecked Sendable {
        enum Behaviour { case echo, silent, dieAfterReady }
        let behaviour: Behaviour
        private let lines = ResidentLineBuffer()
        let eventLines = ResidentEventLines()
        let terminated = Mutex(false)
        let written = Mutex<[String]>([])

        init(_ behaviour: Behaviour) {
            self.behaviour = behaviour
            lines.push(#"{"ok":true,"ready":true}"#)
            if behaviour == .dieAfterReady { lines.finish() }
        }

        func write(_ line: String) async throws {
            if terminated.withLock({ $0 }) {
                throw TrailError(code: .hostTransportUnavailable, message: "gone")
            }
            written.withLock { $0.append(line) }
            if behaviour == .echo { lines.push(#"{"ok":true,"echo":"\#(line)"}"#) }
        }

        func nextLine() async throws -> String? { try await lines.next() }

        func events() -> AsyncStream<String> { eventLines.stream() }

        func terminate() async {
            terminated.withLock { $0 = true }
            lines.finish()
            eventLines.finish()
        }
    }

    final class FakeLauncher: IOSSimulatorResidentProcessLaunching, @unchecked Sendable {
        let script: Mutex<[FakeProcess.Behaviour]>
        let launched = Mutex<[FakeProcess]>([])
        let commands = Mutex<[SimulatorCommand]>([])

        init(_ script: [FakeProcess.Behaviour]) { self.script = Mutex(script) }

        func launch(_ command: SimulatorCommand) async throws -> any IOSSimulatorResidentProcess {
            commands.withLock { $0.append(command) }
            let behaviour = script.withLock { $0.isEmpty ? .echo : $0.removeFirst() }
            let process = FakeProcess(behaviour)
            launched.withLock { $0.append(process) }
            return process
        }
    }

    /// A helper whose build is already in the data directory, so no compiler runs.
    private func helper(
        launcher: FakeLauncher,
        requestTimeout: Duration = .seconds(5)
    ) throws -> IOSSimulatorResidentGuestHelper {
        let data = FileManager.default.temporaryDirectory
            .appendingPathComponent("resident-helper-\(UUID().uuidString)", isDirectory: true)
        let recipe = IOSSimulatorGuestHelperRecipe(name: "fake-tool", source: nil, version: "t1", frameworks: [])
        let built = data.appendingPathComponent("helpers/fake-tool-t1", isDirectory: true)
        try FileManager.default.createDirectory(at: built, withIntermediateDirectories: true)
        folders.withLock { $0.append(data) }
        let executable = built.appendingPathComponent("fake-tool")
        FileManager.default.createFile(atPath: executable.path, contents: Data(), attributes: [.posixPermissions: 0o755])
        let configuration = IOSSimulatorConfiguration(dataDirectory: data)
        return IOSSimulatorResidentGuestHelper(
            helper: IOSSimulatorGuestHelper(recipe: recipe, configuration: configuration, commandExecutor: SubprocessCommandExecutor()),
            launch: .init(deviceUDID: "SIM-1"),
            xcrunPath: "/usr/bin/xcrun",
            launcher: launcher,
            readyTimeout: .seconds(5),
            requestTimeout: requestTimeout
        )
    }

    @Test("One process answers every request, in order")
    func oneProcessManyRequests() async throws {
        let launcher = FakeLauncher([.echo])
        let helper = try helper(launcher: launcher)
        for index in 0 ..< 100 {
            let answer = try await helper.request("r\(index)")
            #expect(answer == #"{"ok":true,"echo":"r\#(index)"}"#)
        }
        #expect(await helper.launchCount == 1)
        let command = try #require(launcher.commands.withLock { $0.first })
        #expect(command.arguments.prefix(3) == ["simctl", "spawn", "SIM-1"])
    }

    @Test("A process that ended is started again on the next request")
    func restartsDeadProcess() async throws {
        let launcher = FakeLauncher([.dieAfterReady, .echo])
        let helper = try helper(launcher: launcher)
        await #expect(throws: TrailError.self) { _ = try await helper.request("lost") }
        #expect(try await helper.request("again") == #"{"ok":true,"echo":"again"}"#)
        #expect(await helper.launchCount == 2)
    }

    @Test("A silent process times out as an unknown outcome and is ended")
    func silentProcessEnds() async throws {
        let launcher = FakeLauncher([.silent, .echo])
        let helper = try helper(launcher: launcher, requestTimeout: .milliseconds(50))
        do {
            _ = try await helper.request("press")
            Issue.record("expected a timeout")
        } catch let error as TrailError {
            #expect(error.code == .actionOutcomeUnknown)
        }
        let first = try #require(launcher.launched.withLock { $0.first })
        #expect(first.terminated.withLock { $0 })
        #expect(try await helper.request("next") == #"{"ok":true,"echo":"next"}"#)
    }

    @Test("Closed for good: no process is started after close")
    func closed() async throws {
        let launcher = FakeLauncher([.echo])
        let helper = try helper(launcher: launcher)
        _ = try await helper.request("one")
        await helper.close()
        await #expect(throws: TrailError.self) { _ = try await helper.request("two") }
        #expect(await helper.launchCount == 1)
    }

    @Test("The ready line is a JSON object with ready true")
    func readyLine() {
        #expect(IOSSimulatorResidentGuestHelper.isReadyLine(#"{"ok":true,"ready":true}"#))
        #expect(!IOSSimulatorResidentGuestHelper.isReadyLine(#"{"ok":true}"#))
        #expect(!IOSSimulatorResidentGuestHelper.isReadyLine("ready"))
    }

    @Test("An event line is told apart from an answer")
    func eventLineDetection() {
        #expect(ResidentEventLines.isEvent(#"{"event":"speech"}"#))
        #expect(!ResidentEventLines.isEvent(#"{"ok":true,"entries":[],"next":0}"#))
        #expect(!ResidentEventLines.isEvent(#"{"ok":true,"text":"the \"event\" word"}"#))
        #expect(!ResidentEventLines.isEvent("not json"))
    }

    @Test("Events reach every listener of the process and end with it")
    func eventsEndWithTheProcess() async throws {
        let launcher = FakeLauncher([.echo])
        let resident = try helper(launcher: launcher)
        var events = try await resident.events().makeAsyncIterator()
        let process = try #require(launcher.launched.withLock { $0.first })
        process.eventLines.yield(#"{"event":"speech"}"#)
        #expect(await events.next() == #"{"event":"speech"}"#)
        await resident.restart()
        #expect(await events.next() == nil)
    }
}
