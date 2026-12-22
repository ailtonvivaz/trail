//! Turning off VoiceOver can also turn off application accessibility for subsequently launched
//! apps. A stale root is the signal to check that setting. Only retry a read, never the input.

use std::future::Future;

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

fn is_stale_root(error: &TrailError) -> bool {
    error.code == TrailErrorCode::CapabilityUnavailable
        && error
            .details
            .iter()
            .any(|detail| detail.key == "diagnostic" && detail.value == "ios_accessibility_root_stale")
}

/// Runs `read`; on a stale root, `restore` and, when it restored something, one fresh `read`.
pub async fn recovering_stale_accessibility_root<T, R, Restore>(
    mut read: impl FnMut() -> R,
    restore: impl FnOnce() -> Restore,
) -> TrailResult<T>
where
    R: Future<Output = TrailResult<T>>,
    Restore: Future<Output = TrailResult<bool>>,
{
    let stale = match read().await {
        Err(error) if is_stale_root(&error) => error,
        other => return other,
    };
    match restore().await {
        Ok(true) => read().await,
        Ok(false) => Err(stale),
        Err(error) if error.code == TrailErrorCode::Cancelled => Err(error),
        Err(error) => {
            LOG.debug("Application accessibility could not be restored", &[("error", LogValue::error(&error))]);
            Err(stale)
        }
    }
}
