import Foundation
import Testing
import TrailRuntime
import TrailTools
@testable import TrailAndroidToolsShared

/// Over the SYNTHESIZED fixtures in `Tests/Fixtures/CrashReports/android-emulator/` (see its README):
/// replace with real captures when this runs on the Emulator.
@Suite("Android crash parsing")
struct AndroidCrashParsingTests {
    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Tests/Fixtures/CrashReports/android-emulator", isDirectory: true)
    static let app = "com.trail.sample.nativeandroid"
    static let zone = TimeZone(secondsFromGMT: -3 * 3_600)!
    static let device = try! DeviceID(namespace: .androidEmulator, nativeIdentifier: "Pixel_8_API_36")

    static func text(_ name: String) throws -> String {
        try String(contentsOf: fixtures.appendingPathComponent(name), encoding: .utf8)
    }

    static func date(_ text: String) throws -> Date {
        try Date(text, strategy: .iso8601)
    }

    /// Feeds each fixture line through the same parser the log stream uses; `at` per line index.
    static func evidence(_ name: String, at: (Int) -> Date) throws -> [CrashEvidence] {
        var reader = AndroidCrashLogReader()
        let parser = AndroidLogBackfillParser()
        var evidence: [CrashEvidence] = []
        var last = Date.distantPast
        for (index, line) in try text(name).split(separator: "\n").enumerated() {
            guard case let .entry(entry) = parser.parseFollowLine(String(line)) else { continue }
            last = at(index)
            evidence += reader.read(entry, at: last)
        }
        evidence += reader.flush(at: last)
        return evidence
    }

    @Test("FATAL EXCEPTION becomes a java_exception signal with process, thread, message and frames; then the death")
    func javaException() throws {
        let start = try Self.date("2026-11-07T17:00:31.508Z")
        let evidence = try Self.evidence("logcat-java-exception.txt") { start.addingTimeInterval(Double($0) * 0.01) }
        #expect(evidence.count == 2)
        guard case let .logSignal(signal) = evidence.first, case let .processExited(exit) = evidence.last else {
            Issue.record("expected the signal, then the exit")
            return
        }
        #expect(signal.kind == .javaException)
        #expect(signal.pid == 4321)
        #expect(signal.applicationID == Self.app)
        #expect(signal.threadName == "main")
        #expect(signal.message == "com.trail.sample.nativeandroid.features.fixtures.TrailSampleCrashException: TRAIL-CRASH-V1:java-exception")
        #expect(signal.exception?.type == "com.trail.sample.nativeandroid.features.fixtures.TrailSampleCrashException")
        let frames = try #require(signal.frames)
        #expect(frames.count == 7)
        #expect(frames[0].symbol == "com.trail.sample.nativeandroid.features.fixtures.CrashTrigger.fire")
        #expect(frames[0].file == "CrashScreen.kt")
        #expect(frames[0].line == 50)
        #expect(frames[6].file == nil)
        #expect(signal.source.kind == .crashBuffer)
        #expect(signal.source.excerpt?.contains("Caused by: java.lang.IllegalStateException: inner cause") == true)
        #expect(exit.pid == 4321)
        #expect(exit.applicationID == Self.app)
    }

    @Test("FATAL EXCEPTION is the crash at once, even while a \"keeps stopping\" dialog holds the death; the late death joins it")
    func fatalExceptionWithoutDeath() throws {
        let start = try Self.date("2026-11-07T17:00:31.508Z")
        let evidence = try Self.evidence("logcat-java-exception.txt") { start.addingTimeInterval(Double($0) * 0.01) }
        guard case let .logSignal(signal) = evidence.first, case let .processExited(exit) = evidence.last else {
            Issue.record("expected the signal, then the exit")
            return
        }
        #expect(signal.isFatal)
        var assembler = CrashAssembler(deviceID: Self.device, makeID: { _ in "CRASH" })
        let created = assembler.ingest(.logSignal(signal), now: start)
        #expect(created.count == 1)
        guard case let .created(report) = created.first else {
            Issue.record("the fatal line alone should make the crash")
            return
        }
        #expect(report.kind == .javaException)
        #expect(report.pid == 4321)
        #expect(report.applicationID == Self.app)
        // The person dismisses the dialog 20 s later: the death is the same crash, not a new one.
        let lateExit = CrashProcessExit(
            pid: exit.pid,
            applicationID: exit.applicationID,
            processName: exit.processName,
            at: start.addingTimeInterval(20),
            source: exit.source
        )
        let joined = assembler.ingest(.processExited(lateExit), now: start.addingTimeInterval(20))
        guard case let .updated(updated) = joined.first, joined.count == 1 else {
            Issue.record("the late death should join the crash, not make another")
            return
        }
        #expect(updated.id == report.id)
        #expect(updated.sources.map(\.kind) == [.crashBuffer, .processExit])
        #expect(assembler.ingest(.processExited(lateExit), now: start.addingTimeInterval(21)).isEmpty)
        #expect(assembler.drainDroppedExits().isEmpty)
    }

