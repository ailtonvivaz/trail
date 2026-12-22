//! The tools, called through the server against a scripted daemon.

#[path = "../support/daemon.rs"]
mod daemon;
#[path = "../support/fixtures.rs"]
mod fixtures;
#[path = "../support/schema.rs"]
mod schema;

mod app;
mod batch;
mod device_session;
mod element_wait;
mod input;
mod observation_memory;
mod output;
mod result;
mod scroll;
mod synchronization;
mod wait_for_change;
