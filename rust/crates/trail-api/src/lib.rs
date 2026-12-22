//! Wire types of the Trail daemon protocol. `Contracts/openapi.yaml` and `Contracts/websocket.yaml`
//! are the specification; the types are generated from them at build time.

mod error;
mod generated;
mod version;
mod wire;

pub use generated::contract::*;
pub use version::ParseProtocolVersionError;
