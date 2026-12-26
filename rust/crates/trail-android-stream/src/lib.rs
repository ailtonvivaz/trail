//! The live screen of an Android device: the scrcpy mirror of a physical device, the Emulator's
//! own gRPC frames encoded on the host, and input over the mirror's control socket.

#![forbid(unsafe_code)]

mod device;
mod emulator;
mod shared;

pub use device::*;
pub use emulator::*;
pub use shared::*;
