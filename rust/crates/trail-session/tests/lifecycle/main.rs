//! Leases, generation races, confirmations, lifecycle events, shutdown deadlines and device restore
//! through the Runtime.

#[path = "../support/mod.rs"]
mod support;

mod device_restore;
mod helpers;
mod recording_ownership_registry;
mod runtime_clock_duration;
mod runtime_lifecycle_event;
mod runtime_resource_stress;
mod runtime_shutdown_deadline;
mod session_confirmation;
mod session_lease_readiness;
mod session_lifecycle_concurrency;
