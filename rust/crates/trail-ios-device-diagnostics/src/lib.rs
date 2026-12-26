//! What a physical iPhone or iPad and its apps tell about themselves: the device log, crashes and
//! performance. Also what every tool provider of the device shares: the limits of the tools and the
//! one way a provider borrows the Session's connection.
//!
//! A physical device is only served from a Mac, so the crate is empty elsewhere.
#![cfg(any(target_os = "macos", target_os = "linux", windows))]

mod crashes;
mod logs;
mod performance;
mod policy;
mod private_files;
mod provider;
mod tool_call;

#[cfg(test)]
mod tests;

pub use crashes::*;
pub use logs::*;
pub use performance::*;
pub use policy::*;
pub use provider::*;
pub use tool_call::*;
