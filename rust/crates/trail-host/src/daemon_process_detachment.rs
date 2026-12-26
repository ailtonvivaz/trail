//! A daemon started by a client leaves the client's session, so closing the client's terminal does
//! not stop it.

use crate::DaemonInfrastructureResult;

pub struct DaemonProcessDetachment;

impl DaemonProcessDetachment {
    /// Makes this process the leader of a new session when the start is managed by a client.
    pub fn detach_if_managed(managed: bool) -> DaemonInfrastructureResult<()> {
        if !managed {
            return Ok(());
        }
        platform::detach()
    }
}

#[cfg(unix)]
mod platform {
    use nix::unistd::{getpid, getsid, setsid};

    use crate::{DaemonInfrastructureError, DaemonInfrastructureResult};

    pub(super) fn detach() -> DaemonInfrastructureResult<()> {
        // The launcher may already have asked for a new session when it spawned this process: then
        // this process leads it, and a second `setsid` would fail with `EPERM`.
        if getsid(None) == Ok(getpid()) {
            return Ok(());
        }
        setsid().map(drop).map_err(|errno| DaemonInfrastructureError::io_failure("setsid", "traild", errno as i32))
    }
}

#[cfg(windows)]
mod platform {
    use crate::DaemonInfrastructureResult;

    /// The client that started this process already gave it a console of its own, without a window
    /// ([`daemon_command`](crate::process::daemon_command)): closing the client's does not reach it.
    pub(super) fn detach() -> DaemonInfrastructureResult<()> {
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_unmanaged_start_stays_in_its_session() {
        assert_eq!(DaemonProcessDetachment::detach_if_managed(false), Ok(()));
    }
}
