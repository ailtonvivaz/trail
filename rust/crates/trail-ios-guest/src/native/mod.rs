//! The only code here that talks to Apple's frameworks and to the system, behind a safe interface.
#![allow(unsafe_code)]

mod processes;
mod status_bar;

pub use processes::*;
pub use status_bar::*;
