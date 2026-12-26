//! What the parts of the physical iPhone and iPad support share: one Session generation and the
//! traits over it (device services, device state, logs, crash watch, media, touch and keys, the raw
//! byte channel), the wire JSON of the device library, and the translation of its failures.
//!
//! A trait object is asked for its other traits with [`trail_base::capability_of`]: a generation
//! offers the services it implements (`dyn IosDeviceServices`, `dyn IosDeviceLogServices`, the state
//! services, `dyn IosDeviceRemoteAxOpening`), and the services offer `dyn IosCoreDeviceInvoking`.

#![cfg(any(target_os = "macos", target_os = "linux", windows))]

mod activity_signal;
mod app_details;
mod application_policy;
mod byte_transport;
mod configuration_actions;
mod crash_connection;
mod display_geometry;
mod failure_containment;
mod failure_mapper;
mod generation;
mod generation_attachments;
mod generation_json;
mod host_installing;
mod key_map;
mod keys;
mod log_services;
mod media;
mod media_json;
mod media_marker;
mod mirror_error;
mod model_name;
#[cfg(target_os = "macos")]
mod native;
mod open_url;
mod orientation_json;
mod performance_services;
#[cfg(not(target_os = "macos"))]
mod portable;
mod regional_json;
mod service_models;
mod services;
mod services_json;
mod session_binding;
mod shared_reads;
mod single_flight;
mod slow_link_tracker;
mod state_connection;
mod state_services;
mod touch;
mod touch_json;
mod udid;

pub use activity_signal::*;
pub use app_details::*;
pub use application_policy::*;
pub use byte_transport::*;
pub use configuration_actions::*;
pub use crash_connection::*;
pub use display_geometry::*;
pub use failure_containment::*;
pub use failure_mapper::*;
pub use generation::*;
pub use generation_attachments::*;
pub use generation_json::*;
pub use host_installing::*;
pub use key_map::*;
pub use keys::*;
pub use log_services::*;
pub use media::*;
pub use media_marker::*;
pub use mirror_error::*;
pub use model_name::*;
pub use open_url::*;
pub use performance_services::*;
pub use regional_json::*;
pub use service_models::*;
pub use services::*;
pub use services_json::*;
pub use session_binding::*;
pub use shared_reads::*;
pub use single_flight::*;
pub use slow_link_tracker::*;
pub use state_connection::*;
pub use state_services::*;
pub use touch::*;
pub use udid::*;
