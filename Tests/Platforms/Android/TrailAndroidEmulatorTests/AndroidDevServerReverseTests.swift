import Foundation
import Testing

@testable import TrailAndroidShared

/// D9: `adb reverse` of the React Native app's own dev-server port.
@Suite("Android dev-server reverse")
struct AndroidDevServerReverseTests {
    @Test("One reverse per port; a failing port never fails the others or the caller")
    func appliesBestEffort() async {
        let executor = ReverseRecordingExecutor(failingPort: 8082)
        let ledger = AndroidDevServerReverseLedger()
        await AndroidDevServerReverse.apply(
            ports: [8081, 8082, 8083],
            adbPath: "/sdk/adb",
            serial: "emulator-5554",
            executor: executor,
            ledger: ledger
        )
        let commands = await executor.commands
        #expect(commands.count == 4)
        #expect(Set(commands.map(\.arguments)) == [
            ["-s", "emulator-5554", "reverse", "--list"],
            ["-s", "emulator-5554", "reverse", "tcp:8081", "tcp:8081"],
            ["-s", "emulator-5554", "reverse", "tcp:8082", "tcp:8082"],
            ["-s", "emulator-5554", "reverse", "tcp:8083", "tcp:8083"],
        ])
        // The failed port is not Trail's to remove later.
        #expect(await ledger.ports(serial: "emulator-5554") == [8081, 8083])
        #expect(commands.allSatisfy { $0.executable == "/sdk/adb" })
    }

    @Test("No ports, no adb")
    func emptyDoesNothing() async {
        let executor = ReverseRecordingExecutor(failingPort: nil)
        await AndroidDevServerReverse.apply(
            ports: [],
            adbPath: "/sdk/adb",
            serial: "emulator-5554",
            executor: executor,
            ledger: AndroidDevServerReverseLedger()
        )
        #expect(await executor.commands.isEmpty)
    }

}

private actor ReverseRecordingExecutor: AndroidCommandExecuting {
    private(set) var commands: [AndroidCommand] = []
    private let failingPort: UInt16?

    init(failingPort: UInt16?) {
        self.failingPort = failingPort
    }

    func run(_ command: AndroidCommand, timeoutNanoseconds _: UInt64) async throws -> AndroidCommandResult {
        commands.append(command)
        if let failingPort, command.arguments.contains("tcp:\(failingPort)") {
            throw ReverseFailure()
        }
        return AndroidCommandResult(termination: .exited(0), standardOutput: "", standardError: "")
    }
}

private struct ReverseFailure: Error {}

/// A physical phone reverses only the dev-server port of the React Native app in use.
@Suite("Android application dev server")
struct AndroidApplicationDevServerTests {
    @Test("debug_http_host gives host and port; a host alone is React Native's default port")
    func readsPreferences() {
        let xml = """
        <?xml version='1.0' encoding='utf-8' standalone='yes' ?>
        <map>
            <boolean name="js_dev_mode_debug" value="true" />
            <string name="debug_http_host">localhost:8090</string>
        </map>
        """
        #expect(AndroidDevServerReverse.devServer(preferencesXML: xml)
            == .init(host: "localhost", port: 8090))
        #expect(AndroidDevServerReverse.devServer(preferencesXML: "<map><string name=\"debug_http_host\">192.168.0.10</string></map>")
            == .init(host: "192.168.0.10", port: 8081))
        #expect(AndroidDevServerReverse.devServer(preferencesXML: "<map><string name=\"debug_http_host\"> </string></map>") == nil)
        #expect(AndroidDevServerReverse.devServer(preferencesXML: "<map />") == nil)
        #expect(AndroidDevServerReverse.devServer(preferencesXML: "") == nil)
    }

    @Test("Only a loopback host needs a reverse rule")
    func loopbackNeedsReverse() {
        #expect(AndroidDevServerReverse.ApplicationDevServer(host: "localhost", port: 8081).needsReverse)
        #expect(AndroidDevServerReverse.ApplicationDevServer(host: "127.0.0.1", port: 8081).needsReverse)
        #expect(!AndroidDevServerReverse.ApplicationDevServer(host: "192.168.0.10", port: 8081).needsReverse)
    }

    @Test("An Expo dev client URL names its dev server; other URLs do not")
    func readsDevClientURL() throws {
        let url = try #require(URL(string: "exp+trail-sample-app://expo-development-client/?url=http%3A%2F%2F127.0.0.1%3A8082"))
        #expect(AndroidDevServerReverse.devServer(openedURL: url) == .init(host: "127.0.0.1", port: 8082))
        let lan = try #require(URL(string: "exp+x://expo-development-client/?url=http%3A%2F%2F192.168.0.4%3A8081"))
        #expect(AndroidDevServerReverse.devServer(openedURL: lan)?.needsReverse == false)
        #expect(AndroidDevServerReverse.devServer(openedURL: try #require(URL(string: "https://example.com/?url=http://127.0.0.1:8081"))) == nil)
    }

    @Test("Reads the app's preferences through run-as; unset and release builds name no dev server")
    func readsThroughRunAs() async {
        let debuggable = PreferencesExecutor(
            output: "<map><string name=\"debug_http_host\">localhost:8085</string></map>", exitCode: 0
        )
        let server = await AndroidDevServerReverse.applicationDevServer(
            applicationID: "com.trail.sample", adbPath: "/sdk/adb", serial: "ZF5", executor: debuggable
        )
        #expect(server == .configured(.init(host: "localhost", port: 8085)))
        #expect(await debuggable.commands.first?.arguments == [
            "-s", "ZF5", "shell", "run-as", "com.trail.sample", "--user", "0", "sh", "-c",
            "'cat shared_prefs/com.trail.sample_preferences.xml 2>/dev/null || true'",
        ])

        let unset = PreferencesExecutor(output: "", exitCode: 0)
        #expect(await AndroidDevServerReverse.applicationDevServer(
            applicationID: "com.trail.sample", adbPath: "/sdk/adb", serial: "ZF5", executor: unset
        ) == .unset)

        let release = PreferencesExecutor(output: "", exitCode: 1, error: "run-as: package not debuggable: com.x")
        #expect(await AndroidDevServerReverse.applicationDevServer(
            applicationID: "com.x", adbPath: "/sdk/adb", serial: "ZF5", executor: release
        ) == .unreadable)

        let hostile = PreferencesExecutor(output: "", exitCode: 0)
        #expect(await AndroidDevServerReverse.applicationDevServer(
            applicationID: "com.x;reboot", adbPath: "/sdk/adb", serial: "ZF5", executor: hostile
        ) == .unreadable)
        #expect(await hostile.commands.isEmpty)
    }
}

