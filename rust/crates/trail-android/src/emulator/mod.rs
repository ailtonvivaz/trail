//! The Android Emulator: AVDs on disk, running instances and their state.

pub mod avd;
pub mod discovery;
pub mod endpoint;
pub mod profiles;
pub mod resolver;
pub mod silent;

pub use discovery::{AdbDeviceRecord, BootCompletion, EmulatorDiscovery};
pub use resolver::EmulatorInstanceResolver;
pub use silent::SilentEmulators;
