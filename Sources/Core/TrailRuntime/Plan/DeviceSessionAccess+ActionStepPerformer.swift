import Foundation

/// A Session runs a plan's steps with the same calls its single operations make.
extension DeviceSessionAccess: ActionStepPerformer {
    public func performApplicationOperation(
        _ operation: ActionPlanApplicationOperation
    ) async throws -> ApplicationOperationReceipt {
        switch operation {
        case let .launch(applicationID, options): try await launchApplication(applicationID, options: options)
        case let .activate(applicationID): try await activateApplication(applicationID)
        case let .terminate(applicationID): try await terminateApplication(applicationID)
        case let .uninstall(applicationID): try await uninstallApplication(applicationID)
        case let .reset(applicationID): try await resetApplication(applicationID)
        case let .clearData(applicationID): try await clearApplicationData(applicationID)
        case let .openURL(url): try await openURL(url)
        }
    }
}
