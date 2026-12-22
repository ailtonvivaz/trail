//! The only code here that talks to the system's C interfaces, behind a safe interface.
#![allow(unsafe_code)]

pub(crate) mod dnssd;
pub(crate) mod network_path;
