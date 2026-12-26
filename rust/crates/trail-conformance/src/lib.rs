//! Compares two implementations of the same protocol by asking both the same things.
//!
//! The reference is a running daemon that is known to be right; the candidate is the one being
//! checked. Every request is safe to repeat: it is malformed, refused before anything runs, reads
//! the daemon's own state, or names a device that does not exist.

#![forbid(unsafe_code)]

pub mod compare;
pub mod contract;
pub mod endpoint;
pub mod http;
pub mod rest;
pub mod websocket;

/// One question both daemons were asked and how their answers differ (nothing when they agree).
#[derive(Debug)]
pub struct Outcome {
    pub case: String,
    pub differences: Vec<String>,
    /// How long the slower of the two took to answer.
    pub took: std::time::Duration,
}
