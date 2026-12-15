import Foundation

extension ActionPlanApplicationOperation {
    /// The application whose data this operation erases, when it erases data. `nil` inside = the
    /// selected application.
    var erasesData: String?? {
        switch self {
        case let .uninstall(application): .some(application)
        case let .reset(application), let .clearData(application): .some(application)
        default: nil
        }
    }
}

extension ActionPlan {
    /// Stands for the selected application when a step names none and the caller knows no app.
    public static let selectedApplication = "the selected application"

    /// The applications whose data a step erases, sorted. A step without an application erases
    /// `selectedApplication`'s data.
    public func erasedApplications(selectedApplication: String? = nil) -> [String] {
        var applications: Set<String> = []
        for step in steps {
            guard case let .application(operation) = step.call, let application = operation.erasesData else { continue }
            applications.insert(application ?? selectedApplication ?? Self.selectedApplication)
        }
        return applications.sorted()
    }

    /// Erasing app data runs without a question on a simulator or an emulator, where nothing is the
    /// person's own. On a physical device the person's data is real: the plan asks for this call's
    /// confirmation before its first step, so a Run never stops halfway on its own erase step.
    public func requireErasureConfirmation(
        on device: DeviceDescriptor,
        subject: String,
        selectedApplication: String? = nil
    ) throws(TrailError) {
        guard device.environment == .physical, !SessionCallConfirmation.isConfirmed else { return }
        let applications = erasedApplications(selectedApplication: selectedApplication)
        guard !applications.isEmpty else { return }
        let refusal = TrailError.confirmationRequired(.init(
            effect: .applicationReset,
            scope: .everyCall,
            summary: "This \(subject) erases app data for \(applications.joined(separator: ", ")) "
                + "on the physical device \(device.name)."
        ))
        throw TrailError(
            code: refusal.code, message: refusal.message,
            details: refusal.details + [.init(key: "deviceId", value: device.deviceID.rawValue)]
        )
    }
}
