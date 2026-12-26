//! What the daemon does with devices: selectors, life cycle, sessions and every operation on one.
//!
//! It speaks domain values only; HTTP and WebSocket handlers map them at the outer boundary.

#![forbid(unsafe_code)]

mod daemon_device_catalog_changes;
mod daemon_device_observation;
mod daemon_device_state_board;
mod daemon_java_script_logs;
mod daemon_lease_change_feed;
mod daemon_react_native_inspector;
mod daemon_runtime_service;
mod daemon_session_observation;
mod daemon_session_signal_relays;
mod runtime_lifecycle_log_sink;
mod stopping_devices;

pub use daemon_device_catalog_changes::*;
pub use daemon_device_observation::*;
pub use daemon_device_state_board::*;
pub use daemon_java_script_logs::*;
pub use daemon_lease_change_feed::*;
pub use daemon_react_native_inspector::*;
pub use daemon_runtime_service::*;
pub use daemon_session_observation::*;
pub use daemon_session_signal_relays::*;
pub use runtime_lifecycle_log_sink::*;
pub use stopping_devices::*;
