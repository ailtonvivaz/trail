use std::sync::Mutex;

use trail_base::{Buffering, EventStream, event_stream};
use trail_logging::{Area, Logger};

use crate::locked;
use crate::native::network_path::{PathConnection, PathState};

static LOG: Logger = Logger::new(Area::Ios, "device-network-path");

/// What the system says about this process's Local Network permission.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IosLocalNetworkPathVerdict {
    /// macOS refuses this process the local network.
    Denied,
    /// The local network is usable.
    Allowed,
}

/// Watches the Local Network permission through the system's own path updates, so a denial is known
/// the moment it happens and a grant is known the moment it is given (no poll, no timer). The denial
/// belongs to the process, not to a phone: one watch answers for all of them, even before any phone
/// was found.
pub trait IosLocalNetworkPathWatching: Send + Sync {
    /// Verdicts, each one only when it differs from the previous. Dropping the stream closes the
    /// underlying connection.
    fn watch(&self) -> EventStream<IosLocalNetworkPathVerdict>;
}

/// A UDP connection to the Bonjour multicast group (`224.0.0.251:5353`), an address that is always
/// on the local network, so no phone address is needed (a daemon that starts denied has none).
/// Nothing is sent; only its path updates matter.
///
/// Measured: with the permission denied the path is unsatisfied with the reason "local network
/// denied" at once; turned back on in System Settings while the connection lives, the path reports
/// satisfied in the same millisecond. (A phone's lockdown port behaves the same, and BSD `connect`
/// gives `EHOSTUNREACH` at once while denied.)
#[derive(Debug, Clone, Copy, Default)]
pub struct IosNwLocalNetworkPathWatch;

impl IosLocalNetworkPathWatching for IosNwLocalNetworkPathWatch {
    fn watch(&self) -> EventStream<IosLocalNetworkPathVerdict> {
        let (sender, stream) = event_stream(Buffering::Newest(4));
        let verdicts = sender.clone();
        let last = Mutex::new(None);
        let connection = PathConnection::udp(c"224.0.0.251", c"5353", c"trail.ios.local-network-path", move |state| {
            let verdict = match state {
                PathState::LocalNetworkDenied => IosLocalNetworkPathVerdict::Denied,
                PathState::Satisfied => IosLocalNetworkPathVerdict::Allowed,
                PathState::Other => return,
            };
            if locked(&last).replace(verdict) != Some(verdict) {
                verdicts.send(verdict);
            }
        });
        match connection {
            Some(connection) => sender.on_termination(move |_| drop(connection)),
            None => {
                LOG.debug("Local Network path watch not started", &[]);
                sender.finish();
            }
        }
        stream
    }
}
