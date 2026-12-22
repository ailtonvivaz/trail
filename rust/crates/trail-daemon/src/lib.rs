//! `traild`: the one process that owns devices. Clients find it through the registry in the data
//! folder and talk REST and WebSocket to it on loopback.

#![forbid(unsafe_code)]

pub mod infrastructure;
pub mod wire;
