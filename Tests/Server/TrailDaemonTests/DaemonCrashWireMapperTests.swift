import Foundation
import Testing
import TrailRuntime
import TrailTools
import TrailAPITypes

@testable import TrailDaemon

@Suite("Crash wire mapping")
struct DaemonCrashWireMapperTests {
    static let device = try! DeviceID(namespace: .iOSSimulator, nativeIdentifier: "D5412577-3A1C-4C1A-9BD7-FCFBE3BA26FB")

    static func report(frames: Int = 20) -> CrashReport {
        CrashReport(
            id: DaemonCrashStore.makeID(at: Date(timeIntervalSince1970: 1_800_000_000)),
            deviceID: device,
            applicationID: "com.trail.sample.nativeios",
            processName: "Trail Native Sample iOS",
            pid: 42,
            processRole: .application,
            discovery: .live,
            kind: .objcException,
            completeness: .provisional,
            pendingReason: .awaitingSystemReport,
            occurredAt: Date(timeIntervalSince1970: 1_800_000_000),
            exception: CrashException(type: "EXC_CRASH", signal: "SIGABRT"),
            message: "*** Terminating app due to uncaught exception 'TrailSampleCrashException'",
            crashedThread: CrashThread(index: 0, frames: (0..<frames).map {
                CrashFrame(index: $0, image: "Sample", symbol: "f\($0)", imageOffset: UInt64($0) * 16)
            }),
            javascriptFrames: [JavaScriptStackFrame(functionName: "App", url: "index.bundle", line: 3, column: 9, isInternal: true)],
            sources: [CrashSource(kind: .processExit, reference: "pid 42", capturedAt: Date(timeIntervalSince1970: 1_800_000_000))]
        )
    }

    @Test("Every crash value maps to the wire enum with the same raw value")
    func enumsShareRawValues() throws {
        for kind in CrashKind.allCases {
            #expect(Components.Schemas.CrashKind(rawValue: kind.rawValue) != nil)
        }
        for value in CrashCompleteness.allCases { #expect(Components.Schemas.CrashCompleteness(rawValue: value.rawValue) != nil) }
        for value in CrashPendingReason.allCases { #expect(Components.Schemas.CrashPendingReason(rawValue: value.rawValue) != nil) }
        for value in CrashProcessRole.allCases { #expect(Components.Schemas.CrashProcessRole(rawValue: value.rawValue) != nil) }
        for value in CrashDiscovery.allCases { #expect(Components.Schemas.CrashDiscovery(rawValue: value.rawValue) != nil) }
        for value in CrashSourceKind.allCases { #expect(Components.Schemas.CrashSourceKind(rawValue: value.rawValue) != nil) }
    }

    @Test("The summary is bounded; the full report keeps every frame, JS frame and source")
    func summaryAndFull() throws {
        let report = Self.report()
        let summary = try DaemonWireMapper.crashSummary(report)
        #expect(summary.frames.count == CrashReportSummary.leadingFrameCount)
        #expect(summary.kind == .objcException)
        #expect(summary.pendingReason == .awaitingSystemReport)
        #expect(summary.exception?._type == "EXC_CRASH")
        #expect(summary.application == nil)

        let full = try DaemonWireMapper.crashReport(report)
        #expect(full.crashedThread?.frames.count == 20)
        #expect(full.crashedThread?.frames.last?.imageOffset == Int64(19 * 16))
        #expect(full.javascriptFrames?.first?._internal == true)
        #expect(full.sources.first?.kind == .processExit)
    }

    @Test("A listing without a limit is unbounded only for deletion; the route defaults to 50")
    func filterLimit() {
        #expect(DaemonWireMapper.crashFilter(deviceID: nil, applicationID: nil, since: nil, includeSystem: nil, limit: nil).limit == nil)
        #expect(DaemonWireMapper.crashFilter(deviceID: nil, applicationID: "a", since: nil, includeSystem: true, limit: 5).includeSystem)
    }
}
