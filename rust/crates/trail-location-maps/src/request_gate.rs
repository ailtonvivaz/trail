//! Pacing of requests to a public service.

use std::sync::{Arc, LazyLock, Mutex, PoisonError};
use std::time::Duration;

use tokio::time::Instant;

/// At most one request per interval among everything that shares the gate.
#[derive(Debug)]
pub struct RequestGate {
    interval: Duration,
    next: Mutex<Option<Instant>>,
}

/// Nominatim's usage policy: at most one request a second.
static PROCESS_GATE: LazyLock<Arc<RequestGate>> =
    LazyLock::new(|| Arc::new(RequestGate::new(Duration::from_secs(1))));

impl RequestGate {
    pub fn new(interval: Duration) -> Self {
        Self { interval, next: Mutex::new(None) }
    }

    /// The gate every service of this process shares.
    pub(crate) fn process() -> Arc<Self> {
        PROCESS_GATE.clone()
    }

    /// Takes the next free slot and waits for it.
    pub(crate) async fn wait(&self) {
        let (now, start) = {
            let mut next = self.next.lock().unwrap_or_else(PoisonError::into_inner);
            let now = Instant::now();
            let start = next.map_or(now, |next| next.max(now));
            *next = Some(start + self.interval);
            (now, start)
        };
        if start > now {
            tokio::time::sleep_until(start).await;
        }
    }
}
