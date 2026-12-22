//! A Session lease held for as long as one connection stays open.

mod session_hold;
mod session_hold_socket;

pub use session_hold::{SessionHold, SessionHoldReleaser};
#[cfg(test)]
use session_hold::open_with;

#[cfg(test)]
mod tests;