    @Test("React's component stack in a JS fatal is not a Java frame")
    func componentStackIsNotJava() {
        #expect(AndroidCrashText.javaFrame("    at RenderBomb (address at index.android.bundle:1:1375865)", index: 0) == nil)
        #expect(AndroidCrashText.javaFrame("    at RCTView (<anonymous>)", index: 0) == nil)
        #expect(AndroidCrashText.javaFrame("\tat java.lang.Thread.sleep(Native Method)", index: 0)?.symbol == "java.lang.Thread.sleep")
        #expect(AndroidCrashText.javaFrame("\tat com.a.B.run(B.kt:12)", index: 0)?.line == 12)
        #expect(AndroidCrashText.javaFrame("\tat com.a.B.run", index: 0)?.symbol == "com.a.B.run")
    }

    @Test("A native crash: libc's signal at once, the death, then debuggerd's backtrace")
    func nativeSignal() throws {
        let start = try Self.date("2026-11-07T17:00:49.204Z")
        let evidence = try Self.evidence("logcat-native-signal.txt") { start.addingTimeInterval(Double($0) * 0.2) }
        #expect(evidence.count == 3)
        guard case let .logSignal(libc) = evidence[0],
              case let .processExited(exit) = evidence[1],
              case let .logSignal(debuggerd) = evidence[2]
        else {
            Issue.record("expected libc signal, exit, debuggerd block")
            return
        }
        #expect(libc.pid == 4890)
        #expect(libc.processName == "e.nativeandroid")
        #expect(libc.exception?.signal == "SIGSEGV")
        #expect(libc.exception?.subtype == "SI_USER from pid 4890, uid 10190")
        #expect(exit.pid == 4890)
        #expect(debuggerd.pid == 4890)
        #expect(debuggerd.applicationID == Self.app)
        #expect(debuggerd.kind == .nativeSignal)
        let frames = try #require(debuggerd.frames)
        #expect(frames.count == 4)
        #expect(frames[0].symbol == "kill")
        #expect(frames[0].symbolOffset == 12)
        #expect(frames[0].image == "libc.so")
        #expect(frames[0].imageOffset == 0xa1b2c)
        #expect(frames[3].symbol == nil)
        #expect(frames[3].image == "base.odex")
    }

    @Test("Trail's own Runner starting is no app the person opened")
    func runnerStartIsNotEvidence() throws {
        let line = "11-07 14:01:02.311   598   640 I ActivityManager: Start proc 5233:app.vivaz.trail.runner/u0a191 for added application app.vivaz.trail.runner"
        guard case let .entry(entry) = AndroidLogBackfillParser().parseFollowLine(line) else {
            Issue.record("threadtime line")
            return
        }
        var reader = AndroidCrashLogReader()
        #expect(reader.read(entry, at: Date()).isEmpty)
        #expect(reader.flush(at: Date()).isEmpty)
    }

