//! The only code here that talks to Apple's frameworks and to the system, behind a safe interface.
#![allow(unsafe_code)]

pub mod capture;
pub mod host_cameras;
pub mod image;
pub mod process;
pub mod video;