private actor PreferencesExecutor: AndroidCommandExecuting {
    private(set) var commands: [AndroidCommand] = []
    private let output: String
    private let exitCode: Int32
    private let error: String

    init(output: String, exitCode: Int32, error: String = "") {
        self.output = output
        self.exitCode = exitCode
        self.error = error
    }

    func run(_ command: AndroidCommand, timeoutNanoseconds _: UInt64) async throws -> AndroidCommandResult {
        commands.append(command)
        return AndroidCommandResult(termination: .exited(exitCode), standardOutput: output, standardError: error)
    }
}

@Suite("Android dev-server reverse only toward a live Metro")
struct AndroidDevServerReverseMetroGateTests {
    @Test("A port the app names is reversed only when the Mac answers there as Metro")
    func gatedOnMetro() async {
        let executor = PreferencesExecutor(output: "", exitCode: 0)
        let loopback = AndroidDevServerReverse.ApplicationDevServer(host: "127.0.0.1", port: 5432)
        await AndroidDevServerReverse.reverseIfMetro(
            loopback, adbPath: "/sdk/adb", serial: "ZF5", executor: executor, ledger: AndroidDevServerReverseLedger(),
            isMetro: { _ in false }
        )
        #expect(await executor.commands.isEmpty)

        await AndroidDevServerReverse.reverseIfMetro(
            .init(host: "localhost", port: 8081), adbPath: "/sdk/adb", serial: "ZF5", executor: executor,
            ledger: AndroidDevServerReverseLedger(), isMetro: { $0 == 8081 }
        )
        #expect(await executor.commands.map(\.arguments) == [
            ["-s", "ZF5", "reverse", "--list"],
            ["-s", "ZF5", "reverse", "tcp:8081", "tcp:8081"],
        ])

        // A LAN host needs no rule at all.
        let lan = PreferencesExecutor(output: "", exitCode: 0)
        await AndroidDevServerReverse.reverseIfMetro(
            .init(host: "192.168.0.4", port: 8081), adbPath: "/sdk/adb", serial: "ZF5", executor: lan,
            ledger: AndroidDevServerReverseLedger(), isMetro: { _ in true }
        )
        #expect(await lan.commands.isEmpty)
    }

    @Test("Nothing listening is not Metro")
    func nothingListening() async {
        #expect(!(await AndroidDevServerReverse.answersAsMetro(port: 1)))
    }
}

