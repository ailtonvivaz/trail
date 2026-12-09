import Foundation
import Testing
import TrailAPITypes
@testable import TrailClient

@Suite("TrailClient crash mapping")
struct TrailClientCrashMappingTests {
    @Test("A crash summary maps every field as sent; the headline reads message, else exception")
    func summary() throws {
        let occurredAt = Date(timeIntervalSince1970: 1_800_000_000)
        let summary = try GeneratedModelMapper.crashSummary(.init(
            id: "01JCRASH000000000000000000",
            deviceId: "ios-simulator:fixture",
            applicationId: "com.example.app",
            processName: "Example",
            pid: 42,
            processRole: .application,
            discovery: .live,
            kind: .swiftFatal,
            completeness: .provisional,
            pendingReason: .awaitingSystemReport,
            occurredAt: occurredAt,
            exception: .init(_type: "EXC_BREAKPOINT", signal: "SIGTRAP"),
            message: "Fatal error: boom\nsecond line",
            frames: [.init(index: 1, image: "Example", symbol: "f()", file: "App.swift", line: 9)]
        ))
        #expect(summary.kind == .swiftFatal)
        #expect(summary.processID == 42)
        #expect(summary.pendingReason == .awaitingSystemReport)
        #expect(summary.headline == "Fatal error: boom")
        #expect(summary.frames.first?.sourceLocation == "App.swift:9")

        let bare = CrashSummary(
            id: "x", deviceID: "d", applicationID: nil, processName: "P", processID: nil,
            processRole: .application, discovery: .live, kind: .unknown, completeness: .provisional,
            pendingReason: nil, occurredAt: occurredAt, exception: nil, message: nil, frames: []
        )
        #expect(bare.headline == nil)
    }

    @Test("A crash read waits at most 30 seconds")
    func waitBounds() throws {
        #expect(try TrailClient.crashWaitMilliseconds(.seconds(20)) == 20_000)
        #expect(try TrailClient.crashWaitMilliseconds(.milliseconds(1_500)) == 1_500)
        #expect(throws: TrailClientError.self) { try TrailClient.crashWaitMilliseconds(.seconds(31)) }
    }

    @Test("Every public crash value has the wire's raw value")
    func rawValues() {
        for kind in CrashKind.allCases { #expect(Components.Schemas.CrashKind(rawValue: kind.rawValue) != nil) }
        for value in CrashSourceKind.allCases { #expect(Components.Schemas.CrashSourceKind(rawValue: value.rawValue) != nil) }
        for value in CrashDetail.allCases { #expect(Components.Schemas.CrashDetail(rawValue: value.rawValue) != nil) }
    }
}
