//! The fold of a two-panel Android foldable Emulator.

pub mod android_fold_displays;
pub mod android_host_fold_controller;
#[cfg(test)]
mod tests;

pub use android_fold_displays::*;
pub use android_host_fold_controller::*;
