//! Devices through the Runtime: control, use on demand, ownership, lifecycle and passive access.

#[path = "../support/mod.rs"]
mod support;

mod device_control;
mod device_fold;
mod device_lock_state;
mod device_ownership;
mod device_recovery;
mod device_restart;
mod device_rotation_lock;
mod device_start;
mod device_stop;
mod device_usage;
mod idle_physical_device;
mod ownership_registry;
mod passive_session_access;
mod protected_screen;
mod waiting;