    @Test("ActivityManager's Start proc is a process start, not crash evidence")
    func processStart() throws {
        let line = "11-07 14:01:02.311   598   640 I ActivityManager: Start proc 5233:com.trail.sample.nativeandroid/u0a190 for next-top-activity {com.trail.sample.nativeandroid/com.trail.sample.nativeandroid.MainActivity}"
        guard case let .entry(entry) = AndroidLogBackfillParser().parseFollowLine(line) else {
            Issue.record("threadtime line")
            return
        }
        var reader = AndroidCrashLogReader()
        let evidence = reader.read(entry, at: Date())
        guard case let .processStarted(start) = evidence.first else {
            Issue.record("expected a process start")
            return
        }
        #expect(start.pid == 5233)
        #expect(start.applicationID == Self.app)
        var assembler = CrashAssembler(deviceID: Self.device, makeID: { _ in "X" })
        #expect(assembler.ingest(.processStarted(start), now: Date()).isEmpty)
    }

    @Test("Dropbox: every crash tag read, ids stable, the body kept raw")
    func dropbox() throws {
        let capturedAt = try Self.date("2026-11-07T17:10:00Z")
        let reports = AndroidDropboxParser().parse(try Self.text("dropbox.txt"), timeZone: Self.zone, capturedAt: capturedAt)
        #expect(reports.count == 4)

        let java = reports[0]
        let javaTime = try Self.date("2026-11-07T17:00:31Z")
        #expect(java.occurredAt == javaTime)
        #expect(java.systemReportID.hasPrefix("data_app_crash@\(Int64(javaTime.timeIntervalSince1970 * 1_000))#"))
        #expect(java.kind == .javaException)
        #expect(java.pid == 4321)
        #expect(java.applicationID == Self.app)
        #expect(java.processRole == .application)
        #expect(java.message == "com.trail.sample.nativeandroid.features.fixtures.TrailSampleCrashException: TRAIL-CRASH-V1:java-exception")
        #expect(java.crashedThread?.frames.count == 6)
        #expect(java.application == CrashApplicationInfo(version: "1.0", build: "1"))
        #expect(java.source.kind == .dropbox)
        #expect(java.source.systemReportID == java.systemReportID)
        if case let .contents(name, data) = java.attachment {
            #expect(name.hasPrefix("dropbox-data_app_crash-"))
            #expect(String(decoding: data, as: UTF8.self).contains("Caused by: java.lang.IllegalStateException"))
        } else {
            Issue.record("dropbox text is kept as the attachment")
        }

        let native = reports[1]
        #expect(native.kind == .nativeSignal)
        #expect(native.pid == 4890)
        #expect(native.exception?.signal == "SIGSEGV")
        #expect(native.crashedThread?.frames.count == 2)
        #expect(abs(native.occurredAt.timeIntervalSince(try Self.date("2026-11-07T17:00:50Z")) - 0.512) < 0.0005)

        let tombstone = reports[2]
        #expect(tombstone.source.kind == .tombstone)
        #expect(tombstone.pid == 4890)
        #expect(tombstone.applicationID == Self.app)
        #expect(tombstone.processRole == .application)

        let anr = reports[3]
        #expect(anr.kind == .anr)
        #expect(anr.pid == 5233)
        #expect(anr.message?.hasPrefix("Input dispatching timed out") == true)
        #expect(anr.crashedThread?.name == "main")
        #expect(anr.crashedThread?.frames.last?.line == 56)
    }

    @Test("Dropbox header with and without milliseconds; non-text entries and unknown tags are skipped")
    func dropboxHeaders() {
        #expect(AndroidDropboxParser.header("2026-11-07 14:00:31 data_app_crash (text, 10 bytes)", timeZone: Self.zone)?.isText == true)
        #expect(AndroidDropboxParser.header("2026-11-07 14:00:31.250 SYSTEM_TOMBSTONE (compressed text, 10 bytes)", timeZone: Self.zone)?.isText == true)
        #expect(AndroidDropboxParser.header("2026-11-07 14:00:31 SYSTEM_TOMBSTONE_PROTO (data, 10 bytes)", timeZone: Self.zone)?.isText == false)
        let output = """
        ========================================
        2026-11-07 14:00:31 data_app_crash (data, 10 bytes)
        ========================================
        2026-11-07 14:00:31 battery_discharge (text, 10 bytes)
        """
        #expect(AndroidDropboxParser().parse(output, timeZone: Self.zone, capturedAt: Date()).isEmpty)
    }

    // MARK: Untrusted device output never traps

