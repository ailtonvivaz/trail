import Foundation
import Synchronization
import Testing
@testable import TrailLogging

/// What a release build writes; the test build is a development build, which reveals.
@Suite("Trail log lines and the log file", .releaseLogging)
struct TrailLoggingTests {
    @Test("a category is the area, then the topic")
    func category() {
        #expect(TrailLogger(.daemon, "bootstrap").category == "daemon.bootstrap")
        #expect(TrailLogger(.cli).category == "cli")
    }

    @Test("a value is private unless its type proves it is Trail's")
    func redaction() {
        let secret = "hunter2"
        let code = "timeout"
        let message: TrailLogMessage = "Failed code=\(code, privacy: .private) text=\(secret, privacy: .private)"
        #expect(message.description == "Failed code=<private> text=<private>")
    }

    @Test("a number is public unless marked private")
    func numbers() {
        let count = 3
        let message: TrailLogMessage = "frames=\(count, privacy: .public) ratio=\(0.5, privacy: .public) ok=\(true, privacy: .public) pin=\(1234, privacy: .private)"
        #expect(message.description == "frames=3 ratio=0.5 ok=true pin=<private>")
    }

    @Test("a closed enum writes its raw value")
    func closedEnum() {
        let message: TrailLogMessage = "mode=\(Mode.slow, privacy: .public) other=\(Mode.fast, privacy: .public)"
        #expect(message.description == "mode=slow-mode other=fast")
        #expect(TrailLogValue.public(Mode.slow).text == "slow-mode")
    }

    @Test("an id keeps Trail's shapes and hashes anything a user named")
    func ids() throws {
        let uuid = UUID().uuidString
        let simulator = "ios-simulator:\(uuid)"
        let correlation = "corr-\(UUID().uuidString.lowercased())"
        let named = "android-emulator:My_Pixel"
        let message: TrailLogMessage =
            "\(simulator, privacy: .id) \(correlation, privacy: .id) \(named, privacy: .id) \("br.com.acme.app", privacy: .hash)"
        let parts = message.description.split(separator: " ").map(String.init)
        #expect(parts[0] == simulator)
        #expect(parts[1] == correlation)
        #expect(parts[2].wholeMatch(of: /android-emulator:<hash:[0-9a-f]{8}>/) != nil)
        #expect(parts[3].wholeMatch(of: /<hash:[0-9a-f]{8}>/) != nil)
        #expect(!message.description.contains("My_Pixel"))
        #expect(!message.description.contains("acme"))
    }

    @Test("an error never writes what it carries")
    func errors() {
        struct Failure: Error { let path: String }
        let failure = Failure(path: "/Users/someone/Projects/Secret/app")
        let message: TrailLogMessage = "failed \(error: failure)"
        #expect(!message.description.contains("/Users"))
        #expect(!message.description.contains("Secret"))
        #expect(message.description.hasPrefix("failed "))
        #expect(!TrailLogValue.error(failure).text.contains("Secret"))
    }

    @Test("a phone's lines about a Mac or a device keep the id, the name and the error's words out of a release log")
    func remoteLinesHideIdentity() {
        struct Rejected: Error, CustomStringConvertible {
            let description: String
        }
        let hostID = "HOSTMARKER-8f3a-Ada's-Mac.local"
        let deviceID = "DEVICEMARKER:00008150-001A2B3C4D5E6F70"
        let failure = Rejected(description: "ERRORMARKER 192.0.2.7 refused Grace's iPhone")
        let busy = Action.restart
        let lines: [TrailLogMessage] = [
            "Paired Mac migrated to the host list host=\(hostID, privacy: .hash)",
            "Forgetting a Mac failed host=\(hostID, privacy: .hash): \(error: failure)",
            "Retry ignored with sample data device=\(deviceID, privacy: .hash)",
            "Device action ignored: \(busy, privacy: .public) is pending device=\(deviceID, privacy: .hash)",
            "Device action dropped: no connection to the Mac device=\(deviceID, privacy: .hash)",
            "Pairing failed: \(error: failure)",
            "Device action failed: \(error: failure)",
        ]
        for line in lines {
            let text = line.description
            for marker in ["HOSTMARKER", "DEVICEMARKER", "ERRORMARKER", "192.0.2", "Ada", "Grace", "00008150"] {
                #expect(!text.contains(marker), "\(marker) reached the log: \(text)")
            }
        }
        // What stays: the event, the failure's type, the closed action, and one id to follow across lines.
        #expect(lines[3].description.hasPrefix("Device action ignored: restart is pending device=<hash:"))
        #expect(lines[1].description.contains("Rejected"))
        #expect(lines[0].description.contains(TrailLogValue.hash(hostID).text))
    }

