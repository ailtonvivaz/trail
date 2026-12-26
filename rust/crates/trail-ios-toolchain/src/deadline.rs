use std::future::Future;
use std::time::Duration;

use trail_base::{TrailError, TrailErrorCode, TrailErrorDetail, TrailResult};

/// Bounds `body`: past `timeout` it is dropped, which cancels it, and the error names `operation`.
pub async fn with_trail_timeout<T>(
    timeout: Duration,
    operation: &str,
    details: Vec<TrailErrorDetail>,
    body: impl Future<Output = TrailResult<T>>,
) -> TrailResult<T> {
    match tokio::time::timeout(timeout, body).await {
        Ok(result) => result,
        Err(_) => {
            let mut error = TrailError::new(TrailErrorCode::Timeout, "The operation exceeded its deadline.")
                .retryable(true)
                .detail("operation", operation);
            error.details.extend(details);
            Err(error)
        }
    }
}
