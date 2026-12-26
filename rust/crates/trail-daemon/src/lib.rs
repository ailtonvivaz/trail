//! `traild`: the one process that owns devices. Clients find it through the registry in the data
//! folder and talk REST and WebSocket to it on loopback.

#![forbid(unsafe_code)]

pub mod boot;
pub mod infrastructure;
pub mod ios;
mod locking;
pub mod observations;
pub mod transport;
pub mod wire;
