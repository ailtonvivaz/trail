import Foundation
import Testing
@testable import TrailTools

/// Lines as the iOS Simulator's os_log wrote them.
@Suite("Crash log signal reader")
struct CrashLogSignalReaderTests {
    static let at = Date(timeIntervalSince1970: 1_800_000_000)

    static func entry(_ message: String, pid: Int = 92810) -> LogEntry {
        LogEntry(
            raw: "{\"eventMessage\":\"…\"}",
            severity: .error,
            message: message,
            process: "Trail Native Sample iOS",
            processID: pid
        )
    }

    @Test("A Swift trap is swift_fatal with its own words")
    func swiftFatal() throws {
        let signal = try #require(CrashLogSignalReader().signal(
            in: Self.entry("CrashFixtureView.swift:76: Fatal error: TRAIL-CRASH-V1:swift-fatal"),
            at: Self.at
        ))
        #expect(signal.kind == .swiftFatal)
        #expect(signal.pid == 92810)
        #expect(signal.message == "CrashFixtureView.swift:76: Fatal error: TRAIL-CRASH-V1:swift-fatal")
        #expect(signal.source.kind == .processLog)
    }

    @Test("A Release React Native fatal rethrown as an exception carries its JS stack (iOS 27.2, Expo 58)")
    func releaseJavaScriptStack() throws {
        let text = "*** Terminating app due to uncaught exception 'RCTFatalException: Unhandled JS Exception: Error: TRAIL-CRASH-V1:js-error', reason: 'ExceptionsManager.reportException raised an exception: Unhandled JS Exception: Error: TRAIL-CRASH-V1:js-error, stack:\nanonymous@141316:25\n'\n*** First throw call stack:\n(\n\t0   CoreFoundation   0x00000001c02896e8 __exceptionPreprocess + 172\n)"
        let signal = try #require(CrashLogSignalReader().signal(in: Self.entry(text), at: Self.at))
        #expect(signal.kind == .objcException)
        #expect(signal.javascriptFrames == [
            JavaScriptStackFrame(functionName: "anonymous", url: nil, line: 141_316, column: 25),
        ])
    }

    @Test("JS frames in the Hermes/JSC and V8 shapes, read until the first line that is not one")
    func javascriptFrameShapes() {
        let text = """
        Error: boom, stack:
        onPress@http://localhost:8081/index.bundle?platform=ios:1234:56
        anonymous@141316:25
        at render (App.tsx:12:3)
        at http://localhost:8081/index.bundle:9:1
        forEach@[native code]
        at com.facebook.react.bridge.JavaMethodWrapper.invoke(JavaMethodWrapper.java:372)
        onLater@1:2
        """
        let frames = CrashLogSignalReader.javascriptFrames(in: text)
        #expect(frames == [
            JavaScriptStackFrame(functionName: "onPress", url: "http://localhost:8081/index.bundle?platform=ios", line: 1_234, column: 56),
            JavaScriptStackFrame(functionName: "anonymous", url: nil, line: 141_316, column: 25),
            JavaScriptStackFrame(functionName: "render", url: "App.tsx", line: 12, column: 3),
            JavaScriptStackFrame(functionName: nil, url: "http://localhost:8081/index.bundle", line: 9, column: 1),
            JavaScriptStackFrame(functionName: "forEach", url: nil, line: nil, column: nil),
        ])
        #expect(CrashLogSignalReader.javascriptFrames(in: "Error: no stack here") == nil)
    }

    @Test("An uncaught exception keeps its name and its message without the throw stack")
    func objcException() throws {
        let text = """
        *** Terminating app due to uncaught exception 'TrailSampleCrashException', reason: 'TRAIL-CRASH-V1:objc-exception'
        *** First throw call stack:
        (
        \t0   CoreFoundation   0x0000000180ec97c8 __exceptionPreprocess + 160
        )
        """
        let signal = try #require(CrashLogSignalReader().signal(in: Self.entry(text), at: Self.at))
        #expect(signal.kind == .objcException)
        #expect(signal.exception?.type == "TrailSampleCrashException")
        #expect(signal.message == "*** Terminating app due to uncaught exception 'TrailSampleCrashException', reason: 'TRAIL-CRASH-V1:objc-exception'")
    }

    @Test("A React Native fatal is js_fatal")
    func javascriptFatal() throws {
        let signal = try #require(CrashLogSignalReader().signal(
            in: Self.entry("Unhandled JS Exception: Error: TRAIL-CRASH-V1:js-error"),
            at: Self.at
        ))
        #expect(signal.kind == .jsFatal)
    }

    @Test("An ordinary line is not a signal")
    func ordinary() {
        #expect(CrashLogSignalReader().signal(in: Self.entry("TRAIL-CRASH-TRIGGER swift-fatal"), at: Self.at) == nil)
        #expect(CrashLogSignalReader().signal(in: Self.entry("Fatal error count: 0"), at: Self.at) == nil)
    }
}
