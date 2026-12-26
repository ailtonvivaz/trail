//! A stale root often means application accessibility was switched off, which turning VoiceOver
//! off can do to apps launched afterwards.

use std::future::Future;

use async_trait::async_trait;
use trail_base::{TrailErrorCode, TrailResult};
use trail_logging::LogValue;
use trail_tools::ToolSessionContext;

use crate::elements::TREE_LOG;

/// Turns application accessibility back on in the Session's Simulator.
#[async_trait]
pub trait IosAccessibilityAppAccessRestoring: Send + Sync {
    /// Whether anything was restored, so that reading again is worth it.
    async fn restore_app_access(&self, context: &ToolSessionContext) -> TrailResult<bool>;
}

/// Reads; on a stale root restores app access and reads once more. Only a read is retried, never an
/// input.
pub(crate) async fn recovering_stale_root<T, Read, ReadFuture>(
    mut read: Read,
    restore: impl Future<Output = TrailResult<bool>>,
) -> TrailResult<T>
where
    Read: FnMut() -> ReadFuture,
    ReadFuture: Future<Output = TrailResult<T>>,
{
    let stale = match read().await {
        Err(error)
            if error.code == TrailErrorCode::CapabilityUnavailable
                && error
                    .details
                    .iter()
                    .any(|detail| detail.key == "diagnostic" && detail.value == "ios_accessibility_root_stale") =>
        {
            error
        }
        outcome => return outcome,
    };
    match restore.await {
        Ok(true) => read().await,
        Ok(false) => Err(stale),
        Err(error) => {
            TREE_LOG.debug("Application accessibility could not be restored", &[("error", LogValue::error(&error))]);
            Err(stale)
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicUsize, Ordering};

    use super::*;
    use crate::errors::unavailable;

    #[tokio::test]
    async fn only_a_stale_root_is_read_again_and_only_after_a_restore() {
        for (code, restored, reads_expected) in [
            ("ios_accessibility_root_stale", true, 2),
            ("ios_accessibility_root_stale", false, 1),
            ("ios_accessibility_tree_empty", true, 1),
        ] {
            let reads = AtomicUsize::new(0);
            let outcome: TrailResult<()> = recovering_stale_root(
                || {
                    reads.fetch_add(1, Ordering::Relaxed);
                    async move { Err(unavailable("unreadable", code, Vec::new())) }
                },
                async move { Ok(restored) },
            )
            .await;
            assert!(outcome.is_err());
            assert_eq!(reads.load(Ordering::Relaxed), reads_expected, "{code} {restored}");
        }
    }
}
