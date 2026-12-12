import TrailRuntime

/// Direct effects of a parsed plan. UI input and URLs can also change state inside an app.
public struct ScenarioEffects: Sendable, Hashable {
    public private(set) var erasesDataFor: Set<String> = []
    public private(set) var changesLifecycle = false
    public private(set) var opensURL = false
    public private(set) var sendsInput = false

    public init(_ scenario: Scenario) {
        for step in scenario.steps {
            switch step.action {
            case let .launch(app, clearState, _):
                changesLifecycle = true
                if clearState { erasesDataFor.insert(app ?? scenario.app) }
            case .terminate:
                changesLifecycle = true
            case let .clearData(app):
                changesLifecycle = true
                erasesDataFor.insert(app ?? scenario.app)
            case .openUrl:
                opensURL = true
            case .tap, .doubleTap, .longPress, .fill, .type, .clear, .pressKey, .back, .home, .swipe, .scroll:
                sendsInput = true
            case .waitFor, .assertVisible, .assertNotVisible, .assertText:
                break
            }
        }
    }

    /// Authorization belongs to this request, even on a simulator and in an existing Session.
    public func requireConfirmation(on deviceID: DeviceID) throws(TrailError) {
        guard !erasesDataFor.isEmpty, !SessionCallConfirmation.isConfirmed else { return }
        let apps = erasesDataFor.sorted().joined(separator: ", ")
        let refusal = TrailError.confirmationRequired(.init(
            effect: .applicationReset,
            scope: .everyCall,
            summary: "This Scenario permanently erases app data for \(apps) on \(deviceID.rawValue)."
        ))
        throw TrailError(
            code: refusal.code, message: refusal.message,
            details: refusal.details + [.init(key: "deviceId", value: deviceID.rawValue)]
        )
    }
}
