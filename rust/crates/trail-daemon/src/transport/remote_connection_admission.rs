//! What a connection to Trail Remote's listener must keep to: how many there may be, in all and per
//! source, and how long a stalled one may stay.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

/// Limits of the remote listener's connections. Devices nobody has paired reach it, so none may hold
/// it by opening connections or by stalling.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemoteConnectionLimits {
    pub maximum_connections: usize,
    pub maximum_connections_per_source: usize,
    /// From the connection to the end of its TLS handshake.
    pub handshake_deadline: Duration,
    /// From the handshake to the first whole request.
    pub first_request_deadline: Duration,
    /// To read one request's body.
    pub body_read_deadline: Duration,
    /// Between the requests of a connection.
    pub idle_timeout: Duration,
}

impl Default for RemoteConnectionLimits {
    fn default() -> Self {
        Self {
            maximum_connections: 96,
            maximum_connections_per_source: 24,
            handshake_deadline: Duration::from_secs(10),
            first_request_deadline: Duration::from_secs(15),
            body_read_deadline: Duration::from_secs(15),
            idle_timeout: Duration::from_secs(60),
        }
    }
}

#[derive(Default)]
struct OpenConnections {
    total: usize,
    by_source: HashMap<String, usize>,
}

/// Counts the remote listener's open connections, all addresses together.
pub struct RemoteConnectionLimiter {
    limits: RemoteConnectionLimits,
    open: Mutex<OpenConnections>,
}

impl RemoteConnectionLimiter {
    pub fn new(limits: RemoteConnectionLimits) -> Arc<Self> {
        Arc::new(Self { limits, open: Mutex::new(OpenConnections::default()) })
    }

    fn open(&self) -> MutexGuard<'_, OpenConnections> {
        self.open.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Counts a new connection in; `None` when the listener or that source is at its limit. The
    /// place is given back when the permit is dropped.
    pub fn admit(self: &Arc<Self>, source: &str) -> Option<RemoteConnectionPermit> {
        let mut open = self.open();
        let of_source = open.by_source.get(source).copied().unwrap_or_default();
        if open.total >= self.limits.maximum_connections || of_source >= self.limits.maximum_connections_per_source {
            return None;
        }
        open.total += 1;
        open.by_source.insert(source.to_owned(), of_source + 1);
        Some(RemoteConnectionPermit { limiter: self.clone(), source: source.to_owned() })
    }

    pub fn open_connection_count(&self) -> usize {
        self.open().total
    }

    fn release(&self, source: &str) {
        let mut open = self.open();
        let Some(count) = open.by_source.get_mut(source) else { return };
        *count -= 1;
        if *count == 0 {
            open.by_source.remove(source);
        }
        open.total -= 1;
    }
}

/// One admitted connection's place.
pub struct RemoteConnectionPermit {
    limiter: Arc<RemoteConnectionLimiter>,
    source: String,
}

impl RemoteConnectionPermit {
    pub fn source(&self) -> &str {
        &self.source
    }
}

impl Drop for RemoteConnectionPermit {
    fn drop(&mut self) {
        self.limiter.release(&self.source);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn limiter(maximum_connections: usize, maximum_connections_per_source: usize) -> Arc<RemoteConnectionLimiter> {
        RemoteConnectionLimiter::new(RemoteConnectionLimits {
            maximum_connections,
            maximum_connections_per_source,
            ..RemoteConnectionLimits::default()
        })
    }

    #[test]
    fn a_source_at_its_limit_leaves_room_for_the_others() {
        let limiter = limiter(3, 2);
        let first = limiter.admit("192.0.2.10").unwrap();
        let _second = limiter.admit("192.0.2.10").unwrap();
        assert!(limiter.admit("192.0.2.10").is_none());
        let _other = limiter.admit("192.0.2.11").unwrap();
        assert!(limiter.admit("192.0.2.12").is_none());
        assert_eq!(limiter.open_connection_count(), 3);
        drop(first);
        assert_eq!(limiter.open_connection_count(), 2);
        assert!(limiter.admit("192.0.2.10").is_some());
    }

    #[test]
    fn a_refused_connection_takes_no_place() {
        let limiter = limiter(1, 1);
        let permit = limiter.admit("192.0.2.10").unwrap();
        assert!(limiter.admit("192.0.2.10").is_none());
        drop(permit);
        assert_eq!(limiter.open_connection_count(), 0);
        assert_eq!(limiter.admit("192.0.2.10").unwrap().source(), "192.0.2.10");
    }
}