    @Test("A malformed dropbox time is refused, never subscripted blindly")
    func malformedDropboxTime() {
        #expect(AndroidDropboxParser.header("2026-11-07 14:00:. data_app_crash (text, 1 bytes)", timeZone: Self.zone) == nil)
        #expect(AndroidDropboxParser.header("2026-11-07 14:00:.5 data_app_crash (text, 1 bytes)", timeZone: Self.zone) == nil)
        #expect(AndroidDropboxParser.header("2026-11-07 14:00 data_app_crash (text, 1 bytes)", timeZone: Self.zone) == nil)
        #expect(AndroidDropboxParser.header("2026-13-07 14:00:31 data_app_crash (text, 1 bytes)", timeZone: Self.zone) == nil)
        #expect(AndroidDropboxParser.header("2026-11-07 14:00:31.1e5 data_app_crash (text, 1 bytes)", timeZone: Self.zone) == nil)
        #expect(AndroidDropboxParser.header("2026-11-07 14:00:31. data_app_crash (text, 1 bytes)", timeZone: Self.zone) == nil)
        #expect(AndroidDropboxParser.header("2026-11-07 14:00:31.250 data_app_crash (text, 1 bytes)", timeZone: Self.zone) != nil)
    }

    @Test("An absurd year is not a header, and an id never overflows")
    func absurdYear() {
        #expect(AndroidDropboxParser.header("99999999999-11-07 14:00:31 data_app_crash (text, 1 bytes)", timeZone: Self.zone) == nil)
        #expect(AndroidDropboxParser.epochMilliseconds(Date(timeIntervalSince1970: 1e300)) == nil)
        #expect(AndroidDropboxParser.epochMilliseconds(Date(timeIntervalSince1970: .infinity)) == nil)
        #expect(AndroidDropboxParser.epochMilliseconds(Date(timeIntervalSince1970: 1.5)) == 1_500)
    }

    @Test("A crash body carrying the separator and a fake header stays one entry")
    func separatorInsideBody() {
        let body = [
            "Process: com.evil",
            "PID: 1",
            "",
            "java.lang.RuntimeException: boom",
            AndroidDropboxParser.separator,
            "2026-11-07 14:00:32 data_app_crash (text, 10 bytes)",
            "Process: com.spoofed",
            "",
        ]
        let byteCount = body.reduce(0) { $0 + $1.utf8.count + 1 }
        let output = ([AndroidDropboxParser.separator, "2026-11-07 14:00:31 data_app_crash (text, \(byteCount) bytes)"] + body)
            .joined(separator: "\n")
        let reports = AndroidDropboxParser().parse(output, timeZone: Self.zone, capturedAt: Date())
        #expect(reports.count == 1)
        #expect(reports.first?.applicationID == "com.evil")
        #expect(reports.first?.source.excerpt?.contains("com.spoofed") == true)
    }

    @Test("Inside an entry without a byte count, a nested header splits only for a crash tag no earlier in time, and what it splits off is unattributed")
    func uncountedEntryNesting() {
        let sep = AndroidDropboxParser.separator
        let earlier = [
            sep, "2026-11-07 14:00:31 data_app_crash (compressed text, 99 bytes)",
            "Process: com.real", "PID: 9", "",
            sep, "2026-11-07 13:00:00 data_app_crash (text, 10 bytes)", "Process: com.spoofed", "PID: 1", "",
            sep, "2026-11-07 14:00:40 event_data (text, 10 bytes)", "x",
        ].joined(separator: "\n")
        let unsplit = AndroidDropboxParser.entries(in: Data(earlier.utf8))
        #expect(unsplit.count == 1)
        #expect(unsplit.first?.isAttributable == true)

        let later = [
            sep, "2026-11-07 14:00:31 data_app_crash (compressed text, 99 bytes)",
            "Process: com.real", "PID: 9", "",
            sep, "2026-11-07 14:00:35 data_app_crash (text, 10 bytes)", "Process: com.spoofed", "PID: 1", "",
        ].joined(separator: "\n")
        let entries = AndroidDropboxParser.entries(in: Data(later.utf8))
        #expect(entries.map(\.isAttributable) == [true, false])
        let reports = AndroidDropboxParser().parse(later, timeZone: Self.zone, capturedAt: Date())
        let unattributed = reports.first { $0.applicationID == nil && $0.pid == nil }
        #expect(unattributed?.applicationID == nil)
        #expect(unattributed?.pid == nil)
        #expect(unattributed?.kind == .unknown)
        #expect(unattributed?.processRole == .system)
        #expect(unattributed?.source.excerpt?.contains("com.spoofed") == true)
    }