    @Test("a development build reveals what a release build hides")
    func reveals() {
        #expect(TrailLog.render("hunter2", .private, reveals: false) == "<private>")
        #expect(TrailLog.render("hunter2", .private, reveals: true) == "hunter2")
        #expect(TrailLog.render("br.com.acme.app", .hash, reveals: true) == "br.com.acme.app")
        #expect(TrailLog.render(error: Failure2(path: "/Users/x"), reveals: true).contains("/Users/x"))
        #expect(!TrailLog.render(error: Failure2(path: "/Users/x"), reveals: false).contains("/Users/x"))
    }

    @Test("fields follow the message as key=value, quoted when they need it, private ones redacted")
    func fields() {
        let recorder = Recorder()
        recorder.logger.error("Capture failed", [
            "device": .public("A1"),
            "reason": .public("no space left"),
            "text": .private("hunter2"),
            "error.type": .type(of: FieldFailure()),
        ])
        #expect(recorder.messages == [
            "Capture failed device=A1 reason=\"no space left\" text=<private> error.type=TrailLoggingTests.FieldFailure",
        ])
    }

    @Test("a Windows line break inside a field is escaped, never written as a new line")
    func crlf() {
        let recorder = Recorder()
        recorder.logger.debug("Command failed", ["stderr": .public("line1\r\nline2")])
        #expect(recorder.messages == [#"Command failed stderr="line1\r\nline2""#])
    }

    @Test("the timestamp is ISO 8601 in UTC with milliseconds")
    func timestamp() {
        #expect(TrailLogLine.timestamp(Date(timeIntervalSince1970: 0)) == "1970-01-01T00:00:00.000Z")
        // 2026-11-20T12:34:56.789Z
        #expect(TrailLogLine.timestamp(Date(timeIntervalSince1970: 1_795_178_096.789)) == "2026-11-20T12:34:56.789Z")
        // A leap day, and the last millisecond of a year.
        #expect(TrailLogLine.timestamp(Date(timeIntervalSince1970: 1_709_164_800)) == "2024-02-29T00:00:00.000Z")
        #expect(TrailLogLine.timestamp(Date(timeIntervalSince1970: 1_735_689_599.999)) == "2024-12-31T23:59:59.999Z")
    }

    @Test("a line names its time, level, process and category, and keeps a multi-line message")
    func line() {
        let entry = TrailLogEntry(
            date: Date(timeIntervalSince1970: 0),
            level: .notice,
            category: "runtime.session",
            message: "Session retiring\nreason=closed"
        )
        let line = TrailLogLine.format(entry, process: "daemon", processID: 42)
        #expect(line == "1970-01-01T00:00:00.000Z notice  daemon[42] runtime.session: Session retiring\n\treason=closed\n")
        #expect(TrailLogLine.level(of: line.split(separator: "\n")[0]) == .notice)
        #expect(TrailLogLine.level(of: line.split(separator: "\n")[1]) == nil)
    }

    @Test("the file keeps every line it is given")
    func writesLines() throws {
        let directory = try TemporaryDirectory()
        let sink = TrailFileLogSink(logsDirectory: directory.url.appendingPathComponent("logs", isDirectory: true), process: "daemon")
        sink.write(entry("first"))
        sink.write(entry("second"))
        let text = try String(contentsOf: sink.fileURL, encoding: .utf8)
        #expect(sink.fileURL.path.hasSuffix("/logs/daemon.log"))
        #expect(text.split(separator: "\n").count == 2)
        #expect(text.contains("daemon.test: first"))
    }

    @Test("past the limit the file rotates once and never keeps more than two")
    func rotates() throws {
        let directory = try TemporaryDirectory()
        let sink = TrailFileLogSink(logsDirectory: directory.url.appendingPathComponent("logs", isDirectory: true), process: "daemon", maximumBytes: 2_000)
        for index in 0 ..< 400 {
            sink.write(entry("line \(index)"))
        }
        let logs = directory.url.appendingPathComponent("logs", isDirectory: true)
        let names = try FileManager.default.contentsOfDirectory(atPath: logs.path)
            .filter { !$0.hasSuffix(".lock") }
            .sorted()
        #expect(names == ["daemon.log", "daemon.log.1"])
        #expect(try size(sink.fileURL) <= 2_000)
        #expect(try size(sink.rotatedFileURL) <= 2_000)
        // The newest line is in the current file.
        #expect(try String(contentsOf: sink.fileURL, encoding: .utf8).contains("line 399"))
    }

    @Test("two writers of the same file lose no line and tear none")
    func twoWriters() async throws {
        let directory = try TemporaryDirectory()
        let first = TrailFileLogSink(logsDirectory: directory.url.appendingPathComponent("logs", isDirectory: true), process: "cli")
        let second = TrailFileLogSink(logsDirectory: directory.url.appendingPathComponent("logs", isDirectory: true), process: "cli")
        await withTaskGroup(of: Void.self) { group in
            for (name, sink) in [("a", first), ("b", second)] {
                group.addTask {
                    for index in 0 ..< 500 { sink.write(entry("\(name) \(index)")) }
                }
            }
        }
        let lines = try String(contentsOf: first.fileURL, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 1_000)
        #expect(lines.allSatisfy { TrailLogLine.level(of: $0) == .debug })
    }

    @Test("a writer follows the file after another one rotated it")
    func followsRotation() throws {
        let directory = try TemporaryDirectory()
        let stale = TrailFileLogSink(logsDirectory: directory.url.appendingPathComponent("logs", isDirectory: true), process: "cli", maximumBytes: 1_000)
        stale.write(entry("before"))
        let other = TrailFileLogSink(logsDirectory: directory.url.appendingPathComponent("logs", isDirectory: true), process: "cli", maximumBytes: 1_000)
        for index in 0 ..< 30 { other.write(entry("filler \(index)")) }
        for index in 0 ..< 30 { stale.write(entry("after \(index)")) }
        let current = try String(contentsOf: stale.fileURL, encoding: .utf8)
        #expect(current.contains("after 29"))
        #expect(try size(stale.fileURL) <= 1_000)
    }

    @Test("a revealing process writes its own .dev.log, which a release archive can tell by its name")
    func revealingFileName() throws {
        let directory = try TemporaryDirectory()
        let revealing = TrailFileLogSink(logsDirectory: directory.url.appendingPathComponent("logs", isDirectory: true), process: "daemon", revealing: true)
        revealing.write(entry("revealed"))
        #expect(revealing.fileURL.lastPathComponent == "daemon.dev.log")
        #expect(revealing.rotatedFileURL.lastPathComponent == "daemon.dev.log.1")
        let release = TrailFileLogSink(logsDirectory: directory.url.appendingPathComponent("logs", isDirectory: true), process: "daemon")
        #expect(release.fileURL.lastPathComponent == "daemon.log")
        #expect(TrailFileLogSink.isRevealing(fileName: "daemon.dev.log"))
        #expect(TrailFileLogSink.isRevealing(fileName: "cli.dev.log.1"))
        #expect(!TrailFileLogSink.isRevealing(fileName: "daemon.log"))
        #expect(!TrailFileLogSink.isRevealing(fileName: "daemon.log.1"))
        // The line still names its process, not the file.
        #expect(try String(contentsOf: revealing.fileURL, encoding: .utf8).contains(" daemon["))
    }

    @Test("a file that cannot be opened drops the line and does not throw")
    func unwritable() throws {
        let directory = try TemporaryDirectory()
        // The folder of the log is a file: it can never be created.
        let blocker = directory.url.appendingPathComponent("logs")
        try Data().write(to: blocker)
        let sink = TrailFileLogSink(logsDirectory: directory.url.appendingPathComponent("logs", isDirectory: true), process: "daemon")
        sink.write(entry("lost"))
        sink.write(entry("lost again"))
        #expect(!FileManager.default.fileExists(atPath: sink.fileURL.path))
    }

    @Test("each destination takes the levels from its own minimum")
    func destinations() {
        let everything = Recorder()
        let important = Recorder(category: everything.logger.category, from: .warning)
        everything.logger.debug("step")
        everything.logger.error("failed")
        #expect(everything.messages == ["step", "failed"])
        #expect(important.messages == ["failed"])
    }

    private func size(_ url: URL) throws -> Int {
        try #require(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
    }
}

private enum Action: String, CaseIterable {
    case restart
}

private func entry(_ message: String) -> TrailLogEntry {
    TrailLogEntry(date: Date(), level: .debug, category: "daemon.test", message: message)
}

/// Destinations are process-wide and every test target runs in one process, so a recorder is
/// added, never installed over the others, and only keeps the lines of its own category.
private final class Recorder: TrailLogSink {
    let logger: TrailLogger
    private let category: String
    private let lines = Mutex<[String]>([])
    var messages: [String] { lines.withLock { $0 } }

    init(topic: StaticString = #function, category: String? = nil, from level: TrailLogLevel = .debug) {
        logger = TrailLogger(.diagnostics, topic)
        self.category = category ?? logger.category
        TrailLog.add(TrailLogDestination(self, from: level))
    }

    func write(_ entry: TrailLogEntry) {
        guard entry.category == category else { return }
        lines.withLock { $0.append(entry.message) }
    }
}

private struct TemporaryDirectory: ~Copyable {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-logging-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}

struct FieldFailure: Error {}

private struct Failure2: Error { let path: String }

private enum Mode: String, CaseIterable {
    case fast
    case slow = "slow-mode"
}
