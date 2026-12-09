import Foundation
import Testing
import TrailTools
@testable import TrailIOSShared

@Suite("iOS crash log line")
struct IOSCrashLogLineTests {
    /// A real `log stream --style ndjson` line from an iOS 26.2 Simulator (Swift `fatalError`).
    static let line = #"{"timezoneName":"","messageType":"Default","eventType":"logEvent","source":null,"formatString":"%s","userID":503,"activityIdentifier":0,"subsystem":"","category":"","threadID":14634904,"senderImageUUID":"C62F8D53-88B1-335B-991E-5BC56D71D347","backtrace":{"frames":[{"imageOffset":103512,"imageUUID":"C62F8D53-88B1-335B-991E-5BC56D71D347"}]},"bootUUID":"","processImagePath":"\/Users\/dev\/Library\/Developer\/CoreSimulator\/Devices\/920C7471-4CFB-4CEE-8427-CE6023DDDF50\/data\/Containers\/Bundle\/Application\/667AA0FE-BAFE-444C-AAEF-C6D71EBA0061\/TrailCrashSample.app\/TrailCrashSample","senderImagePath":"\/Library\/Developer\/CoreSimulator\/Volumes\/iOS_23C52\/Library\/Developer\/CoreSimulator\/Profiles\/Runtimes\/iOS 26.2.simruntime\/Contents\/Resources\/RuntimeRoot\/usr\/lib\/swift\/libswiftCore.dylib","timestamp":"2026-11-08 21:18:12.458820-0300","machTimestamp":2695181771918,"eventMessage":"TrailCrashSample\/TrailCrashSampleApp.swift:40: Fatal error: Trail crash sample: swift fatal","processImageUUID":"5BDF94C1-448E-47F2-8494-4FF59082078D","traceID":1701553600448430084,"processID":45120,"senderProgramCounter":103512,"parentActivityIdentifier":0}"#

    @Test("The live ndjson line of a Swift fatal error becomes a swift_fatal signal with its pid")
    func swiftFatalLine() throws {
        guard case let .entry(entry) = IOSLogBackfillParser().parseFollowLine(Self.line, maximumRawLineBytes: 64 * 1024) else {
            Issue.record("the line did not parse")
            return
        }
        let signal = try #require(CrashLogSignalReader().signal(in: entry, at: Date()))
        #expect(signal.kind == .swiftFatal)
        #expect(signal.pid == 45120)
        #expect(signal.message == "TrailCrashSample/TrailCrashSampleApp.swift:40: Fatal error: Trail crash sample: swift fatal")
    }
}
