//! Tools on an Android device or emulator.

#![forbid(unsafe_code)]

mod app_data;
mod crashes;
mod logs;
mod performance;
mod text;

pub use app_data::*;
pub use crashes::*;
pub use logs::*;
pub use performance::*;

#[cfg(test)]
mod tests;
