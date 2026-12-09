import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("Trail CLI input brief: VoiceOver touch notice")
struct TrailInputBriefNoticeTests {
    private static func receipt(_ screenReader: ScreenReaderState?) -> ActionReceipt {
        ActionReceipt(
            actionID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            deviceID: "ios-device:00008110-0000000000000000",
            sessionID: "session-brief",
            generation: 1,
            sequence: 1,
            kind: .tap,
            scope: .physical,
            outcome: .performed,
            action: .init(kind: .tap, scope: .physical),
            resolution: .init(method: .explicitPoint),
            timing: .init(
                queueNanoseconds: 1,
                resolutionNanoseconds: 2,
                dispatchNanoseconds: 3,
                totalNanoseconds: 6
            ),
            screenReader: screenReader,
            metadata: ResponseMetadata(protocolVersion: .current, correlationID: "cli-brief-notice")
        )
    }

    @Test("the brief names `trail screen-reader do` only when a touch bypasses the reader")
    func noticeOnlyWhenTouchBypassesReader() {
        let notice = "VoiceOver is on, but on iOS 26 Trail's touches reach the app, not VoiceOver: this acted on the "
            + "app directly. To drive VoiceOver use `trail screen-reader do`."
        let bypassed = inputBriefDescription(
            Self.receipt(ScreenReaderState(enabled: true, reader: .voiceOver, touchReachesReader: false))
        )
        #expect(bypassed.hasPrefix("tap performed\n"))
        #expect(bypassed.hasSuffix(notice))
        for state: ScreenReaderState? in [
            ScreenReaderState(enabled: true, reader: .voiceOver),
            ScreenReaderState(enabled: false, reader: .voiceOver, touchReachesReader: false),
            nil,
        ] {
            #expect(inputBriefDescription(Self.receipt(state)) == "tap performed")
        }
    }
}
