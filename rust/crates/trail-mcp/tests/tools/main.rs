//! The tools, called through the server against a scripted daemon.

#[path = "../support/daemon.rs"]
mod daemon;
#[path = "../support/fixtures.rs"]
mod fixtures;
#[path = "../support/schema.rs"]
mod schema;

mod batch;
mod element_wait;
mod input;
mod observation_memory;
mod output;
mod scroll;
mod synchronization;
