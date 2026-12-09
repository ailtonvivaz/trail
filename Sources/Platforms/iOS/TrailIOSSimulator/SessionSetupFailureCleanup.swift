import TrailRuntime

private let cleanupFailuresDetailKey = "cleanupFailures"

/// Preserves the primary setup error while folding every rollback observation into the failure.
/// Repeated calls are idempotent because setup rollback itself is idempotent and the summary is
/// normalized here rather than appended as duplicate diagnostics.
func mergingCleanupReport(
    _ teardown: SessionTeardownReport,
    into failure: SessionSetupFailure
) -> SessionSetupFailure {
    var cleanupEntries: [String] = []
    for detail in failure.error.details where detail.key == cleanupFailuresDetailKey {
        for entry in detail.value.split(separator: ",").map(String.init) {
            if !cleanupEntries.contains(entry) {
                cleanupEntries.append(entry)
            }
        }
    }
    for cleanupFailure in teardown.failures {
        let entry = "\(cleanupFailure.resource):\(cleanupFailure.code.rawValue)"
        if !cleanupEntries.contains(entry) {
            cleanupEntries.append(entry)
        }
    }

    var details = failure.error.details.filter { $0.key != cleanupFailuresDetailKey }
    if !cleanupEntries.isEmpty {
        details.append(
            TrailErrorDetail(
                key: cleanupFailuresDetailKey,
                value: cleanupEntries.joined(separator: ",")
            )
        )
    }

    var causes = failure.error.causes
    for code in teardown.failures.map(\.code) where !causes.contains(code) {
        causes.append(code)
    }

    return SessionSetupFailure(
        error: TrailError(
            code: failure.error.code,
            message: failure.error.message,
            retryable: failure.error.retryable,
            details: details,
            causes: causes
        ),
        resourceAbsenceProven: failure.resourceAbsenceProven
            && teardown.resourceAbsenceProven
    )
}
