import Foundation
import Synchronization
import Testing
import TrailIOSSimulator
import TrailRuntime
import TrailTools
@testable import TrailIOSSimulatorTools

@Suite("iOS Simulator notification settings")
struct IOSSimulatorNotificationSettingsControllerTests {
    @Test("The helper's answer maps to a permission status; nothing recorded is not determined")
    func mapsHelperAnswers() throws {
        let cases: [(String, PermissionStatus)] = [
            (#"{"present":false}"#, .notDetermined),
            (#"{"present":true,"authorizationStatus":0}"#, .notDetermined),
            (#"{"present":true,"authorizationStatus":1}"#, .denied),
            (#"{"present":true,"authorizationStatus":2}"#, .granted),
            (#"{"present":true,"authorizationStatus":3}"#, .granted),
            (#"{"present":true,"authorizationStatus":4}"#, .granted),
            (#"{"present":true,"authorizationStatus":9}"#, .unknown),
        ]
        for (output, expected) in cases {
            let status = try IOSSimulatorNotificationSettingsController.status(from: .init(
                exitCode: 0,
                standardOutput: output,
                standardError: ""
            ))
            #expect(status == expected, "\(output)")
        }
    }

    @Test("BulletinBoard not answering is retryable; a missing API is not")
    func reportsHelperFailures() {
        for (exitCode, retryable) in [(Int32(4), true), (Int32(3), false)] {
            do {
                _ = try IOSSimulatorNotificationSettingsController.status(from: .init(
                    exitCode: exitCode,
                    standardOutput: "",
                    standardError: "no answer"
                ))
                Issue.record("Expected a failure for exit \(exitCode)")
            } catch let error as TrailError {
                #expect(error.code == .hostTransportUnavailable)
                #expect(error.retryable == retryable)
                #expect(error.details.contains(.init(key: "settingHelper", value: "no answer")))
            } catch {
                Issue.record("Unexpected error \(error)")
            }
        }
        #expect(throws: TrailError.self) {
            try IOSSimulatorNotificationSettingsController.status(from: .init(
                exitCode: 0,
                standardOutput: "not json",
                standardError: ""
            ))
        }
    }

    @Test("The helper is linked with the BulletinBoard settings entitlement and run in the guest")
    func buildsWithEntitlementAndSpawns() async throws {
        let dataDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-notification-helper-\(UUID().uuidString)", isDirectory: true)
        defer {
            if FileManager.default.fileExists(atPath: dataDirectory.path) { do {
                try FileManager.default.removeItem(at: dataDirectory)
            } catch {
                Issue.record("Could not remove \(dataDirectory.path): \(error)")
            } }
        }
        let executor = HelperBuildExecutor(answers: [
            (0, #"{"present":true,"authorizationStatus":1}"#),
        ])
        let controller = IOSSimulatorNotificationSettingsController(
            configuration: IOSSimulatorConfiguration(
                dataDirectory: dataDirectory,
                xcrunPath: "/usr/bin/xcrun-helper-test"
            ),
            commandExecutor: executor
        )

        let status = try await controller.setNotificationStatus(
            .denied,
            bundleID: "com.example.App",
            displayName: "Example",
            deviceUDID: "SIM-UDID"
        )
        // A second call reuses the built helper.
        _ = try await controller.notificationStatus(bundleID: "com.example.App", deviceUDID: "SIM-UDID")

        #expect(status == .denied)
        let clang = executor.commands.filter { $0.executable == "/clang" }
        #expect(clang.count == 1)
        let arguments = try #require(clang.first?.arguments)
        #expect(arguments.contains("-sectcreate"))
        #expect(arguments.contains("__entitlements"))
        #expect(executor.entitlements.contains("<key>com.apple.bulletinboard.settings</key><true/>"))
        let spawns = executor.commands.filter { $0.arguments.starts(with: ["simctl", "spawn"]) }
        #expect(spawns.map { Array($0.arguments.dropFirst(3).dropFirst()) } == [
            ["set", "com.example.App", "1", "Example"],
            ["status", "com.example.App"],
        ])
        #expect(spawns.allSatisfy { $0.arguments[2] == "SIM-UDID" })
    }

    @Test("Taking a decision back removes the saved section and restarts SpringBoard until it answers")
    func notDeterminedRestartsSpringBoard() async throws {
        let dataDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-notification-reset-\(UUID().uuidString)", isDirectory: true)
        defer {
            if FileManager.default.fileExists(atPath: dataDirectory.path) { do {
                try FileManager.default.removeItem(at: dataDirectory)
            } catch {
                Issue.record("Could not remove \(dataDirectory.path): \(error)")
            } }
        }
        let executor = HelperBuildExecutor(answers: [
            (0, #"{"present":true,"authorizationStatus":2}"#),
            (4, ""),
            (0, #"{"present":false}"#),
        ])
        let controller = IOSSimulatorNotificationSettingsController(
            configuration: IOSSimulatorConfiguration(
                dataDirectory: dataDirectory,
                xcrunPath: "/usr/bin/xcrun-helper-test"
            ),
            commandExecutor: executor,
            simulatorDataDirectory: { URL(fileURLWithPath: "/sim/\($0)/data") },
            springBoardPollInterval: .milliseconds(1)
        )

        let status = try await controller.setNotificationStatus(
            .notDetermined,
            bundleID: "com.example.App",
            displayName: "Example",
            deviceUDID: "SIM-UDID"
        )

        #expect(status == .notDetermined)
        let file = "/sim/SIM-UDID/data/Library/BulletinBoard/VersionedSectionInfo.plist"
        let steps = executor.commands.compactMap { command -> String? in
            switch command.executable {
            case "/usr/bin/chflags": "chflags \(command.arguments.joined(separator: " "))"
            case "/usr/libexec/PlistBuddy": "plistbuddy \(command.arguments.joined(separator: " "))"
            case "/usr/bin/xcrun-helper-test" where command.arguments.starts(with: ["simctl", "spawn"]):
                command.arguments.dropFirst(3).first == "launchctl"
                    ? "respring" : "helper \(command.arguments[4])"
            default: nil
            }
        }
        #expect(steps == [
            "helper status",
            "chflags nouchg \(file)",
            "plistbuddy -c Delete :sectionInfo:com.example.App \(file)",
            "respring",
            "helper status",
            "helper status",
        ])
    }

    @Test("An application that never decided is left alone: no SpringBoard restart")
    func notDeterminedIsANoOpWhenUndecided() async throws {
        let executor = HelperBuildExecutor(answers: [(0, #"{"present":false}"#)])
        let dataDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-notification-noop-\(UUID().uuidString)", isDirectory: true)
        defer {
            if FileManager.default.fileExists(atPath: dataDirectory.path) { do {
                try FileManager.default.removeItem(at: dataDirectory)
            } catch {
                Issue.record("Could not remove \(dataDirectory.path): \(error)")
            } }
        }
        let controller = IOSSimulatorNotificationSettingsController(
            configuration: IOSSimulatorConfiguration(
                dataDirectory: dataDirectory,
                xcrunPath: "/usr/bin/xcrun-helper-test"
            ),
            commandExecutor: executor
        )
        let status = try await controller.setNotificationStatus(
            .notDetermined, bundleID: "com.example.App", displayName: "Example", deviceUDID: "SIM-UDID"
        )
        #expect(status == .notDetermined)
        #expect(!executor.commands.contains { $0.arguments.contains("launchctl") })
    }
}

/// Answers the helper build (SDK, clang, codesign) and its runs; clang leaves an executable at
/// its `-o` path, as the real one would.
private final class HelperBuildExecutor: SimulatorCommandExecuting, Sendable {
    private struct State: Sendable {
        var commands: [SimulatorCommand] = []
        var entitlements = ""
        /// Helper runs answered in order; the last one repeats.
        var answers: [(Int32, String)]
    }

    private let state: Mutex<State>

    init(answers: [(Int32, String)]) {
        state = Mutex(State(answers: answers))
    }

    var commands: [SimulatorCommand] { state.withLock { $0.commands } }
    var entitlements: String { state.withLock { $0.entitlements } }

    func run(_ command: SimulatorCommand, timeoutNanoseconds _: UInt64) async throws -> SimulatorCommandResult {
        let arguments = command.arguments
        var entitlements: String?
        if command.executable == "/clang" {
            if let index = arguments.firstIndex(of: "__entitlements"), index + 2 < arguments.count {
                entitlements = try String(contentsOfFile: arguments[index + 2], encoding: .utf8)
            }
            if let index = arguments.firstIndex(of: "-o") {
                let output = arguments[index + 1]
                FileManager.default.createFile(
                    atPath: output,
                    contents: Data("#!/bin/sh\n".utf8),
                    attributes: [.posixPermissions: 0o755]
                )
            }
        }
        return state.withLock { state in
            state.commands.append(command)
            if let entitlements { state.entitlements = entitlements }
            if arguments == ["--sdk", "iphonesimulator", "--show-sdk-path"] { return ok("/sdk\n") }
            if arguments == ["--sdk", "iphonesimulator", "--find", "clang"] { return ok("/clang\n") }
            if arguments.starts(with: ["simctl", "spawn"]), arguments.count > 3, arguments[3] != "launchctl" {
                let (code, output) = state.answers.count > 1 ? state.answers.removeFirst() : state.answers[0]
                return SimulatorCommandResult(
                    termination: .exited(code),
                    standardOutput: output + "\n",
                    standardError: code == 0 ? "" : "BulletinBoard did not answer"
                )
            }
            return ok("")
        }
    }

    func start(_: SimulatorCommand) -> any SimulatorRunningCommand {
        CompletedHelperCommand()
    }
}

private struct CompletedHelperCommand: SimulatorRunningCommand {
    func wait() async throws -> SimulatorCommandResult { ok("") }
    func terminate() async -> SimulatorCommandResult? { ok("") }
}

private func ok(_ output: String) -> SimulatorCommandResult {
    SimulatorCommandResult(termination: .exited(0), standardOutput: output, standardError: "")
}