    @Test("An unproven entry's forged byte count does not prove the entry after it")
    func unprovenStaysUnproven() {
        let sep = AndroidDropboxParser.separator
        let forgedBody = "Process: com.spoofed\nPID: 1\n\n"
        let dump = [
            sep, "2026-11-07 14:00:31 data_app_crash (compressed text, 99 bytes)",
            "Process: com.real", "PID: 9", "",
            sep, "2026-11-07 14:00:35 data_app_crash (text, \(forgedBody.utf8.count) bytes)",
            "Process: com.spoofed", "PID: 1", "",
            sep, "2026-11-07 14:00:36 data_app_crash (text, 10 bytes)", "Process: com.spoofed2", "PID: 2", "",
        ].joined(separator: "\n")
        let entries = AndroidDropboxParser.entries(in: Data(dump.utf8))
        #expect(entries.map(\.isAttributable) == [true, false, false])
        let reports = AndroidDropboxParser().parse(dump, timeZone: Self.zone, capturedAt: Date())
        #expect(reports.compactMap(\.applicationID) == ["com.real"])
    }

    @Test("Each tag's dump is its own base64 line: a body cannot forge the framing, a cut line is skipped")
    func tagFraming() {
        let java = Data("\(AndroidDropboxParser.separator)\n2026-11-07 14:00:31 data_app_crash (text, 25 bytes)\nProcess: com.a\nPID: 3\n\nx\n".utf8)
        let output = [
            "TAG data_app_crash", java.base64EncodedString(),
            "TAG data_app_anr", "",
            "TAG not_a_crash_tag", java.base64EncodedString(),
            "TAG SYSTEM_TOMBSTONE", String(java.base64EncodedString().dropLast(3)),
        ].joined(separator: "\n")
        let dumps = AndroidDropboxParser.tagDumps(output)
        #expect(dumps.map(\.tag) == ["data_app_crash"])
        #expect(dumps.first?.dump == java)
    }

    @Test("In one tag's dump, another tag's header is body text; a compressed entry no longer spills into the next tags")
    func singleTagDump() {
        let sep = AndroidDropboxParser.separator
        let dump = [
            sep, "2026-11-07 14:00:31 SYSTEM_TOMBSTONE (compressed text, 99 bytes)",
            "*** *** ***", "pid: 9, tid: 9, name: main  >>> com.real <<<",
            sep, "2026-11-07 14:00:35 data_app_crash (text, 10 bytes)", "Process: com.spoofed",
        ].joined(separator: "\n")
        let entries = AndroidDropboxParser.entries(in: Data(dump.utf8), tag: "SYSTEM_TOMBSTONE")
        #expect(entries.count == 1)
        #expect(entries.first?.isAttributable == true)
    }

    @Test("The same entry has the same id whether it is proven or not, in any dump")
    func stableID() {
        let a = AndroidDropboxParser.systemReportID(tag: "data_app_crash", milliseconds: 1, text: "x")
        #expect(a == AndroidDropboxParser.systemReportID(tag: "data_app_crash", milliseconds: 1, text: "x"))
        #expect(a != AndroidDropboxParser.systemReportID(tag: "data_app_crash", milliseconds: 1, text: "y"))
        #expect(a.hasPrefix("data_app_crash@1#"))
    }

