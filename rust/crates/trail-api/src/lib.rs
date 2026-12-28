//! Wire types of the Trail daemon protocol. `Contracts/openapi.yaml` and `Contracts/websocket.yaml`
//! are the specification; the types are generated from them at build time.

mod error;
mod generated;
pub mod observation_dates;
mod version;
mod wire;

pub use generated::contract::*;
pub use version::ParseProtocolVersionError;

/// Upper bound for the timeout written beside a tool in a Scenario file.
pub const SCENARIO_STEP_TIMEOUT_MAX_MS: u64 = 300_000;
