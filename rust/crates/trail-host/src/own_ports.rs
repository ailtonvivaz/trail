//! The TCP ports this process listens on and the ones it gives to apps in a sandbox. No port can be
//! both, whichever comes first: each of Trail's opens a part of it to whoever connects.

use std::io;
use std::sync::{Mutex, MutexGuard, PoisonError};

/// One entry per holder: two addresses can share a port, and two apps a development server.
struct Ports {
    own: Vec<u16>,
    granted: Vec<u16>,
}

static PORTS: Mutex<Ports> = Mutex::new(Ports { own: Vec::new(), granted: Vec::new() });

fn ports() -> MutexGuard<'static, Ports> {
    PORTS.lock().unwrap_or_else(PoisonError::into_inner)
}

fn release(ports: &mut Vec<u16>, port: u16) {
    if let Some(index) = ports.iter().position(|held| *held == port) {
        ports.swap_remove(index);
    }
}

/// Marks a port as Trail's own. Hold it before the first connection is accepted, and keep it for as
/// long as the listener.
#[derive(Debug)]
pub struct OwnPort(u16);

impl OwnPort {
    /// Fails like a port in use while an app in a sandbox may connect to it.
    pub fn hold(port: u16) -> io::Result<Self> {
        let mut ports = ports();
        if ports.granted.contains(&port) {
            return Err(io::Error::new(io::ErrorKind::AddrInUse, "An open app instance may connect to this port."));
        }
        ports.own.push(port);
        Ok(Self(port))
    }

    /// Whether this process listens on the port, on any address.
    pub fn contains(port: u16) -> bool {
        ports().own.contains(&port)
    }
}

impl Drop for OwnPort {
    fn drop(&mut self) {
        release(&mut ports().own, self.0);
    }
}

/// Marks a port as one an app in a sandbox may connect to. Keep it until that app has ended.
#[derive(Debug)]
pub struct GrantedPort(u16);

impl GrantedPort {
    /// `None` when Trail listens on the port.
    pub fn grant(port: u16) -> Option<Self> {
        let mut ports = ports();
        if ports.own.contains(&port) {
            return None;
        }
        ports.granted.push(port);
        Some(Self(port))
    }
}

impl Drop for GrantedPort {
    fn drop(&mut self) {
        release(&mut ports().granted, self.0);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_port_is_trails_or_an_apps_until_its_last_holder_ends() {
        // No listener of a test can have port 0.
        let first = OwnPort::hold(0).unwrap();
        let second = OwnPort::hold(0).unwrap();
        drop(first);
        assert!(OwnPort::contains(0));
        assert!(GrantedPort::grant(0).is_none());
        drop(second);
        assert!(!OwnPort::contains(0));

        let first = GrantedPort::grant(0).unwrap();
        let second = GrantedPort::grant(0).unwrap();
        drop(first);
        assert_eq!(OwnPort::hold(0).unwrap_err().kind(), io::ErrorKind::AddrInUse);
        drop(second);
        assert!(OwnPort::hold(0).is_ok());
    }
}
