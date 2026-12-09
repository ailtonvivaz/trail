import Foundation
import Testing

@testable import TrailAndroidShared

@Suite("Android device user")
struct AndroidDeviceUserTests {
    @Test("am get-current-user output is the user id; anything else is not")
    func parsing() {
        #expect(AndroidDeviceUser.parse("0\n") == .owner)
        #expect(AndroidDeviceUser.parse(" 150 \r\n")?.id == 150)
        for bad in ["", "\n", "Error: no such command", "-1", "10 11", "१२"] {
            #expect(AndroidDeviceUser.parse(bad) == nil, "\(bad)")
        }
    }

    @Test("The flag comes from one place in both shapes")
    func flagShapes() {
        let user = AndroidDeviceUser(id: 150)
        #expect(user.arguments == ["--user", "150"])
        #expect(AndroidShellCommand(["pm", "path"] + user.words + ["pkg"]).script == "pm path --user 150 pkg")
    }

    @Test("The current user comes from the device")
    func resolvesCurrentUser() async {
        let executor = UserExecutor(.success("150\n"))
        let user = await AndroidDeviceUser.resolve(adbPath: "adb", serial: "R5CT", executor: executor)
        #expect(user.id == 150)
        #expect(await executor.arguments == [["-s", "R5CT", "shell", "am", "get-current-user"]])
    }

    @Test("A failed, malformed or throwing query falls back to user 0")
    func fallsBackToOwner() async {
        for outcome in [
            UserExecutor.Outcome.failure,
            .success("Error: unknown command\n"),
            .throwing,
        ] {
            let user = await AndroidDeviceUser.resolve(
                adbPath: "adb", serial: "R5CT", executor: UserExecutor(outcome)
            )
            #expect(user == .owner)
        }
    }

    @Test("The resolver asks once per serial and retries after a failed query")
    func resolverCachesSuccessOnly() async {
        let executor = UserExecutor(.success("10\n"))
        let resolver = AndroidDeviceUserResolver()
        _ = await resolver.current(adbPath: "adb", serial: "R5CT", executor: executor)
        let second = await resolver.current(adbPath: "adb", serial: "R5CT", executor: executor)
        #expect(second.id == 10)
        #expect(await executor.arguments.count == 1)

        let failing = UserExecutor(.failure)
        let other = AndroidDeviceUserResolver()
        _ = await other.current(adbPath: "adb", serial: "R5CT", executor: failing)
        _ = await other.current(adbPath: "adb", serial: "R5CT", executor: failing)
        #expect(await failing.arguments.count == 2)
    }
}

private actor UserExecutor: AndroidCommandExecuting {
    enum Outcome {
        case success(String)
        case failure
        case throwing
    }

    struct Failure: Error {}

    private let outcome: Outcome
    private(set) var arguments: [[String]] = []

    init(_ outcome: Outcome) {
        self.outcome = outcome
    }

    func run(_ command: AndroidCommand, timeoutNanoseconds: UInt64) async throws -> AndroidCommandResult {
        arguments.append(command.arguments)
        switch outcome {
        case let .success(output):
            return AndroidCommandResult(termination: .exited(0), standardOutput: output, standardError: "")
        case .failure:
            return AndroidCommandResult(termination: .exited(1), standardOutput: "", standardError: "boom")
        case .throwing:
            throw Failure()
        }
    }
}
