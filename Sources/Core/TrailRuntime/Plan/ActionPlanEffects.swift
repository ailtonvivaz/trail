import Foundation

/// The direct effects of a plan, known before it runs. UI input and URLs can also change state
/// inside an app; erasing an application's data needs the person's yes for this call.
public struct ActionPlanEffects: Sendable, Hashable {
    /// Applications whose data a step erases; `selected` stands for the selected application.
    public private(set) var erasesDataFor: Set<String> = []
    public private(set) var changesLifecycle = false
    public private(set) var opensURL = false
    public private(set) var sendsInput = false

    public static let selectedApplication = "the selected application"

    public init(_ plan: ActionPlan, selectedApplication: String? = nil) {
        for step in plan.steps {
            switch step.call {
            case .input, .scroll:
                sendsInput = true
            case .wait, .assertElement:
                break
            case let .application(operation):
                if case .openURL = operation {
                    opensURL = true
                } else {
                    changesLifecycle = true
                }
                if let application = operation.erasesData {
                    erasesDataFor.insert(application ?? selectedApplication ?? Self.selectedApplication)
                }
            }
        }
    }

    /// Authorization belongs to this request, even on a simulator and in an existing Session.
    public func requireConfirmation(on deviceID: DeviceID, subject: String) throws(TrailError) {
        guard !erasesDataFor.isEmpty, !SessionCallConfirmation.isConfirmed else { return }
        let apps = erasesDataFor.sorted().joined(separator: ", ")
        let refusal = TrailError.confirmationRequired(.init(
            effect: .applicationReset,
            scope: .everyCall,
            summary: "This \(subject) permanently erases app data for \(apps) on \(deviceID.rawValue)."
        ))
        throw TrailError(
            code: refusal.code, message: refusal.message,
            details: refusal.details + [.init(key: "deviceId", value: deviceID.rawValue)]
        )
    }
}
