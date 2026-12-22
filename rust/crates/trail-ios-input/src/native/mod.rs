//! The Apple interfaces this crate calls: libxpc, the Indigo HID entry points of SimulatorKit and
//! the process table.

#![allow(unsafe_code)]

mod indigo;
mod process;
mod xpc;
mod xpc_channel;

pub(crate) use indigo::*;
pub(crate) use process::*;
pub(crate) use xpc::*;
pub(crate) use xpc_channel::*;