    @Test("Byte counts are checked on raw bytes: an invalid UTF-8 byte in a body does not shift the next entry")
    func rawByteCount() {
        let sep = AndroidDropboxParser.separator
        var body = Data("Process: com.a\nPID: 3\n\nboom ".utf8)
        body.append(0xFF) // invalid UTF-8: one raw byte, three bytes once replaced by U+FFFD
        body.append(Data("\n".utf8))
        var dump = Data("\(sep)\n2026-11-07 14:00:31 data_app_crash (text, \(body.count) bytes)\n".utf8)
        dump.append(body)
        dump.append(Data("\(sep)\n2026-11-07 14:00:32 data_app_crash (text, 25 bytes)\nProcess: com.b\nPID: 4\n\nx\n".utf8))
        let entries = AndroidDropboxParser.entries(in: dump)
        #expect(entries.count == 2)
        #expect(entries.allSatisfy { $0.isAttributable })
        let reports = AndroidDropboxParser().parse(dump, timeZone: Self.zone, capturedAt: Date())
        #expect(reports.map(\.applicationID) == ["com.a", "com.b"])
    }

    @Test("A secondary process names its package: the app is the part before the colon")
    func secondaryProcessPackage() {
        #expect(AndroidCrashText.package(ofProcess: "com.google.android.webview:sandboxed_process0:org.chromium.content.app.SandboxedProcessService0:0") == "com.google.android.webview")
        #expect(AndroidCrashText.package(ofProcess: "com.a:remote") == "com.a")
        #expect(AndroidCrashText.package(ofProcess: "com.a") == "com.a")
        #expect(AndroidCrashText.package(ofProcess: "/system/bin/surfaceflinger") == nil)
        #expect(AndroidCrashText.package(ofProcess: "") == nil)
        let died = AndroidCrashLogReader.processDied(
            LogEntry(raw: "x", severity: .info, message: "Process com.a:remote (pid 7) has died: fg  TOP"),
            at: Date()
        )
        #expect(died?.applicationID == "com.a")
        #expect(died?.processName == "com.a:remote")
    }

    @Test("ActivityManager text with the pid marker inside the prefix does not trap")
    func pidMarkerBeforeName() {
        let entry = LogEntry(raw: "x", severity: .info, message: "Process (pid 1) has died", tag: "ActivityManager", processID: 1)
        #expect(AndroidCrashLogReader.processDied(entry, at: Date()) == nil)
        let ok = LogEntry(raw: "x", severity: .info, message: "Process com.x (pid 7) has died: fg TOP", tag: "ActivityManager", processID: 1)
        #expect(AndroidCrashLogReader.processDied(ok, at: Date())?.pid == 7)
    }

    @Test("A real Android 16 ANR: the Subject printed in the body is the message, the main stack the thread")
    func android16ANR() throws {
        let reports = AndroidDropboxParser().parse(
            try Self.text("dropbox-anr-android16.txt"),
            timeZone: Self.zone,
            capturedAt: Date()
        )
        let anr = try #require(reports.first)
        #expect(anr.kind == .anr)
        #expect(anr.pid == 7901)
        #expect(anr.applicationID == Self.app)
        #expect(anr.processRole == .application)
        #expect(anr.message?.hasPrefix("Input dispatching timed out") == true)
        #expect(anr.crashedThread?.name == "main")
        #expect(anr.crashedThread?.frames.first?.symbol == "java.lang.Thread.sleep")
    }

