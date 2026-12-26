//! The Android Emulator's control channel: gRPC on loopback, authorized by the token the Emulator
//! writes to its discovery file (see [`trail_android::emulator::endpoint`]).
//!
//! - [`AndroidEmulatorConnection`]: the one long-lived connection, behind the capability traits
//!   [`AndroidEmulatorControlling`], [`AndroidEmulatorScreenCapturing`],
//!   [`AndroidEmulatorInputting`] and [`AndroidEmulatorFoldControlling`].
//! - [`AndroidEmulatorFrameBuffer`]: the file the Emulator writes streamed frames into.

#![forbid(unsafe_code)]

mod android_emulator_connection;
mod android_emulator_control;
mod android_emulator_control_log;
mod android_emulator_fold_control;
mod android_emulator_frame_mapping;

/// The Emulator's wire types, generated at build time.
mod proto {
    // The Emulator's method names are camel case, and the generator keeps them in type names.
    #![allow(clippy::all, non_camel_case_types)]
    tonic::include_proto!("android.emulation.control");
}

#[cfg(test)]
mod tests;

pub use android_emulator_connection::{AndroidEmulatorConnection, DEFAULT_CALL_TIMEOUT};
pub use android_emulator_control::*;
pub use android_emulator_fold_control::*;
pub use android_emulator_frame_mapping::{AndroidEmulatorFrameBuffer, AndroidEmulatorFrameFile};
pub use trail_android::emulator::endpoint::ControlEndpoint as AndroidEmulatorControlEndpoint;
