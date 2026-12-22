//! The only code here that talks to libxpc, Mach, IOKit and CoreSimulator, behind a safe
//! interface.
#![allow(unsafe_code)]

mod connection;
mod mach;
mod serialize;
#[cfg(test)]
mod test_listener;
mod xpc;

pub use connection::*;
pub use mach::*;
pub use serialize::*;
#[cfg(test)]
pub use test_listener::*;
pub use xpc::*;
