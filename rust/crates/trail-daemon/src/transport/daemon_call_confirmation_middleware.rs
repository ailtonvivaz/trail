//! `Trail-Confirm: true` confirms the call it comes with, for the whole of its handler.

use hyper::header::HeaderMap;
use trail_runtime::SessionCallConfirmation;

use crate::wire::{DaemonWireHeaders, header_value};

pub struct DaemonCallConfirmationMiddleware;

impl DaemonCallConfirmationMiddleware {
    pub fn is_confirmed(headers: &HeaderMap) -> bool {
        header_value(headers, DaemonWireHeaders::CONFIRM).as_deref() == Some("true")
    }

    /// Runs `work` with the call confirmed or not, as `headers` say.
    pub async fn scope<F: Future>(headers: &HeaderMap, work: F) -> F::Output {
        SessionCallConfirmation::scope(Self::is_confirmed(headers), work).await
    }
}

#[cfg(test)]
mod tests {
    use hyper::header::HeaderValue;

    use super::*;

    #[tokio::test]
    async fn only_an_exact_true_confirms_the_call() {
        let mut headers = HeaderMap::new();
        assert!(
            !DaemonCallConfirmationMiddleware::scope(&headers, async { SessionCallConfirmation::is_confirmed() }).await
        );
        headers.insert("Trail-Confirm", HeaderValue::from_static("true"));
        assert!(
            DaemonCallConfirmationMiddleware::scope(&headers, async { SessionCallConfirmation::is_confirmed() }).await
        );
        headers.insert("Trail-Confirm", HeaderValue::from_static("TRUE"));
        assert!(
            !DaemonCallConfirmationMiddleware::scope(&headers, async { SessionCallConfirmation::is_confirmed() }).await
        );
        headers.insert("Trail-Confirm", HeaderValue::from_static("true"));
        headers.append("Trail-Confirm", HeaderValue::from_static("true"));
        assert!(
            !DaemonCallConfirmationMiddleware::scope(&headers, async { SessionCallConfirmation::is_confirmed() }).await
        );
        assert!(!SessionCallConfirmation::is_confirmed());
    }
}
