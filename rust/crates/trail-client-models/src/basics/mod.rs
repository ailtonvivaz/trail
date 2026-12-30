//! Devices, sessions, applications, the screen and acting on it.

mod action_batch_wire;
mod app_instance;
mod application_context_models;
mod application_icon_models;
mod application_models;
mod application_wire_mapping;
mod brief;
mod deep_link_models;
mod device_fold_models;
mod device_frame_models;
mod device_frame_wire_mapping;
mod device_model_models;
mod device_model_wire_mapping;
mod device_presentation_models;
mod device_rotation_lock_models;
mod device_shell_frame_repair_models;
mod element_wait_models;
mod generated_model_mapping;
mod generated_model_mapping_core;
mod generated_model_mapping_input;
mod input_models;
mod perception_compact_format;
mod perception_output_models;
mod physical_device_pairing_models;
mod physical_device_pairing_wire;
mod product_version;
mod protected_screen_models;
mod screen_output_models;
mod screen_reader_models;
mod screenshot_wire_mapping;
mod scroll_models;
mod support;
mod synchronization_models;
mod tool_capability_models;
mod trail_action_batch_models;
mod trail_client_models;
mod trail_error_report;
mod trail_scenario_models;
mod wire_support;

pub use app_instance::*;
pub use application_context_models::*;
pub use application_icon_models::*;
pub use application_models::*;
pub use application_wire_mapping::*;
pub use brief::*;
pub use deep_link_models::*;
pub use device_fold_models::*;
pub use device_frame_models::*;
pub use device_frame_wire_mapping::*;
pub use device_model_models::*;
pub use device_model_wire_mapping::*;
pub use device_presentation_models::*;
pub use device_rotation_lock_models::*;
pub use device_shell_frame_repair_models::*;
pub use element_wait_models::*;
#[allow(unused_imports)]
pub(crate) use generated_model_mapping_core::{
    is_canonical_fingerprint, mapped, positive, screen_rect, session_identity,
};
pub use generated_model_mapping_input::synchronization_result;
pub use input_models::*;
pub use perception_compact_format::*;
pub use perception_output_models::*;
pub use physical_device_pairing_models::*;
pub use product_version::ProductVersion;
pub use protected_screen_models::*;
pub use screen_output_models::*;
pub use screen_reader_models::*;
pub use screenshot_wire_mapping::*;
pub use scroll_models::*;
pub use support::{Numbers, Timestamp, WireEnum, is_blank_scalar, is_control_scalar, numbers, trimmed};
pub use synchronization_models::*;
pub use tool_capability_models::*;
pub use trail_action_batch_models::*;
pub use trail_base::{DeviceEnvironment, DevicePlatform};
pub use trail_client_models::*;
pub use trail_error_report::*;
pub use trail_scenario_models::*;
#[allow(unused_imports)]
pub(crate) use wire_support::*;
pub use wire_support::{client_error, error_code};

#[cfg(test)]
mod tests;