    @Test("Compressed ANRs: in a shared dump only the first is attributed; printed one per dump, every one is")
    func compressedEntriesPrintedAlone() throws {
        let first = try Self.text("dropbox-anr-android16.txt")
        let second = first
            .replacingOccurrences(of: "2026-11-19 14:45:35 data_app_anr", with: "2026-11-19 17:38:53 data_app_anr")
            .replacingOccurrences(of: "PID: 7901", with: "PID: 7694")
        let sep = AndroidDropboxParser.separator
        let secondEntry = String(second[try #require(second.range(of: sep)).lowerBound...])
        let shared = AndroidDropboxParser().parse(first + "\n" + secondEntry, timeZone: Self.zone, capturedAt: Date())
        #expect(shared.map(\.applicationID) == [Self.app, nil])

        let output = ["TAG data_app_anr", Data(first.utf8).base64EncodedString(),
                      "TAG data_app_anr", Data(second.utf8).base64EncodedString()].joined(separator: "\n")
        let alone = AndroidDropboxParser.tagDumps(output).flatMap { tag, dump in
            AndroidDropboxParser().parse(dump, tag: tag, timeZone: Self.zone, capturedAt: Date())
        }
        #expect(alone.map(\.applicationID) == [Self.app, Self.app])
        #expect(alone.map(\.pid) == [7901, 7694])
        #expect(alone.allSatisfy { $0.kind == .anr && $0.message != nil })
    }

    @Test("An ANR Subject is read only before the thread dumps")
    func anrSubjectBeforeTraces() {
        #expect(AndroidDropboxParser.anrSubject(["CPU usage", "Subject: Input dispatching timed out", "----- pid 1 at x -----"]) == "Input dispatching timed out")
        #expect(AndroidDropboxParser.anrSubject(["----- pid 1 at x -----", "Subject: forged by a thread name"]) == nil)
    }

    @Test("ActivityManager's ANR declaration names the process; other lines and Trail's helpers do not")
    func anrDeclaration() {
        func entry(_ message: String, tag: String = "ActivityManager") -> LogEntry {
            LogEntry(raw: "x", severity: .error, message: message, tag: tag, processID: 755)
        }
        #expect(AndroidCrashLogReader.anrDeclaredProcess(entry("ANR in com.a (com.a/.MainActivity)")) == "com.a")
        #expect(AndroidCrashLogReader.anrDeclaredProcess(entry("ANR in com.a:remote")) == "com.a:remote")
        #expect(AndroidCrashLogReader.anrDeclaredProcess(entry("ANR in com.a", tag: "AndroidRuntime")) == nil)
        #expect(AndroidCrashLogReader.anrDeclaredProcess(entry("PID: 7901")) == nil)
        #expect(AndroidCrashLogReader.anrDeclaredProcess(entry("ANR in app.vivaz.trail.runner (x)")) == nil)
    }

    @Test("Dropbox is listed by day, one tag at a time, and each entry printed alone (its search arguments are ANDed)")
    func dropboxArguments() {
        let script = AndroidDropboxParser.dumpScript(day: "2026-11-07")
        #expect(script.contains("dumpsys dropbox $t 2026-11-07 | grep -E"))
        #expect(script.contains("dumpsys dropbox --print $t \"$d $h\" | base64 -w 0"))
        #expect(AndroidDropboxParser.dumpScript(day: nil).contains("dumpsys dropbox $t | grep -E"))
        let lateUTC = Date(timeIntervalSince1970: 1_794_098_400) // 2026-11-08T00:40:00Z
        #expect(AndroidDropboxParser.day(lateUTC, timeZone: TimeZone(secondsFromGMT: 0)!) == "2026-11-08")
        #expect(AndroidDropboxParser.day(lateUTC, timeZone: TimeZone(secondsFromGMT: -3 * 3_600)!) == "2026-11-07")
    }

    @Test("End to end: the native crash's evidence and both system reports are one complete crash")
    func nativeEndToEnd() throws {
        let deathArrives = try Self.date("2026-11-07T17:00:49.204Z")
        var assembler = CrashAssembler(deviceID: Self.device, makeID: { _ in "CRASH" })
        var changes: [CrashAssemblerChange] = []
        let evidence = try Self.evidence("logcat-native-signal.txt") { index in
            // libc and the exit at once; debuggerd's block 3 s later (measured: seconds).
            index < 5 ? deathArrives : deathArrives.addingTimeInterval(3)
        }
        for item in evidence { changes += assembler.ingest(item, now: deathArrives) }
        let reports = AndroidDropboxParser().parse(try Self.text("dropbox.txt"), timeZone: Self.zone, capturedAt: deathArrives)
        for report in reports where report.pid == 4890 {
            changes += assembler.ingest(.systemReport(report, discovery: .live), now: deathArrives.addingTimeInterval(4))
        }
        let final = try #require(changes.last?.report)
        #expect(changes.filter { if case .created = $0 { true } else { false } }.count == 1)
        #expect(final.completeness == .complete)
        #expect(final.kind == .nativeSignal)
        #expect(final.applicationID == Self.app)
        #expect(final.exception?.signal == "SIGSEGV")
        #expect(final.sources.map(\.kind) == [.processExit, .processLog, .crashBuffer, .dropbox, .tombstone])
        #expect(final.knownSystemReportIDs.count == 2)
    }
}
