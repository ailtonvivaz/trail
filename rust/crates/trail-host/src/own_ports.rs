//! The TCP ports this process listens on. An app in a sandbox may be given one local port, and
//! none of these may be it: each opens a part of Trail to whoever connects.

use std::sync::{Mutex, MutexGuard, PoisonError};

/// One entry per listener: two addresses can share a port.
static PORTS: Mutex<Vec<u16>> = Mutex::new(Vec::new());

fn ports() -> MutexGuard<'static, Vec<u16>> {
    PORTS.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Marks a port as Trail's own. Keep it for as long as the listener.
#[derive(Debug)]
pub struct OwnPort(u16);

impl OwnPort {
    pub fn hold(port: u16) -> Self {
        ports().push(port);
        Self(port)
    }

    /// Whether this process listens on the port, on any address.
    pub fn contains(port: u16) -> bool {
        ports().contains(&port)
    }
}

impl Drop for OwnPort {
    fn drop(&mut self) {
        let mut ports = ports();
        if let Some(index) = ports.iter().position(|port| *port == self.0) {
            ports.swap_remove(index);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_port_is_trails_until_its_last_listener_ends() {
        // No listener of a test can have port 0.
        let first = OwnPort::hold(0);
        let second = OwnPort::hold(0);
        drop(first);
        assert!(OwnPort::contains(0));
        drop(second);
        assert!(!OwnPort::contains(0));
    }
}
