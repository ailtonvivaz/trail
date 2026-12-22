//! The Android Runner's private, versioned control channel: message names, limits, the handshake,
//! every request body and the validation of every answer. The specification is
//! `android/Protocol/runner-protocol.yaml`.

mod error;
mod handshake;
mod messages;
mod models;
mod payloads;
mod requests;
mod responses;

pub use error::*;
pub use handshake::*;
pub use messages::*;
pub use models::*;
pub(crate) use payloads::*;

/// The protocol's encoder and decoder. Independent from the public daemon protocol.
pub struct AndroidRunnerPrivateProtocol;

#[cfg(test)]
mod tests;
