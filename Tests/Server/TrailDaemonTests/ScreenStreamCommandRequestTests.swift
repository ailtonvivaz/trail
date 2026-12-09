import Testing
import TrailRuntime
@testable import TrailDaemon

@Suite("Screen stream command requests")
struct ScreenStreamCommandRequestTests {
    @Test("Android Back is the system key, dispatched without a visual baseline")
    func androidBackDispatchesTheSystemKey() throws {
        let request = try ScreenStreamInteractiveCommand.back.inputRequest(on: .androidEmulator)

        #expect(request.action == .physical(.back(bestEffort: false)))
        #expect(request.completion == .dispatch)
    }

    @Test("iOS Back stays a best-effort edge swipe that must show a visual change")
    func iOSBackRequiresAVisualChange() throws {
        let request = try ScreenStreamInteractiveCommand.back.inputRequest(on: .iOSSimulator)

        #expect(request.action == .physical(.back(bestEffort: true)))
        #expect(request.completion.mode == .change)
        #expect(request.completion.signal == .visual)
    }

    @Test("Home, app switcher, shake and typing dispatch on every platform")
    func otherCommandsDispatch() throws {
        for namespace in DeviceNamespace.allCases {
            for command in [
                ScreenStreamInteractiveCommand.home,
                .appSwitcher,
                .shake,
                .typeFocused("a"),
            ] {
                #expect(try command.inputRequest(on: namespace).completion == .dispatch)
            }
        }
    }

    @Test("fold drives and turns are not input requests")
    func foldAndTurnAreRejected() {
        #expect(throws: TrailError.self) {
            _ = try ScreenStreamInteractiveCommand.orientation(.portrait)
                .inputRequest(on: .androidEmulator)
        }
    }
}
