//! Work that runs once, in a task of its own, however many callers ask for it or stop waiting.

use std::future::Future;

use tokio::sync::watch;
use trail_runtime::{CleanupFailure, SessionTeardownReport};

/// A teardown that is started by the first caller and awaited by all of them.
#[derive(Debug)]
pub(crate) struct MemoizedTeardown(watch::Receiver<Option<SessionTeardownReport>>);

impl MemoizedTeardown {
    pub(crate) fn start(work: impl Future<Output = SessionTeardownReport> + Send + 'static) -> Self {
        let (sender, receiver) = watch::channel(None);
        tokio::spawn(async move {
            sender.send_replace(Some(work.await));
        });
        Self(receiver)
    }

    pub(crate) fn report(&self) -> impl Future<Output = SessionTeardownReport> + Send + use<> {
        let mut receiver = self.0.clone();
        async move {
            match receiver.wait_for(Option::is_some).await {
                Ok(report) => report.clone(),
                Err(_) => None,
            }
            // Only a teardown that panicked, or a runtime going down, ends without a report.
            .unwrap_or_else(|| {
                SessionTeardownReport::new(
                    false,
                    vec![CleanupFailure::new(
                        "android-runner-teardown",
                        trail_base::TrailErrorCode::Internal,
                        "The Android Runner teardown ended without a report.",
                    )],
                )
            })
        }
    }
}
