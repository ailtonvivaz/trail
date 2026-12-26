#![cfg(target_os = "macos")]

use std::sync::atomic::{AtomicUsize, Ordering};

use trail_base::{TrailError, TrailErrorCode};
use trail_ios_guest::recovering_stale_accessibility_root;

fn stale_root() -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "No root frame")
        .detail("diagnostic", "ios_accessibility_root_stale")
}

#[tokio::test]
async fn only_a_successful_restoration_allows_one_fresh_read() {
    for restored in [true, false] {
        let reads = AtomicUsize::new(0);
        let attempts = AtomicUsize::new(0);
        let value = recovering_stale_accessibility_root(
            || async { if reads.fetch_add(1, Ordering::SeqCst) == 0 { Err(stale_root()) } else { Ok("fresh") } },
            || async {
                attempts.fetch_add(1, Ordering::SeqCst);
                Ok(restored)
            },
        )
        .await;
        match value {
            Ok(value) => {
                assert!(restored);
                assert_eq!(value, "fresh");
            }
            Err(error) => {
                assert!(!restored);
                assert_eq!(error.details, stale_root().details);
            }
        }
        assert_eq!(reads.load(Ordering::SeqCst), if restored { 2 } else { 1 });
        assert_eq!(attempts.load(Ordering::SeqCst), 1);
    }
}

#[tokio::test]
async fn a_persistently_stale_root_or_another_failure_stays_unavailable() {
    for stale in [true, false] {
        let failure =
            if stale { stale_root() } else { TrailError::new(TrailErrorCode::CapabilityUnavailable, "No inspector") };
        let attempts = AtomicUsize::new(0);
        let reads = AtomicUsize::new(0);
        let error = recovering_stale_accessibility_root(
            || async {
                reads.fetch_add(1, Ordering::SeqCst);
                Err::<u32, _>(failure.clone())
            },
            || async {
                attempts.fetch_add(1, Ordering::SeqCst);
                Ok(true)
            },
        )
        .await
        .unwrap_err();
        assert_eq!(error.details, failure.details);
        assert_eq!(attempts.load(Ordering::SeqCst), usize::from(stale));
        assert_eq!(reads.load(Ordering::SeqCst), if stale { 2 } else { 1 });
    }
}
