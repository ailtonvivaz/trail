//! What an iOS Simulator and its apps tell about themselves: the unified log, crashes, performance
//! and app data.
//!
//! A simulator only exists on a Mac, so the crate is empty elsewhere.
#![cfg(target_os = "macos")]

mod app_data;
mod crashes;
mod logs;
mod native;
mod performance;
mod policy;
mod provider;

#[cfg(test)]
mod tests;

pub use app_data::*;
pub use crashes::*;
pub use logs::*;
pub use performance::*;
pub use policy::*;
pub use provider::*;
