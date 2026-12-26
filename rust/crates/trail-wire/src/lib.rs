//! Between the daemon's domain and the contract: every request read and every response built.
//!
//! The domain never sees a wire type and the contract never leaks a domain one, so either can
//! change without the other.

#![forbid(unsafe_code)]

mod core;
mod tools;

pub use self::core::*;
pub use self::tools::*;
