//! Sessions: who may use a device, and in what order things happen to it.
//!
//! A device has at most one Session generation at a time. Every use of it holds a lease on that
//! generation; changes to the device run one after another in the order they were asked for; a
//! generation that fails is retired, quarantined until its leftovers are proven gone, and replaced
//! by the next lease. Different devices never wait on each other.

#![forbid(unsafe_code)]

mod plan;
mod session;
#[cfg(any(test, feature = "testing"))]
pub mod testing;
#[cfg(test)]
mod tests;

pub use plan::*;
pub use session::*;
