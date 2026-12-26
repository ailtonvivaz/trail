use trail_base::TrailErrorDetail;
use trail_runtime::{SessionSetupFailure, SessionTeardownReport};

const CLEANUP_FAILURES: &str = "cleanupFailures";

/// Preserves the primary setup error while folding every rollback observation into the failure.
/// Repeated calls are idempotent because setup rollback itself is idempotent and the summary is
/// normalized here rather than appended as duplicate diagnostics.
pub(crate) fn merging_cleanup_report(
    teardown: &SessionTeardownReport,
    mut failure: SessionSetupFailure,
) -> SessionSetupFailure {
    let mut entries: Vec<String> = Vec::new();
    let mut add = |entry: String| {
        if !entry.is_empty() && !entries.contains(&entry) {
            entries.push(entry);
        }
    };
    for detail in failure.error.details.iter().filter(|detail| detail.key == CLEANUP_FAILURES) {
        detail.value.split(',').for_each(|entry| add(entry.to_owned()));
    }
    for cleanup in &teardown.failures {
        add(format!("{}:{}", cleanup.resource, cleanup.code.as_str()));
    }
    failure.error.details.retain(|detail| detail.key != CLEANUP_FAILURES);
    if !entries.is_empty() {
        failure.error.details.push(TrailErrorDetail::new(CLEANUP_FAILURES, entries.join(",")));
    }
    for cleanup in &teardown.failures {
        if !failure.error.causes.contains(&cleanup.code) {
            failure.error.causes.push(cleanup.code);
        }
    }
    failure.resource_absence_proven &= teardown.resource_absence_proven;
    failure
}
