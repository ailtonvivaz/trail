import Foundation
import Testing
import TrailTools
@testable import TrailIOSShared

/// Real `.ips` reports of the sample app's Crash fixture (iOS 26.2 Simulator).
@Suite("iOS crash report parser")
struct IOSCrashReportParserTests {
    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Tests/Fixtures/CrashReports/ios-simulator", isDirectory: true)
    static let udid = "D5412577-3A1C-4C1A-9BD7-FCFBE3BA26FB"
    static let capturedAt = Date(timeIntervalSince1970: 1_800_000_000)

    static func parse(_ kind: String) throws -> IOSCrashReport {
        let path = fixtures.appendingPathComponent("\(kind).ips")
        return try IOSCrashReportParser().parse(Data(contentsOf: path), path: path, capturedAt: capturedAt)
    }

    @Test("swift-fatal: device, process, signal and the app frame located in source")
    func swiftFatal() throws {
        let parsed = try Self.parse("swift-fatal")
        let report = parsed.report
        #expect(parsed.simulatorUDID == Self.udid)
        #expect(report.systemReportID == "5B5352F5-4D41-4DF8-BCD8-4E573BD618C6")
        #expect(report.pid == 92810)
        #expect(report.processName == "Trail Native Sample iOS")
        #expect(report.applicationID == "com.trail.sample.nativeios")
        #expect(report.processRole == .application)
        #expect(report.kind == .signal)
        #expect(report.exception?.type == "EXC_BREAKPOINT")
        #expect(report.exception?.signal == "SIGTRAP")
        #expect(report.exception?.termination == "Trace/BPT trap: 5")
        // The .ips never carries the process's message (no `asi` field).
        #expect(report.message == nil)
        #expect(report.application == CrashApplicationInfo(version: "1.0.0", build: "1"))
        let thread = try #require(report.crashedThread)
        #expect(thread.index == 0)
        #expect(thread.queue == "com.apple.main-thread")
        #expect(thread.frames.count == 9)
        #expect(thread.frames[0].symbol == "_assertionFailure(_:_:file:line:flags:)")
        #expect(thread.frames[0].image == "libswiftCore.dylib")
        #expect(thread.frames[1].symbol == "static CrashTrigger.fire(_:)")
        #expect(thread.frames[1].file == "CrashFixtureView.swift")
        #expect(thread.frames[1].line == 76)
        #expect(thread.frames[1].image == "Trail Native Sample iOS.debug.dylib")
        #expect(report.source.kind == .systemReport)
        #expect(report.source.reference?.hasSuffix("swift-fatal.ips") == true)
        #expect(report.attachment == .file(Self.fixtures.appendingPathComponent("swift-fatal.ips")))
    }

    @Test("captureTime keeps its fraction and its offset")
    func captureTime() throws {
        let report = try Self.parse("swift-fatal").report
        // 13:45:38.5749 -0300
        let expected = try Date("2026-11-07T16:45:38Z", strategy: .iso8601).addingTimeInterval(0.5749)
        #expect(abs(report.occurredAt.timeIntervalSince(expected)) < 0.0005)
        #expect(IOSCrashReportParser.date("2026-11-07 13:45:41.00 -0300") != nil)
        #expect(IOSCrashReportParser.date("2026-11-07 13:45:41 +0530") != nil)
        #expect(IOSCrashReportParser.date("2026-11-07T13:45:41Z") == nil)
        // Untrusted input never traps.
        #expect(IOSCrashReportParser.date("2026-11-07 13:45:. -0300") == nil)
        #expect(IOSCrashReportParser.date("99999999999-11-07 13:45:41 -0300") == nil)
        #expect(IOSCrashReportParser.date("2026-11-07 13:45:41.1e5 -0300") == nil)
    }

    @Test("objc-exception: the last exception backtrace makes it objc_exception, with the throw site")
    func objcException() throws {
        let report = try Self.parse("objc-exception").report
        #expect(report.kind == .objcException)
        #expect(report.exception?.signal == "SIGABRT")
        let frames = try #require(report.exceptionFrames)
        #expect(frames.count == 11)
        #expect(frames[1].symbol == "objc_exception_throw")
        #expect(frames[3].file == "CrashFixtureView.swift")
        #expect(frames[3].line == 82)
        #expect(report.crashedThread?.frames.count == 19)
    }

    @Test("bad-access: subtype with the faulting address")
    func badAccess() throws {
        let report = try Self.parse("bad-access").report
        #expect(report.exception?.type == "EXC_BAD_ACCESS")
        #expect(report.exception?.signal == "SIGSEGV")
        #expect(report.exception?.subtype == "KERN_INVALID_ADDRESS at 0x0000000000000010")
        #expect(report.exception?.termination == "Segmentation fault: 11")
        #expect(report.crashedThread?.frames.first?.line == 86)
    }

