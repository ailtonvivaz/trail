//! The requests to stop that the host sends a process: `SIGTERM` and `SIGINT` on Unix, Ctrl-C and
//! Ctrl-Break on Windows. A hang-up is not one: a detached daemon has no terminal to lose.

use std::io;

use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Daemon, "signals");

/// One request to stop.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct TerminationSignal {
    /// The signal number: what `128 + number` exit statuses are made of.
    pub number: i32,
    pub name: &'static str,
}

impl TerminationSignal {
    pub const TERMINATE: Self = Self { number: 15, name: "SIGTERM" };
    pub const INTERRUPT: Self = Self { number: 2, name: "SIGINT" };
}

/// Every termination request from the moment this is created: the process no longer dies on them,
/// so each one reaches [`next`](Self::next).
pub struct TerminationSignals {
    inner: platform::Inner,
}

impl TerminationSignals {
    pub fn new() -> io::Result<Self> {
        Ok(Self { inner: platform::install()? })
    }

    /// The next request; `None` once the host can deliver no more.
    pub async fn next(&mut self) -> Option<TerminationSignal> {
        platform::next(&mut self.inner).await
    }
}

/// Resolves when the host first asks the process to stop, with the name of the signal.
pub async fn requested() -> &'static str {
    match TerminationSignals::new() {
        Ok(mut signals) => match signals.next().await {
            Some(signal) => signal.name,
            None => std::future::pending().await,
        },
        Err(error) => {
            LOG.debug("Termination signals unavailable", &[("error", LogValue::error(&error))]);
            std::future::pending().await
        }
    }
}

#[cfg(unix)]
mod platform {
    use std::io;

    use tokio::signal::unix::{Signal, SignalKind, signal};

    use super::TerminationSignal;

    pub(super) struct Inner {
        terminate: Signal,
        interrupt: Signal,
    }

    pub(super) fn install() -> io::Result<Inner> {
        Ok(Inner { terminate: signal(SignalKind::terminate())?, interrupt: signal(SignalKind::interrupt())? })
    }

    pub(super) async fn next(inner: &mut Inner) -> Option<TerminationSignal> {
        tokio::select! {
            received = inner.terminate.recv() => received.map(|()| TerminationSignal::TERMINATE),
            received = inner.interrupt.recv() => received.map(|()| TerminationSignal::INTERRUPT),
        }
    }
}

#[cfg(windows)]
mod platform {
    use std::io;

    use tokio::signal::windows::{CtrlBreak, CtrlC, ctrl_break, ctrl_c};

    use super::TerminationSignal;

    pub(super) struct Inner {
        interrupt: CtrlC,
        terminate: CtrlBreak,
    }

    pub(super) fn install() -> io::Result<Inner> {
        Ok(Inner { interrupt: ctrl_c()?, terminate: ctrl_break()? })
    }

    pub(super) async fn next(inner: &mut Inner) -> Option<TerminationSignal> {
        tokio::select! {
            received = inner.interrupt.recv() => received.map(|()| TerminationSignal::INTERRUPT),
            received = inner.terminate.recv() => received.map(|()| TerminationSignal::TERMINATE),
        }
    }
}

#[cfg(not(any(unix, windows)))]
mod platform {
    use std::io;

    use super::TerminationSignal;

    pub(super) struct Inner;

    pub(super) fn install() -> io::Result<Inner> {
        Err(io::Error::new(io::ErrorKind::Unsupported, "termination signals are not available on this host"))
    }

    pub(super) async fn next(_: &mut Inner) -> Option<TerminationSignal> {
        None
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    #[tokio::test]
    async fn each_request_arrives_in_turn() {
        let mut signals = TerminationSignals::new().unwrap();
        nix::sys::signal::raise(nix::sys::signal::Signal::SIGTERM).unwrap();
        assert_eq!(signals.next().await, Some(TerminationSignal::TERMINATE));
        nix::sys::signal::raise(nix::sys::signal::Signal::SIGINT).unwrap();
        assert_eq!(signals.next().await, Some(TerminationSignal::INTERRUPT));
    }
}
