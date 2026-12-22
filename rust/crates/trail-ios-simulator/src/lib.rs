//! The iOS Simulator provider: life cycle, session, input and stream.
#![cfg(target_os = "macos")]

mod adapter;
mod session;

pub use adapter::{IosSimulatorAdapter, IosSimulatorAdapterParts, IosSimulatorStateChanges};
pub use session::{IosSimulatorSessionConnection, IosSimulatorSessionParts};
