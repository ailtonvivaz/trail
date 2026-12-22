//! A Session lease held for as long as one connection stays open.

mod session_hold;
mod session_hold_socket;

#[cfg(test)]
use session_hold::open_with;
pub use session_hold::{SessionHold, SessionHoldReleaser};

#[cfg(test)]
mod tests;