    @Test("abort: SIGABRT with the app frame below abort()")
    func abort() throws {
        let report = try Self.parse("abort").report
        #expect(report.exception?.signal == "SIGABRT")
        #expect(report.crashedThread?.frames[2].symbol == "abort")
        #expect(report.crashedThread?.frames[3].line == 88)
    }

    @Test("background-thread: the faulting thread is the named one, not the main thread")
    func backgroundThread() throws {
        let report = try Self.parse("background-thread").report
        let thread = try #require(report.crashedThread)
        #expect(thread.index == 7)
        #expect(thread.name == "trail.crash-fixture")
        #expect(thread.queue == nil)
        #expect(thread.frames[1].line == 92)
    }

    @Test("A system process (first party, no bundle) is a system crash")
    func systemProcess() throws {
        let header = #"{"bug_type":"309","incident_id":"I-1","name":"SpringBoard","is_first_party":1,"timestamp":"2026-11-07 13:24:39.00 -0300"}"#
        let payload = #"{"pid":77,"procName":"SpringBoard","coalitionName":"com.apple.CoreSimulator.SimDevice.ABC","captureTime":"2026-11-07 13:24:39.8000 -0300","exception":{"type":"EXC_BREAKPOINT","signal":"SIGTRAP"},"faultingThread":0,"threads":[{"frames":[{"imageIndex":0,"symbol":"-[FBSDisplayMonitor x]"}]}],"usedImages":[{"name":"FrontBoardServices"}]}"#
        let parsed = try IOSCrashReportParser().parse(
            Data((header + "\n" + payload).utf8),
            path: URL(fileURLWithPath: "/tmp/SpringBoard.ips"),
            capturedAt: Self.capturedAt
        )
        #expect(parsed.simulatorUDID == "ABC")
        #expect(parsed.report.processRole == .system)
        #expect(parsed.report.applicationID == nil)
        #expect(parsed.report.crashedThread?.frames.first?.image == "FrontBoardServices")
    }

    @Test("An App Store app of a physical iPhone (no Simulator coalition) is an application crash")
    func physicalDeviceAppStoreApp() throws {
        let header = #"{"bug_type":"309","incident_id":"I-APPSTORE","bundleID":"com.example.store","name":"Store","app_version":"4.2.0","build_version":"812","is_first_party":0,"timestamp":"2026-11-26 09:10:11.00 -0300"}"#
        let payload = #"{"pid":321,"procName":"Store","captureTime":"2026-11-26 09:10:11.5000 -0300","bundleInfo":{"CFBundleIdentifier":"com.example.store","CFBundleShortVersionString":"4.2.0","CFBundleVersion":"812"},"exception":{"type":"EXC_BAD_ACCESS","signal":"SIGSEGV","subtype":"KERN_INVALID_ADDRESS at 0x0"},"termination":{"indicator":"Segmentation fault: 11"},"faultingThread":1,"threads":[{"frames":[]},{"name":"main","queue":"com.apple.main-thread","frames":[{"imageIndex":0,"imageOffset":4096,"symbol":"closure #1 in Store.load()","symbolLocation":44}]}],"usedImages":[{"name":"Store"}]}"#
        let parsed = try IOSCrashReportParser().parse(
            Data((header + "\n" + payload).utf8),
            path: URL(fileURLWithPath: "/tmp/Store-2026-11-26-091011.ips"),
            capturedAt: Self.capturedAt
        )
        #expect(parsed.simulatorUDID == nil)
        #expect(parsed.report.processRole == .application)
        #expect(parsed.report.applicationID == "com.example.store")
        #expect(parsed.report.pid == 321)
        #expect(parsed.report.kind == .signal)
        #expect(parsed.report.exception?.signal == "SIGSEGV")
        #expect(parsed.report.application == CrashApplicationInfo(version: "4.2.0", build: "812"))
        #expect(parsed.report.crashedThread?.index == 1)
        #expect(parsed.report.crashedThread?.frames.first?.image == "Store")
        #expect(parsed.report.crashedThread?.frames.first?.symbol == "closure #1 in Store.load()")
    }

    @Test("Not a crash, not a report, or a host process are told apart")
    func refusals() throws {
        let parser = IOSCrashReportParser()
        let path = URL(fileURLWithPath: "/tmp/x.ips")
        #expect(throws: IOSCrashReportParser.Failure.notAReport) {
            try parser.parse(Data("not json".utf8), path: path, capturedAt: Self.capturedAt)
        }
        #expect(throws: IOSCrashReportParser.Failure.notACrash(bugType: "298")) {
            try parser.parse(Data((#"{"bug_type":"298"}"# + "\n{}").utf8), path: path, capturedAt: Self.capturedAt)
        }
        let host = try parser.parse(
            Data((#"{"bug_type":"309","incident_id":"H"}"# + "\n" + #"{"pid":1,"procName":"Finder","captureTime":"2026-11-07 13:24:39.8 -0300"}"#).utf8),
            path: path,
            capturedAt: Self.capturedAt
        )
        #expect(host.simulatorUDID == nil)
    }
}