@Suite("Android dev server defaults and parsing edges")
struct AndroidDevServerEdgeTests {
    @Test("Unset is localhost:8081 on a phone and nothing on an emulator; unreadable is nothing")
    func defaults() {
        #expect(AndroidDevServerReverse.ApplicationDevServerSetting.unset.devServer(physical: true)
            == AndroidDevServerReverse.defaultApplicationDevServer)
        #expect(AndroidDevServerReverse.ApplicationDevServerSetting.unset.devServer(physical: false) == nil)
        #expect(AndroidDevServerReverse.ApplicationDevServerSetting.unreadable.devServer(physical: true) == nil)
    }

    @Test("An unbracketed IPv6 loopback is a host on the default port")
    func ipv6() {
        let server = AndroidDevServerReverse.devServer(preferencesXML: "<map><string name=\"debug_http_host\">::1</string></map>")
        #expect(server == .init(host: "::1", port: 8081))
        #expect(server?.needsReverse == true)
    }
}

@Suite("Android dev-server reverse teardown")
struct AndroidDevServerReverseTeardownTests {
    @Test("Release removes only the ports Trail created; one that was already there stays")
    func releasesOnlyOwnRules() async {
        // 8081 existed before (the user's), 8082 is new.
        let executor = ScriptedReverseExecutor(listOutput: "host-19 tcp:8081 tcp:8081\n")
        let ledger = AndroidDevServerReverseLedger()
        await AndroidDevServerReverse.apply(
            ports: [8081, 8082], adbPath: "/sdk/adb", serial: "ZF5", executor: executor, ledger: ledger
        )
        #expect(await ledger.ports(serial: "ZF5") == [8082])

        await AndroidDevServerReverse.release(adbPath: "/sdk/adb", serial: "ZF5", executor: executor, ledger: ledger)
        let commands = await executor.commands.map(\.arguments)
        #expect(commands == [
            ["-s", "ZF5", "reverse", "--list"],
            ["-s", "ZF5", "reverse", "tcp:8082", "tcp:8082"],
            ["-s", "ZF5", "reverse", "--remove", "tcp:8082"],
        ])
        #expect(await ledger.ports(serial: "ZF5").isEmpty)
    }

    @Test("A failing removal is best effort and the ledger is cleared anyway")
    func failingRemovalDoesNotThrow() async {
        let executor = ScriptedReverseExecutor(listOutput: "", failRemove: true)
        let ledger = AndroidDevServerReverseLedger()
        await AndroidDevServerReverse.apply(
            ports: [8081], adbPath: "/sdk/adb", serial: "ZF5", executor: executor, ledger: ledger
        )
        await AndroidDevServerReverse.release(adbPath: "/sdk/adb", serial: "ZF5", executor: executor, ledger: ledger)
        #expect(await ledger.ports(serial: "ZF5").isEmpty)
        // A second release has nothing left to remove.
        let before = await executor.commands.count
        await AndroidDevServerReverse.release(adbPath: "/sdk/adb", serial: "ZF5", executor: executor, ledger: ledger)
        #expect(await executor.commands.count == before)
    }

    @Test("An unreadable list still reverses, and the rule is Trail's to remove")
    func unreadableList() async {
        let executor = ScriptedReverseExecutor(listOutput: "", failList: true)
        let ledger = AndroidDevServerReverseLedger()
        await AndroidDevServerReverse.apply(
            ports: [8081], adbPath: "/sdk/adb", serial: "ZF5", executor: executor, ledger: ledger
        )
        #expect(await ledger.ports(serial: "ZF5") == [8081])
    }

    @Test("reverse --list lines give the device-side ports")
    func parsesList() {
        let output = "host-19 tcp:8081 tcp:8081\nUsbFfs tcp:9000 tcp:9001\nUsbFfs localabstract:x tcp:5\n\njunk\n"
        #expect(AndroidDevServerReverse.parseReverseList(output) == [8081, 9000])
    }
}

private actor ScriptedReverseExecutor: AndroidCommandExecuting {
    private(set) var commands: [AndroidCommand] = []
    let listOutput: String
    let failRemove: Bool
    let failList: Bool

    init(listOutput: String, failRemove: Bool = false, failList: Bool = false) {
        self.listOutput = listOutput
        self.failRemove = failRemove
        self.failList = failList
    }

    func run(_ command: AndroidCommand, timeoutNanoseconds _: UInt64) async throws -> AndroidCommandResult {
        commands.append(command)
        if command.arguments.contains("--list") {
            return AndroidCommandResult(
                termination: .exited(failList ? 1 : 0), standardOutput: listOutput, standardError: ""
            )
        }
        if command.arguments.contains("--remove"), failRemove {
            return AndroidCommandResult(termination: .exited(1), standardOutput: "", standardError: "not found")
        }
        return AndroidCommandResult(termination: .exited(0), standardOutput: "", standardError: "")
    }
}
