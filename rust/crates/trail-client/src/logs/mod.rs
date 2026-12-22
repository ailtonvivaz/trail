//! A live, forward-only log follow.

mod log_follow;
mod log_follow_socket;

#[cfg(test)]
use log_follow::open_device_follow;
pub use log_follow::{LogFollow, LogFollowCloser};

#[cfg(test)]
mod tests;
