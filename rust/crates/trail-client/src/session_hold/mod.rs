//! A Session lease held for as long as one connection stays open.

mod hold;
mod session_hold_socket;

#[cfg(test)]
use hold::open_with;
pub use hold::{SessionHold, SessionHoldReleaser};

#[cfg(test)]
mod tests;
