//! The requests to stop that the host sends a process: `SIGTERM` and `SIGINT` on Unix, Ctrl-C,
//! Ctrl-Break, the console closing and the computer shutting down on Windows. A hang-up is not one: a detached daemon has no terminal to lose.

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

    use tokio::signal::windows::{
        CtrlBreak, CtrlC, CtrlClose, CtrlShutdown, ctrl_break, ctrl_c, ctrl_close, ctrl_shutdown,
    };
    use trail_logging::LogValue;

    use super::{LOG, TerminationSignal};

    pub(super) struct Inner {
        interrupt: CtrlC,
        terminate: CtrlBreak,
        close: CtrlClose,
        shutdown: CtrlShutdown,
    }

    pub(super) fn install() -> io::Result<Inner> {
        Ok(Inner { interrupt: ctrl_c()?, terminate: ctrl_break()?, close: ctrl_close()?, shutdown: ctrl_shutdown()? })
    }

    pub(super) async fn next(inner: &mut Inner) -> Option<TerminationSignal> {
        loop {
            let (received, typed) = tokio::select! {
                received = inner.interrupt.recv() => (received.map(|()| TerminationSignal::INTERRUPT), true),
                received = inner.terminate.recv() => (received.map(|()| TerminationSignal::TERMINATE), true),
                received = inner.close.recv() => (received.map(|()| TerminationSignal::TERMINATE), false),
                received = inner.shutdown.recv() => (received.map(|()| TerminationSignal::TERMINATE), false),
            };
            // Nobody can type in a console without a window. What arrives there comes from a program
            // sharing it: the Emulator signals its whole console when it exits.
            if let Some(signal) = received.filter(|_| typed && !trail_windows::has_console_window()) {
                LOG.debug(
                    "Ignored a signal from a program sharing the console",
                    &[("signal", LogValue::public(signal.name))],
                );
                continue;
            }
            return received;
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
