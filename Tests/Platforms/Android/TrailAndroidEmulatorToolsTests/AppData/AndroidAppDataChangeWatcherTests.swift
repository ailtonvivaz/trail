import Foundation
import Synchronization
import Testing
@testable import TrailAndroidShared
@testable import TrailAndroidToolsShared

@Suite("Android App Data change watcher")
struct AndroidAppDataChangeWatcherTests {
    private let key = AndroidAppDataChangeHub.Key(
        serial: "emulator-5556",
        bootIdentity: "boot-1",
        applicationID: "com.trail.fixture"
    )

    @Test("inotifyd lines as measured on API 36 classify into content and structure", arguments: [
        ("n\tshared_prefs\tspike.xml\r", AndroidAppDataInotify.Event.content),
        ("w\tshared_prefs\tspike.xml", .content),
        ("c\tdatabases\tspike.db-wal\r", .content),
        ("y\tfiles/mmkv\tdefault", .content),
        ("n\tfiles\tmmkv\r", .structure),
        ("n\t.\tshared_prefs", .structure),
        ("D\tfiles\r", .structure),
        ("d\t.\tdatabases", .structure),
        ("D\tdatabases", .structure),
        ("x\tshared_prefs", .structure),
    ])
    func classifiesEvents(line: String, expected: AndroidAppDataInotify.Event) {
        #expect(AndroidAppDataInotify.event(line) == expected)
    }

    @Test("A diagnostic or an unwatched folder is not an event", arguments: [
        "inotifyd: files/mmkv: No such file or directory",
        "run-as: package not debuggable: com.trail.fixture",
        "n\tcache\tx",
        "n\tfiles\tstate.json.tmp",
        "y\tfiles\tstate.json",
        "n\t.\tnewdir",
        "",
    ])
    func ignoresNonEvents(line: String) {
        #expect(AndroidAppDataInotify.event(line) == nil)
    }

    @Test("Event lines are told from diagnostics")
    func eventLines() {
        #expect(AndroidAppDataInotify.isEventLine("n\tfiles\tstate.json\r"))
        #expect(!AndroidAppDataInotify.isEventLine("inotifyd: files/mmkv: No such file or directory"))
        #expect(!AndroidAppDataInotify.isEventLine("run-as: package not debuggable: com.trail.fixture"))
    }

    @Test("The remote command runs inotifyd as the app over the folders present only")
    func remoteCommand() {
        let command = AndroidAppDataInotify.remoteCommand(applicationID: "com.trail.fixture")
        #expect(command.hasPrefix("run-as 'com.trail.fixture' sh -c '"))
        #expect(command.contains("for d in shared_prefs databases files/mmkv; do [ -d \"$d\" ]"))
        #expect(command.contains("\"$d:cwndmyDMx\""))
        #expect(command.contains("for d in . files; do"))
        #expect(command.contains("\"$d:ndmyDMx\""))
        #expect(command.contains("exec inotifyd - \"$@\""))
    }

    @Test("One inotifyd per app: both subscribers hear a content change, through adb shell -tt")
    func sharesOneWatcher() async throws {
        let opener = ScriptedOpener()
        let hub = AndroidAppDataChangeHub(opener: opener)
        let first = await hub.changes(for: key, adbPath: "/adb")
        let second = await hub.changes(for: key, adbPath: "/adb")
        #expect(opener.openCount == 1)
        let command = try #require(opener.lastCommand)
        #expect(Array(command.arguments.prefix(4)) == ["-s", "emulator-5556", "shell", "-tt"])

        opener.emit("w\tshared_prefs\tprefs.xml\r")
        var firstIterator = first.makeAsyncIterator()
        var secondIterator = second.makeAsyncIterator()
        #expect(await firstIterator.next() != nil)
        #expect(await secondIterator.next() != nil)
    }

    @Test("A folder born ends every subscriber's stream after a signal, and the next opens a new watcher")
    func structureReopens() async throws {
        let opener = ScriptedOpener()
        let hub = AndroidAppDataChangeHub(opener: opener)
        let stream = await hub.changes(for: key, adbPath: "/adb")
        opener.emit("n\tfiles\tmmkv")
        var signals = 0
        for await _ in stream { signals += 1 }
        #expect(signals == 1)
        #expect(opener.cancelCount == 1)

        _ = await hub.changes(for: key, adbPath: "/adb")
        #expect(opener.openCount == 2)
    }

    @Test("The last subscriber leaving stops the remote watcher")
    func lastSubscriberStops() async throws {
        let opener = ScriptedOpener()
        let hub = AndroidAppDataChangeHub(opener: opener)
        var first: AsyncStream<Void>? = await hub.changes(for: key, adbPath: "/adb")
        var second: AsyncStream<Void>? = await hub.changes(for: key, adbPath: "/adb")
        first = nil
        try await waitUntil { opener.cancelCount == 0 }
        second = nil
        try await waitUntil { opener.cancelCount == 1 }
        _ = (first, second)
    }

    private func waitUntil(_ condition: @Sendable () -> Bool) async throws {
        for _ in 0..<200 where !condition() {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(condition())
    }
}

/// An `inotifyd` whose lines the test writes; counts opens and cancels.
private final class ScriptedOpener: AndroidApplicationContextEventStreamOpening, Sendable {
    private struct State {
        var continuation: AndroidApplicationContextLineStream.Continuation?
        var command: AndroidCommand?
        var opens = 0
        var cancels = 0
    }

    private let state = Mutex(State())

    var openCount: Int { state.withLock { $0.opens } }
    var cancelCount: Int { state.withLock { $0.cancels } }
    var lastCommand: AndroidCommand? { state.withLock { $0.command } }

    func emit(_ line: String) {
        _ = state.withLock { $0.continuation }?.yield(line)
    }

    func open(_ command: AndroidCommand) -> AndroidApplicationContextEventStream {
        let pair = AndroidApplicationContextLineStream.makeStream()
        state.withLock {
            $0.continuation = pair.continuation
            $0.command = command
            $0.opens += 1
        }
        return AndroidApplicationContextEventStream(lines: pair.stream) { [self] in
            state.withLock { $0.cancels += 1 }
            pair.continuation.finish()
        }
    }
}
