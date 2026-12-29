//! Devices an Appium server provides. The person saves the server and each device; starting a
//! device opens an Appium session and stopping it ends that session. What runs on top of the
//! session is the same daemon as for a local device: this crate only brings the tree, the picture
//! and the input.

#![forbid(unsafe_code)]

mod adapter;
mod applications;
mod client;
mod commands;
mod connection;
mod context;
mod failure;
mod farm_session;
mod geometry;
mod input;
mod ledger;
mod registry;
mod server_check;
mod tools;
mod tree;

pub use adapter::{AppiumHost, AppiumSessionAdapter, AppiumSessionStatus};
pub use registry::{AppiumDevice, AppiumRegistry, AppiumServer, NewAppiumDevice, NewAppiumServer, Secret};
pub use server_check::{AppiumCredentialsCheck, AppiumServerCheck};
pub use tools::tool_providers;

use std::sync::{Mutex, MutexGuard, PoisonError};

use trail_logging::{Area, Logger};

pub(crate) static LOG: Logger = Logger::new(Area::Runtime, "appium");

pub(crate) fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    // Every critical section leaves the state whole, so a panic elsewhere cannot corrupt it.
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}
